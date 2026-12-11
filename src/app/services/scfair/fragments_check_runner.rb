# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'securerandom'

module Scfair
  # Runs lib/scfair/scfair_fragments_check.py (stream a fragments file, summarize it) in the asap_run container, as
  # ScfairMinimalExtractService runs the metadata extractor: the script and the extractor it imports are copied under
  # the shared repo root (AsapRunScripts), paths are mapped the same way, and the JSON summary is written to the
  # shared tmp folder.
  #
  # The run streams the whole file (about 1.3 million rows per second), so its summary is kept next to the fragments
  # file (<fragments>.scfair_check.json) and reused while the fragments file, the dataset and the script are unchanged.
  class FragmentsCheckRunner
    class Error < StandardError; end
    # The run hit its time or memory limit: the fragments file is too large to check (FragmentsFileValidator fails
    # the format check), unlike other errors (the check could not run: a warning).
    class LimitExceeded < Error; end

    SCRIPT = AsapRunScripts::FRAGMENTS_CHECK
    # The script imports the extractor (input guard, obs index decoder): both are installed, and a change to either
    # invalidates the cached summaries.
    SCRIPTS = [SCRIPT, AsapRunScripts::EXTRACTOR].freeze
    CACHE_SUFFIX = '.scfair_check.json'
    # SCFAIR_FRAGMENTS_TIMEOUT_SECONDS, SCFAIR_FRAGMENTS_MEMORY_GB. Memory holds the obs index and the distinct
    # barcodes; time follows the rows (about 1.3 million per second: 5 billion rows in about an hour).
    DEFAULT_TIMEOUT_SECONDS = 4 * 3600
    DEFAULT_MEMORY_GB = 16

    def initialize(logger: Rails.logger)
      @logger = logger
    end

    # Summary hash of the script for this fragments file and dataset; raises Error when the script cannot run.
    def summary(fragments_path:, dataset_path:)
      fingerprint = fingerprint(fragments_path, dataset_path)
      cached = read_cache(fragments_path, fingerprint)
      return cached if cached

      summary = run_script(fragments_path, dataset_path)
      write_cache(fragments_path, fingerprint, summary)
      summary
    end

    private

    def run_script(fragments_path, dataset_path)
      docker_container = container
      script = AsapRunScripts.install!(SCRIPTS, File.join(repo_root, 'scripts')).first
      output = File.join(repo_root, 'tmp', "fragments_check_#{SecureRandom.hex(8)}.json")
      FileUtils.mkdir_p(File.dirname(output))
      argv = ['python3', script, container_path(fragments_path)]
      argv += ['--dataset', container_path(dataset_path)] if dataset_path.present?
      argv += ['--output', output]
      limits = AsapRunScripts.limits('SCFAIR_FRAGMENTS', timeout_seconds: DEFAULT_TIMEOUT_SECONDS, memory_gb: DEFAULT_MEMORY_GB)
      command = AsapRunScripts.docker_exec(docker_container, argv, limits)
      @logger&.info("[Scfair::FragmentsCheckRunner] #{command.join(' ')}")
      stdout, stderr, status = Open3.capture3(*command)
      raise failure_error(status, stdout, stderr, limits) unless status.success?
      raise Error, 'fragments check wrote no summary' unless File.exist?(output)

      JSON.parse(File.read(output))
    rescue JSON::ParserError => e
      raise Error, "invalid fragments check summary: #{e.message}"
    ensure
      FileUtils.rm_f(output) if output
    end

    def container
      ENV['ASAP_RUN_CONTAINER'].presence || raise(Error, 'ASAP_RUN_CONTAINER is not set')
    end

    # A short message for the report; the script's traceback goes to the log.
    def failure_error(status, stdout, stderr, limits)
      @logger&.warn("[Scfair::FragmentsCheckRunner] exit #{status.exitstatus.inspect}:\n#{(stderr.presence || stdout).to_s.last(20_000)}")
      limit = AsapRunScripts.limit_hit(status, stderr)
      return LimitExceeded.new(AsapRunScripts.limit_message(limit, limits)) if limit

      Error.new(AsapRunScripts.reported_error(stderr) || 'the fragments check script failed (details in the server log)')
    end

    # Shared host path visible to both the website container and asap_run (as for the extractor).
    def repo_root
      root = ENV['SCFAIR_EXTRACT_REPO_ROOT'].presence ||
             ENV['DATA_DIR'].to_s.chomp('/').presence ||
             ENV['USER_DATA_DIR'].to_s.sub(%r{/users/?\z}, '').presence
      raise Error, 'Set SCFAIR_EXTRACT_REPO_ROOT or DATA_DIR for the fragments check' if root.blank?

      root
    end

    def container_path(path)
      abs = File.expand_path(path.to_s)
      return abs if abs.start_with?(repo_root)

      workspace = ENV['WORKSPACE_ROOT'].to_s.chomp('/')
      return abs.sub(workspace, repo_root) if workspace.present? && abs.start_with?("#{workspace}/")

      abs
    end

    def fingerprint(fragments_path, dataset_path)
      parts = SCRIPTS.map { |script| Digest::SHA256.file(script).hexdigest }
      [fragments_path, dataset_path].compact.each do |path|
        stat = File.stat(path)
        parts << [File.expand_path(path), stat.size, stat.mtime.to_f].join(':')
      end
      Digest::SHA256.hexdigest(parts.join('|'))
    end

    def cache_path(fragments_path)
      "#{fragments_path}#{CACHE_SUFFIX}"
    end

    def read_cache(fragments_path, fingerprint)
      path = cache_path(fragments_path)
      return nil unless File.file?(path)

      cached = JSON.parse(File.read(path))
      cached['fingerprint'] == fingerprint ? cached['summary'] : nil
    rescue StandardError
      nil
    end

    def write_cache(fragments_path, fingerprint, summary)
      path = cache_path(fragments_path)
      tmp = "#{path}.tmp#{Process.pid}"
      File.write(tmp, JSON.generate({ 'fingerprint' => fingerprint, 'summary' => summary }))
      File.rename(tmp, path)
    rescue StandardError => e
      @logger&.warn("[Scfair::FragmentsCheckRunner] summary not cached: #{e.message}")
      FileUtils.rm_f(tmp) if tmp
    end
  end
end
