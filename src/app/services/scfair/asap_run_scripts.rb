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

    module_function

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
