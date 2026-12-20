# frozen_string_literal: true

require 'fileutils'
require 'securerandom'

module Scfair
  # The Python scripts of the scFAIR checks (lib/scfair/*.py), run in the shared asap_run container
  # (ScfairMinimalExtractService, FragmentsCheckRunner) from a copy under the shared repo root (<root>/scripts),
  # which the container can read.
  module AsapRunScripts
    EXTRACTOR = Rails.root.join('lib/scfair/scfair_loom_h5ad_extract_parser.py').freeze
    # Imports the extractor (input guard, AnnData string decoder, Zarr reader): installed with it.
    FRAGMENTS_CHECK = Rails.root.join('lib/scfair/scfair_fragments_check.py').freeze
    # Lines the scripts print to stderr before exiting (scfair_loom_h5ad_extract_parser.py main_safe).
    REFUSED_MARKER = 'SCFAIR_REFUSED: '
    ERROR_MARKER = 'SCFAIR_ERROR: '

    # Every run is bounded inside the container (the docker client killed from outside would leave the process
    # running): timeout(1) stops it after the wall-clock limit (TERM, then KILL KILL_AFTER_SECONDS later; exit 124
    # or 137) and prlimit(1) caps its address space (a failed allocation is a MemoryError: exit 4 with
    # ERROR_MARKER). Both tools are in util-linux and coreutils of the asap_run image.
    Limits = Struct.new(:timeout_seconds, :memory_bytes)
    KILL_AFTER_SECONDS = 30
    TIMEOUT_EXIT_CODES = [124, 137].freeze
    MEMORY_EXIT_CODE = 4
    MEMORY_ERROR_PATTERN = /memory allocation failed|cannot allocate memory|can't allocate memory|unable to allocate|MemoryError/i
    # One BLAS/OpenMP/Blosc thread and few malloc arenas: the address-space cap then measures the data read (with a
    # thread per core, importing numpy alone reserves gigabytes of address space and fails under the cap).
    RUN_ENV = {
      'OMP_NUM_THREADS' => '1', 'OPENBLAS_NUM_THREADS' => '1', 'MKL_NUM_THREADS' => '1',
      'NUMEXPR_NUM_THREADS' => '1', 'BLOSC_NTHREADS' => '1', 'MALLOC_ARENA_MAX' => '2'
    }.freeze

    module_function

    # Limits of a kind of run: <prefix>_TIMEOUT_SECONDS and <prefix>_MEMORY_GB override the defaults.
    def limits(prefix, timeout_seconds:, memory_gb:)
      Limits.new(positive_env("#{prefix}_TIMEOUT_SECONDS", timeout_seconds).to_i,
                 (positive_env("#{prefix}_MEMORY_GB", memory_gb) * 1.gigabyte).to_i)
    end

    def positive_env(name, default)
      value = Float(ENV[name], exception: false)
      value&.positive? ? value : default
    end

    # docker exec of argv (python3 ...) in the asap_run container, under the limits.
    def docker_exec(container, argv, limits)
      env = RUN_ENV.flat_map { |key, value| ['-e', "#{key}=#{value}"] }
      ['docker', 'exec', '-i', *env, container,
       'timeout', "--kill-after=#{KILL_AFTER_SECONDS}", limits.timeout_seconds.to_s,
       'prlimit', "--as=#{limits.memory_bytes}", '--', *argv]
    end

    # :timeout or :memory when a failed run hit a limit, else nil.
    def limit_hit(status, stderr)
      return :timeout if TIMEOUT_EXIT_CODES.include?(status&.exitstatus)
      return :memory if status&.exitstatus == MEMORY_EXIT_CODE || reported_error(stderr).to_s.match?(MEMORY_ERROR_PATTERN)

      nil
    end

    def limit_message(kind, limits)
      case kind
      when :timeout
        "the file is too large or took too long to check: the check stopped after #{duration_text(limits.timeout_seconds)}"
      when :memory
        "the file is too large to check: reading it needs more than #{(limits.memory_bytes.to_f / 1.gigabyte).round(1).to_s.delete_suffix('.0')} GB of memory"
      end
    end

    def duration_text(seconds)
      return "#{seconds} seconds" if seconds < 120
      return "#{(seconds / 60.0).round} minutes" if seconds < 2 * 3600

      "#{(seconds / 3600.0).round(1).to_s.delete_suffix('.0')} hours"
    end

    # Copies each script into dest_dir unless an identical copy is there. The copy is written to a temporary file in
    # dest_dir and renamed over the old one, so a run started meanwhile reads the old or the new script, never a
    # half-written one. Returns the destination paths, in order.
    def install!(sources, dest_dir)
      FileUtils.mkdir_p(dest_dir)
      Array(sources).map do |source|
        source = source.to_s
        raise ArgumentError, "Script missing: #{source}" unless File.file?(source)

        dest = File.join(dest_dir, File.basename(source))
        next dest if File.file?(dest) && FileUtils.compare_file(source, dest)

        tmp = File.join(dest_dir, ".#{File.basename(source)}.#{Process.pid}.#{SecureRandom.hex(4)}.tmp")
        begin
          FileUtils.cp(source, tmp)
          File.rename(tmp, dest)
        ensure
          FileUtils.rm_f(tmp)
        end
        dest
      end
    end

    # Host folder shared with the asap_run container (scripts, outputs): SCFAIR_EXTRACT_REPO_ROOT, else DATA_DIR
    # (prod /data/asap, test /data/asap2_test), else the parent of USER_DATA_DIR. Nil when none is set.
    def shared_root
      ENV['SCFAIR_EXTRACT_REPO_ROOT'].presence ||
        ENV['DATA_DIR'].to_s.chomp('/').presence ||
        ENV['USER_DATA_DIR'].to_s.sub(%r{/users/?\z}, '').presence
    end

    # The path of a host file as the asap_run container sees it (a path under WORKSPACE_ROOT is mounted under the
    # shared root; other paths are the same in both).
    def container_path(path, root = shared_root)
      abs = File.expand_path(path.to_s)
      return abs if root.blank? || abs.start_with?(root)

      workspace = ENV['WORKSPACE_ROOT'].to_s.chomp('/')
      return abs.sub(workspace, root) if workspace.present? && abs.start_with?("#{workspace}/")

      abs
    end

    # The reason a script refused its input (REFUSED_MARKER line), or nil.
    def refusal(stderr)
      marked_line(stderr, REFUSED_MARKER)
    end

    # The one-line error a script reported (ERROR_MARKER line, without server paths), or nil.
    def reported_error(stderr)
      marked_line(stderr, ERROR_MARKER)
    end

    def marked_line(stderr, marker)
      line = stderr.to_s.lines.reverse.find { |l| l.start_with?(marker) }
      line&.delete_prefix(marker)&.strip.presence
    end
  end
end
