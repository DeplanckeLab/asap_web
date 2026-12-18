# frozen_string_literal: true

require 'json'

# Benchmark points for the prediction models: run time and peak RAM of each v8 method measured on synthetic count
# matrices of 5,000 to 1,000,000 cells x 30,000 genes (asap_run bench/pred, asap_run v8.11 image, 16 CPUs), so that a
# method has a prediction before the instance has runs of it, and at sizes its runs never reached.
# File: lib/pred_benchmarks.json, written by the benchmark harness:
#   { "cpus": 16, "points": [{ "step", "method", "aliases", "nber_cols", "nber_rows", "t" (s), "m_kb", "status" }] }
# Only points with status "ok" are used. step / method are the Step and StdMethod names; aliases list other names
# the same method has in some databases (e.g. seurat_tsne for t-SNE [Seurat] on dev).
module PredBenchmarks
  PATH = File.expand_path('pred_benchmarks.json', __dir__)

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
      p.is_a?(Hash) && p['status'] == 'ok' && p['nber_cols'].to_i.positive? && p['nber_rows'].to_i.positive? &&
        (p['t'].to_f.positive? || p['m_kb'].to_f.positive?)
    end
  end

  # Points of the StdMethod named method_name in the step named step_name (also matched by its aliases).
  def points_for(step_name, method_name)
    return [] if step_name.blank? || method_name.blank?

    points.select do |p|
      p['step'] == step_name.to_s && (p['method'] == method_name.to_s || Array(p['aliases']).include?(method_name.to_s))
    end
  end
end
