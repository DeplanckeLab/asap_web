# frozen_string_literal: true

require 'open3'
require 'json'
require 'securerandom'
require 'fileutils'

module Scfair
  # Runs lib/scfair/scfair_feature_filtered_fix.py in the asap_run container on one project loom: computes
  # var feature_is_filtered from the all-zero genes of X and raw.X and writes it (ComplianceComputedFixJob).
  # Returns the script's summary: n_genes, n_true, n_set_true, n_set_false, examples, categories, archived_to, ...
  class FeatureFilteredFixRunner
    class Error < StandardError; end

    SCRIPT = Rails.root.join('lib/scfair/scfair_feature_filtered_fix.py').freeze
    # The script imports the extractor (Loom matrix roles and all-zero gene scan): installed with it.
    SCRIPTS = [SCRIPT, AsapRunScripts::EXTRACTOR].freeze
    # SCFAIR_COMPUTE_TIMEOUT_SECONDS, SCFAIR_COMPUTE_MEMORY_GB. Two passes over dense matrices (X and raw.X) in
    # chunk-aligned tiles: time follows the file size, memory a tile and one flag per gene.
    DEFAULT_TIMEOUT_SECONDS = 4 * 3600
    DEFAULT_MEMORY_GB = 8

    def self.call(loom_path, field:, archive_to: nil, dry_run: false, logger: Rails.logger)
      new(logger: logger).call(loom_path, field: field, archive_to: archive_to, dry_run: dry_run)
    end

    def self.limits
      AsapRunScripts.limits('SCFAIR_COMPUTE', timeout_seconds: DEFAULT_TIMEOUT_SECONDS, memory_gb: DEFAULT_MEMORY_GB)
    end

    def initialize(logger: Rails.logger)
      @logger = logger
    end

    def call(loom_path, field:, archive_to: nil, dry_run: false)
      root = AsapRunScripts.shared_root
      raise Error, 'Set SCFAIR_EXTRACT_REPO_ROOT or DATA_DIR to run the computation' if root.blank?
      raise Error, "Loom file not found: #{File.basename(loom_path.to_s)}" unless File.file?(loom_path.to_s)

      script = AsapRunScripts.install!(SCRIPTS, File.join(root, 'scripts')).first
      output = File.join(root, 'tmp', "feature_filtered_fix_#{SecureRandom.hex(8)}.json")
      FileUtils.mkdir_p(File.dirname(output))
      loom = AsapRunScripts.container_path(loom_path, root)
      argv = ['python3', script, loom, '--field', hdf5_path(field), '--output', output]
      argv += ['--archive-to', hdf5_path(archive_to)] if archive_to.present?
      argv += ['--lock-file', "#{loom}.asap_h5_lock"] unless dry_run
      argv << '--dry-run' if dry_run
      limits = self.class.limits
      command = AsapRunScripts.docker_exec(container, argv, limits)
      @logger&.info("[Scfair::FeatureFilteredFixRunner] #{command.join(' ')}")
      stdout, stderr, status = Open3.capture3(*command)
      raise failure_error(status, stdout, stderr, limits) unless status.success?
      raise Error, 'the computation wrote no summary' unless File.exist?(output)

      JSON.parse(File.read(output))
    rescue JSON::ParserError => e
      raise Error, "invalid summary: #{e.message}"
    ensure
      FileUtils.rm_f(output) if output
    end

    private

    def hdf5_path(path)
      path.to_s.delete_prefix('/')
    end

    def container
      ENV['ASAP_RUN_CONTAINER'].presence || raise(Error, 'ASAP_RUN_CONTAINER is not set')
    end

    # A short message for the user; the traceback goes to the log.
    def failure_error(status, stdout, stderr, limits)
      @logger&.error("[Scfair::FeatureFilteredFixRunner] exit #{status.exitstatus.inspect}:\n" \
                     "#{(stderr.presence || stdout).to_s.last(20_000)}")
      limit = AsapRunScripts.limit_hit(status, stderr)
      return Error.new(AsapRunScripts.limit_message(limit, limits).sub('to check', 'to process').sub('the check', 'the computation')) if limit

      Error.new(AsapRunScripts.reported_error(stderr) || 'the computation failed (details in the server log)')
    end
  end
end
