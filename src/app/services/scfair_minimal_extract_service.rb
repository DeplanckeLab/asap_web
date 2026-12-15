# frozen_string_literal: true

require 'open3'
require 'json'
require 'securerandom'
require 'shellwords'
require 'fileutils'

# Extracts minimal metadata JSON from H5AD or Loom files using the Python parser.
# Extraction only — no compliance checks (see src/config/scfair/minimal_extract_spec.json).
class ScfairMinimalExtractService
  class ExtractionError < StandardError; end
  # The extractor refused the file before reading it (scfair_loom_h5ad_extract_parser.py check_input_file: HDF5
  # links or storage outside the file, Zarr codecs outside the allow-list; a file written by anndata < 0.8 is read).
  class RefusedFileError < ExtractionError; end
  # The extractor ran out of time or memory (Scfair::AsapRunScripts limits).
  class LimitExceededError < ExtractionError; end

  ASAP_RUN_CONTAINER = ENV.fetch('ASAP_RUN_CONTAINER').freeze
  # Canonical parser lives in the Rails app; synced into repo_root so asap_run can read it.
  APP_PARSER_SCRIPT = Rails.root.join('lib/scfair/scfair_loom_h5ad_extract_parser.py').freeze
  # Wall-clock and address-space limits of one extraction (SCFAIR_EXTRACT_TIMEOUT_SECONDS, SCFAIR_EXTRACT_MEMORY_GB).
  DEFAULT_TIMEOUT_SECONDS = 4 * 3600
  DEFAULT_MEMORY_GB = 32

  def initialize(file_path:, logger: Rails.logger)
    @file_path = file_path
    @logger = logger
  end

  def extract
    container_path = resolve_container_path(@file_path)
    raise ExtractionError, "File not found: #{@file_path}" unless File.exist?(container_path)

    sync_parser_script!
    output_path = File.join(repo_root, 'tmp', "extract_#{SecureRandom.hex(8)}.json")
    ensure_output_dir!(output_path)

    limits = self.class.limits
    cmd = Scfair::AsapRunScripts.docker_exec(
      ASAP_RUN_CONTAINER, ['python3', parser_script, container_path, '--output', output_path], limits
    )

    stdout, stderr, status = Open3.capture3(*cmd)
    raise failure_error(status, stdout, stderr, limits) unless status.success?

    unless File.exist?(output_path)
      raise ExtractionError, 'Extract parser did not produce output JSON'
    end

    JSON.parse(File.read(output_path))
  rescue JSON::ParserError => e
    raise ExtractionError, "Invalid extract JSON: #{e.message.to_s[0, 200]}"
  ensure
    FileUtils.rm_f(output_path) if defined?(output_path) && output_path.present?
  end

  def self.limits
    Scfair::AsapRunScripts.limits('SCFAIR_EXTRACT', timeout_seconds: DEFAULT_TIMEOUT_SECONDS, memory_gb: DEFAULT_MEMORY_GB)
  end

  private

  # The error shown to the user is short and has no server path (the extractor's traceback goes to the log): the
  # reason a file is refused, the limit it hit, or the one-line error the extractor reported.
  def failure_error(status, stdout, stderr, limits)
    @logger&.error("[ScfairMinimalExtractService] extractor exit #{status.exitstatus.inspect} on #{@file_path}:\n" \
                   "#{(stderr.presence || stdout).to_s.last(20_000)}")
    refusal = Scfair::AsapRunScripts.refusal(stderr)
    return RefusedFileError.new("File refused: #{refusal}") if refusal

    limit = Scfair::AsapRunScripts.limit_hit(status, stderr)
    return LimitExceededError.new(Scfair::AsapRunScripts.limit_message(limit, limits).upcase_first) if limit

    reported = Scfair::AsapRunScripts.reported_error(stderr)
    return ExtractionError.new("The file could not be read: #{reported}") if reported

    ExtractionError.new('The file could not be read: the extractor failed (details in the server log)')
  end

  # Shared host path visible to both the website container and asap_run.
  # Prefer SCFAIR_EXTRACT_REPO_ROOT; otherwise DATA_DIR (prod: /data/asap, test: /data/asap2_test).
  def repo_root
    root = ENV['SCFAIR_EXTRACT_REPO_ROOT'].presence ||
           ENV['DATA_DIR'].to_s.chomp('/').presence ||
           ENV['USER_DATA_DIR'].to_s.sub(%r{/users/?\z}, '').presence
    raise ExtractionError, 'Set SCFAIR_EXTRACT_REPO_ROOT or DATA_DIR for extract output' if root.blank?

    root
  end

  def parser_script
    File.join(repo_root, 'scripts/scfair_loom_h5ad_extract_parser.py')
  end

  # Atomic copy (a concurrent run never reads a half-written script).
  def sync_parser_script!
    raise ExtractionError, "Extract parser missing: #{APP_PARSER_SCRIPT}" unless File.exist?(APP_PARSER_SCRIPT)

    Scfair::AsapRunScripts.install!([APP_PARSER_SCRIPT], File.dirname(parser_script))
  end

  def resolve_container_path(path)
    abs = File.expand_path(path)
    return abs if abs.start_with?(repo_root)

    workspace = ENV['WORKSPACE_ROOT'].to_s.chomp('/')
    if workspace.present? && abs.start_with?("#{workspace}/")
      return abs.sub(workspace, repo_root)
    end

    # Legacy remaps for instances that still pass /srv/... paths into extract.
    {
      '/srv/asap2_test' => '/data/asap2_test',
      '/srv/asap' => '/data/asap'
    }.each do |from, to|
      return abs.sub(from, to) if abs.start_with?("#{from}/")
    end

    abs
  end

  def ensure_output_dir!(output_path)
    dir = File.dirname(output_path)
    FileUtils.mkdir_p(dir) unless File.directory?(dir)
  end
end
