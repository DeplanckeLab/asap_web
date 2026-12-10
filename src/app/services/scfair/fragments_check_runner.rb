# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'securerandom'

module Scfair
  # Runs lib/scfair/scfair_fragments_check.py (stream a fragments file, summarize it) in the asap_run container, as
  # ScfairMinimalExtractService runs the metadata extractor: the script is copied under the shared repo root, paths
  # are mapped the same way, and the JSON summary is written to the shared tmp folder.
  #
  # The run streams the whole file (about 1.3 million rows per second), so its summary is kept next to the fragments
  # file (<fragments>.scfair_check.json) and reused while the fragments file, the dataset and the script are unchanged.
  class FragmentsCheckRunner
    class Error < StandardError; end

    SCRIPT = Rails.root.join('lib/scfair/scfair_fragments_check.py').freeze
    CACHE_SUFFIX = '.scfair_check.json'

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
      script = File.join(repo_root, 'scripts', File.basename(SCRIPT))
      FileUtils.mkdir_p(File.dirname(script))
      FileUtils.cp(SCRIPT, script)
      output = File.join(repo_root, 'tmp', "fragments_check_#{SecureRandom.hex(8)}.json")
      FileUtils.mkdir_p(File.dirname(output))
      command = ['docker', 'exec', '-i', docker_container, 'python3', script, container_path(fragments_path)]
      command += ['--dataset', container_path(dataset_path)] if dataset_path.present?
      command += ['--output', output]
      @logger&.info("[Scfair::FragmentsCheckRunner] #{command.join(' ')}")
      stdout, stderr, status = Open3.capture3(*command)
      raise Error, (stderr.presence || stdout.presence || 'fragments check failed').strip.lines.last(3).join unless status.success?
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
      parts = [Digest::SHA256.file(SCRIPT).hexdigest]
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
