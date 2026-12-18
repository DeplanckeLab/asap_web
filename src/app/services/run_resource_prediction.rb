# frozen_string_literal: true

require 'json'

# Run time (seconds) and peak RAM (KB) predicted for a method from the size of its input, without starting a container.
#
# Models: the power law of prediction.tool.2.R, log(y) = b0 + b1 log(cells) [+ b2 log(genes)], fitted by
# `rake build_pred_models` on the instance's successful runs plus the benchmark points of lib/pred_benchmarks.json
# (Basic.get_run_stats), and saved as JSON next to the R models:
#   <PROD_DATA_DIR>/pred_models/<version_id>/model_<std_method_id>.<t|m>.json
# Each model also records the largest input it was fitted on: a prediction for an input more than
# EXTRAPOLATION_FACTOR times larger is a guess, flagged as such.
module RunResourcePrediction
  RAM_LIMIT_KB = 100_000_000 # a run predicted above 100 GB is refused
  TIME_LIMIT_S = 48 * 3600   # a run predicted above 2 days is refused
  EXTRAPOLATION_FACTOR = 2
  MIN_POINTS = 3
  MEASURES = { 't' => :time_s, 'm' => :ram_kb }.freeze

  Prediction = Struct.new(:time_s, :ram_kb, :time_extrapolated, :ram_extrapolated, keyword_init: true) do
    def any?
      !time_s.nil? || !ram_kb.nil?
    end

    def extrapolated?
      !!(time_extrapolated || ram_extrapolated)
    end
  end

  module_function

  # ---- fitting ------------------------------------------------------------------------------------------------

  # points: [{ nber_cols:, nber_rows:, y: }] (y > 0). Returns the model hash, or nil with fewer than MIN_POINTS usable
  # points or a single input size. A negative exponent (time or memory falling as the input grows: noise in the runs)
  # is set to 0 and the rest refitted.
  def fit(points)
    pts = points.filter_map do |p|
      c = p[:nber_cols].to_f
      r = p[:nber_rows].to_f
      y = p[:y].to_f
      { c: c, r: r, y: y } if c.positive? && r.positive? && y.positive? && y.finite?
    end
    return nil if pts.size < MIN_POINTS

    terms = %w[log_nber_cols]
    terms << 'log_nber_rows' if pts.map { |p| p[:r] }.uniq.size > 1
    coef = nil
    loop do
      coef = least_squares(pts, terms)
      return nil unless coef

      negative = terms.select { |t| coef[t].negative? }
      break if negative.empty?

      terms -= [negative.min_by { |t| coef[t] }]
    end

    {
      'type' => 'loglog',
      'intercept' => coef['intercept'],
      'log_nber_cols' => coef.fetch('log_nber_cols', 0.0),
      'log_nber_rows' => coef.fetch('log_nber_rows', 0.0),
      'n' => pts.size,
      'max_nber_cols' => pts.map { |p| p[:c] }.max.to_i,
      'max_nber_rows' => pts.map { |p| p[:r] }.max.to_i
    }
  end

  # Ordinary least squares of log(y) on [1, log(cells), log(genes)] restricted to terms; nil when singular.
  def least_squares(pts, terms)
    cols = ['intercept'] + terms
    x = pts.map { |p| [1.0] + terms.map { |t| Math.log(t == 'log_nber_cols' ? p[:c] : p[:r]) } }
    yv = pts.map { |p| Math.log(p[:y]) }
    k = cols.size
    xtx = Array.new(k) { |i| Array.new(k) { |j| x.sum { |row| row[i] * row[j] } } }
    xty = Array.new(k) { |i| x.each_with_index.sum { |row, n| row[i] * yv[n] } }
    sol = solve(xtx, xty)
    sol && cols.zip(sol).to_h
  end

  # Gaussian elimination with partial pivoting; nil for a (near) singular system.
  def solve(a, b)
    n = b.size
    m = a.each_with_index.map { |row, i| row.dup << b[i] }
    n.times do |col|
      pivot = (col...n).max_by { |r| m[r][col].abs }
      return nil if m[pivot][col].abs < 1e-9

      m[col], m[pivot] = m[pivot], m[col]
      (col + 1...n).each do |r|
        f = m[r][col] / m[col][col]
        (col..n).each { |c| m[r][c] -= f * m[col][c] }
      end
    end
    x = Array.new(n, 0.0)
    (n - 1).downto(0) do |r|
      x[r] = (m[r][n] - (r + 1...n).sum { |c| m[r][c] * x[c] }) / m[r][r]
    end
    x
  end

  # ---- files --------------------------------------------------------------------------------------------------

  def models_dir(version_id)
    File.join(Basic.prediction_models_path_for_r, version_id.to_s)
  end

  def model_path(version_id, std_method_id, measure)
    File.join(models_dir(version_id), "model_#{std_method_id}.#{measure}.json")
  end

  # Fits and writes the JSON models of every method in run_stats (Basic.get_run_stats). When a model can no longer be
  # fitted, it is removed with the R model of the same measure (model_<id>.<t|m>.rds): prediction.tool.2.R fits the
  # same runs with the same rule (3 points) and never deletes a model, so the old one, e.g. trained on failed runs or
  # pre-v8.11 runs, would go on being used. Returns { written:, removed: }.
  def write_models!(version_id, run_stats)
    FileUtils.mkdir_p(models_dir(version_id))
    summary = { written: 0, removed: 0 }
    run_stats.each do |entry|
      runs = Array(entry[:runs])
      MEASURES.each_key do |measure|
        path = model_path(version_id, entry[:std_method_id], measure)
        model = fit(runs.map { |r| { nber_cols: r['nber_cols'], nber_rows: r['nber_rows'], y: r[measure.to_sym] } })
        if model
          tmp = "#{path}.tmp#{Process.pid}"
          File.write(tmp, JSON.pretty_generate(model))
          File.rename(tmp, path)
          summary[:written] += 1
        else
          stale = [path, path.sub(/\.json\z/, '.rds')].select { |f| File.exist?(f) }
          stale.each { |f| File.delete(f) }
          summary[:removed] += 1 if stale.any?
        end
      end
    end
    @models = nil
    summary
  end

  def load_model(version_id, std_method_id, measure)
    path = model_path(version_id, std_method_id, measure)
    return nil unless File.file?(path)

    mtime = File.mtime(path)
    @models ||= {}
    cached = @models[path]
    return cached[:model] if cached && cached[:mtime] == mtime

    model = JSON.parse(File.read(path))
    model = nil unless model.is_a?(Hash) && model['type'] == 'loglog'
    @models[path] = { mtime: mtime, model: model }
    model
  rescue StandardError => e
    Rails.logger.warn("[RunResourcePrediction] #{path}: #{e.class}: #{e.message}")
    nil
  end

  # ---- predictions --------------------------------------------------------------------------------------------

  # [value, extrapolated] for one model.
  def evaluate(model, nber_rows:, nber_cols:)
    c = [nber_cols.to_f, 1.0].max
    r = [nber_rows.to_f, 1.0].max
    value = Math.exp(model['intercept'].to_f + model['log_nber_cols'].to_f * Math.log(c) +
                     model['log_nber_rows'].to_f * Math.log(r))
    extrapolated = c > EXTRAPOLATION_FACTOR * model['max_nber_cols'].to_f ||
                   (model['log_nber_rows'].to_f.positive? && r > EXTRAPOLATION_FACTOR * model['max_nber_rows'].to_f)
    [value, extrapolated]
  end

  # The Prediction from the JSON models, or nil when the method has none (callers then fall back to the R models).
  def predict(std_method_id, version_id:, nber_rows:, nber_cols:)
    models = MEASURES.keys.to_h { |m| [m, load_model(version_id, std_method_id, m)] }
    return nil if models.values.none?

    t, t_ex = models['t'] ? evaluate(models['t'], nber_rows: nber_rows, nber_cols: nber_cols) : [nil, false]
    m, m_ex = models['m'] ? evaluate(models['m'], nber_rows: nber_rows, nber_cols: nber_cols) : [nil, false]
    Prediction.new(time_s: t&.round, ram_kb: m&.round, time_extrapolated: t_ex, ram_extrapolated: m_ex)
  end

  # Limits a prediction breaks, as user messages. A guess far beyond the data (extrapolated) does not refuse a method
  # tested on a million cells (flagged large_dataset_ok, itself or its step).
  def limit_messages(pred, tested_at_scale: false)
    return [] unless pred

    msgs = []
    if pred.ram_kb.to_i > RAM_LIMIT_KB && !(pred.ram_extrapolated && tested_at_scale)
      msgs << "Predicted RAM (about #{format_ram(pred.ram_kb)}) exceeds 100 GB for the biggest input dataset selected."
    end
    if pred.time_s.to_i > TIME_LIMIT_S && !(pred.time_extrapolated && tested_at_scale)
      msgs << "Predicted execution time (about #{format_time(pred.time_s)}) exceeds 2 days for the biggest input " \
              'dataset selected.'
    end
    msgs
  end

  def format_ram(kb)
    gb = kb.to_f / 1024 / 1024
    gb >= 10 ? "#{gb.round} GB" : "#{gb.round(1)} GB"
  end

  def format_time(seconds)
    s = seconds.to_i
    return "#{(s / 86_400.0).round(1)} days" if s >= 86_400
    return "#{(s / 3600.0).round(1)} h" if s >= 3600

    "#{(s / 60.0).ceil} min"
  end
end
