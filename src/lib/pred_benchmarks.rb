# frozen_string_literal: true

require 'json'

# Benchmark points for the prediction models: run time and peak RAM of each v8 method measured on synthetic count
# matrices of 5,000 to 1,000,000 cells x 30,000 genes (asap_run bench/pred, 16 CPUs), so that a method has a
# prediction before the instance has runs of it, and at sizes its runs never reached.
# File: lib/pred_benchmarks.json, written by the benchmark harness:
#   { "cpus": 16, "image": "...", "points": [{ "step", "method", "aliases", "match", "nber_cols", "nber_rows",
#     "t" (s), "m_kb", "status", "image" }] }
# Only points with status "ok" are used, and not the extra measurements marked with a "variant" key (e.g. DESeq2 on the
# fixture as built). A point belongs to a StdMethod of its step when:
# - its method or one of its aliases is the StdMethod name (aliases: other names the same method has in some
#   databases, e.g. seurat_log for LogNormalize [Seurat] on prod, seurat_tsne for t-SNE [Seurat]);
# - or its "match" conditions all hold on the StdMethod's command (Step command_json merged with the StdMethod's):
#   "program" is the script the command runs (e.g. filter.v8.py), "filter_mode" / "mode" the value of its -T option
#   (e.g. FilterCols, ModuleScore). Used where the harness cannot know the method name (cell filtering is qc_plots on
#   prod). A condition this module does not know never holds.
module PredBenchmarks
  PATH = File.expand_path('pred_benchmarks.json', __dir__)
  MODE_KEYS = %w[filter_mode mode].freeze

  module_function

  def data
    return {} unless File.file?(PATH)

    mtime = File.mtime(PATH)
    return @data if @data && @mtime == mtime

    @mtime = mtime
    @data = JSON.parse(File.read(PATH))
  rescue JSON::ParserError => e
    Rails.logger.error("[PredBenchmarks] #{PATH}: #{e.message}")
    {}
  end

  def cpus
    data['cpus'] || 16
  end

  def points
    Array(data['points']).select do |p|
      p.is_a?(Hash) && p['status'] == 'ok' && !p.key?('variant') && p['nber_cols'].to_i.positive? && p['nber_rows'].to_i.positive? &&
        (p['t'].to_f.positive? || p['m_kb'].to_f.positive?)
    end
  end

  # Points of the StdMethod named method_name in the step named step_name, matched by its name, its aliases or, when
  # +command+ (the merged command_json hash) is given, the point's "match" conditions.
  def points_for(step_name, method_name, command: nil)
    return [] if step_name.blank? || method_name.blank?

    points.select do |p|
      p['step'] == step_name.to_s &&
        (p['method'] == method_name.to_s || Array(p['aliases']).include?(method_name.to_s) || command_match?(p['match'], command))
    end
  end

  def command_match?(match, command)
    return false unless match.is_a?(Hash) && match.any? && command.is_a?(Hash)

    match.all? do |key, value|
      if key == 'program'
        command['program'].to_s.match?(/(?:\A|[\s\/])#{Regexp.escape(value.to_s)}(?=\s|\z)/)
      elsif MODE_KEYS.include?(key)
        command_mode(command) == value.to_s
      else
        false
      end
    end
  end

  # Value of the -T option (ASAP.jar / filter.v8.py mode), in the program string or in opts; nil when absent.
  def command_mode(command)
    m = command['program'].to_s.match(/(?:\A|\s)-T\s+(\S+)/)
    return m[1] if m

    opt = Array(command['opts']).find { |o| o.is_a?(Hash) && o['opt'].to_s.strip == '-T' }
    opt && opt['value'].to_s.strip.presence
  end
end
