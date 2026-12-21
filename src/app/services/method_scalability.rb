# frozen_string_literal: true

require 'json'
require 'digest'

# Data of the public Method scalability page (std_methods#scalability) and of the plot on a method's page: run time and
# peak memory against the number of cells, for the live methods of a version's asap_run image, grouped by step in
# pipeline order. Built from files, never from a query per request:
# - run_stats/<version_id>.json (PredModelsBuilder, nightly on production): the successful runs of the instance and the
#   benchmark points of lib/pred_benchmarks.json (16 CPUs, 5,000 to 1,000,000 cells);
# - the JSON power-law models of RunResourcePrediction, drawn as a curve over the sizes they predict without flagging
#   an extrapolation (up to EXTRAPOLATION_FACTOR times the largest input they were fitted on).
# The page is public: a point keeps only cells, genes, time, memory, cores and its source (run or benchmark), never the
# run, project or user. The result is cached until the files or the method rows change.
module MethodScalability
  # Okabe-Ito colours in the order a panel uses them (PANEL_MAX_METHODS at most per panel). With the reference-line grey,
  # every pair among the first 2 to 6 colours stays at least 12.5 CIEDE2000 units apart under normal, deutan, protan and
  # tritan vision (colorspace::deutan/protan/tritan, farver::compare_colour; the closest pair, orange and vermillion
  # under deutan, only meets in a six-method panel). A method is also named by a direct label and has its own line type.
  PALETTE = ['#E69F00', '#56B4E9', '#000000', '#0072B2', '#666666', '#D55E00'].freeze
  DASHES = %w[solid dash dot dashdot longdash longdashdot].freeze
  REFERENCE_COLOUR = '#A0A0A0'
  PANEL_MAX_METHODS = PALETTE.size
  MAX_RUN_POINTS = 250 # real runs drawn per method, spread over the sizes; all are counted
  CURVE_POINTS = 30
  CACHE_FORMAT = 1
  POINT_FIELDS = %w[cells genes time_min ram_gb cores].freeze
  AUDIENCE_LABELS = { 'sc' => 'single-cell', 'bulk' => 'bulk' }.freeze

  module_function

  # The limits of RunResourcePrediction in the plotted units. Memory is plotted as KB / 1e6 so that its 100 GB limit
  # (RAM_LIMIT_KB = 100,000,000 KB, refused above) sits at 100.
  def time_limit_min
    RunResourcePrediction::TIME_LIMIT_S / 60.0
  end

  def ram_limit_gb
    RunResourcePrediction::RAM_LIMIT_KB / 1e6
  end

  # ---- cached entry points ------------------------------------------------------------------------------------

  # Page data of a version (nil without a version or an asap_run image).
  def for_version(version)
    image = asap_image(version)
    return nil unless image

    Rails.cache.fetch(cache_key(version, image), expires_in: 3.days, race_condition_ttl: 2.minutes) do
      build(version, image)
    end
  end

  # The same data restricted to one method, in a single panel titled with its label; nil when the method is obsolete,
  # has no version with its image, or has no point.
  def for_method(std_method)
    data = for_version(version_for(std_method))
    return nil unless data

    data[:panels].each do |panel|
      entry = panel[:methods].find { |m| m[:id] == std_method.id }
      next unless entry

      return data.except(:panels, :empty_steps).merge(
        panels: [panel.merge(title: entry[:label], methods: [entry], no_data: [])]
      )
    end
    nil
  end

  # The version whose run stats describe a method: the newest activated one using the method's image, else the newest.
  def version_for(std_method)
    return nil unless std_method&.docker_image_id

    Version.where('id > 4').to_a.sort_by { |v| [v.activated ? 0 : 1, -v.id] }
           .find { |v| asap_image(v)&.id == std_method.docker_image_id }
  end

  def cache_key(version, image)
    path = run_stats_path(version.id)
    file_sig = path && File.file?(path) ? [File.mtime(path).to_f, File.size(path)] : nil
    dir = models_dir(version.id)
    # write_models! renames each model into place, which updates the folder's mtime
    dir_sig = dir && File.directory?(dir) ? File.mtime(dir).to_f : nil
    # what the page shows of the method and step rows (steps have no updated_at; the sync may keep dev's timestamps)
    methods = StdMethod.where(docker_image_id: image.id)
    rows = [methods.order(:id).pluck(:id, :step_id, :name, :label, :obsolete, :obj_attrs_json),
            Step.where(id: methods.select(:step_id)).order(:id).pluck(:id, :name, :label, :rank, :hidden, :admin)]
    ['method_scalability', CACHE_FORMAT, version.id, image.id, file_sig, dir_sig, Digest::SHA256.hexdigest(rows.to_json),
     Basic.large_dataset_min_cells].flatten.map(&:to_s).join('/')
  end

  # ---- building -----------------------------------------------------------------------------------------------

  def build(version, image)
    methods = StdMethod.where(docker_image_id: image.id, obsolete: false).to_a
    steps = Step.where(id: methods.map(&:step_id).uniq).to_a.reject { |s| s.hidden || s.admin }
    path = run_stats_path(version.id)
    data_date = path && File.file?(path) ? File.mtime(path) : nil
    assemble(version_id: version.id, steps: steps, methods: methods, run_stats: load_run_stats(path),
             models: ->(method_id, measure) { RunResourcePrediction.load_model(version.id, method_id, measure) },
             data_date: data_date, project_type_tags: ProjectType.pluck(:name, :tag).to_h)
  end

  # run_stats: { std_method_id => entry of Basic.get_run_stats as read back from JSON (string keys) };
  # models: ->(std_method_id, 't' | 'm') { model hash or nil }; project_type_tags: { ProjectType name => tag }.
  def assemble(version_id:, steps:, methods:, run_stats:, models:, data_date:, project_type_tags: {})
    by_step = methods.group_by(&:step_id)
    panels = []
    empty_steps = []
    steps.sort_by { |s| [s.rank || 1_000_000, step_label(s).to_s.downcase] }.each do |step|
      entries = Array(by_step[step.id]).sort_by { |m| method_label(m).to_s.downcase }
                                       .map { |m| method_entry(m, run_stats[m.id], models, project_type_tags) }
      with_data, without = entries.partition { |e| (e[:n_runs] + e[:n_benchmark]).positive? }
      if with_data.empty?
        empty_steps << { title: step_label(step), methods: without.map { |e| e[:label] } }
        next
      end

      step_panels = panels_of_step(step, with_data)
      step_panels.last[:no_data] = without.map { |e| e[:label] }
      panels.concat(step_panels)
    end

    {
      version_id: version_id,
      data_date: data_date&.iso8601,
      gate_cells: Basic.large_dataset_min_cells,
      time_limit_min: time_limit_min,
      ram_limit_gb: ram_limit_gb,
      benchmark_cpus: PredBenchmarks.cpus,
      palette: PALETTE,
      dashes: DASHES,
      reference_colour: REFERENCE_COLOUR,
      panels: panels,
      empty_steps: empty_steps
    }
  end

  # Panels of at most PANEL_MAX_METHODS methods: methods offered to one project type only (e.g. bulk) get their own
  # panel, and a larger group is split evenly.
  def panels_of_step(step, entries)
    groups = entries.group_by { |e| e[:audience] }
    several = groups.size > 1
    groups.sort_by { |audience, _| audience.to_s }.flat_map do |audience, list|
      n_chunks = (list.size.to_f / PANEL_MAX_METHODS).ceil
      per_chunk = (list.size.to_f / n_chunks).ceil
      list.each_slice(per_chunk).with_index.map do |chunk, i|
        title = step_label(step).to_s
        title += " (#{audience_label(audience)})" if several && audience
        title += ", #{i + 1} of #{n_chunks}" if n_chunks > 1
        { step: step.name, title: title, methods: chunk.map { |e| e.except(:audience) }, no_data: [] }
      end
    end
  end

  def method_entry(method, stats, models, project_type_tags)
    runs = Array(stats.is_a?(Hash) ? stats['runs'] : nil).select { |r| usable_point?(r) }
    bench, real = runs.partition { |r| r['id'].to_s == 'benchmark' }
    sizes = runs.map { |r| r['nber_cols'].to_i }
    genes = median(runs.map { |r| r['nber_rows'].to_i })
    {
      id: method.id,
      label: method_label(method),
      audience: audience(method, project_type_tags),
      n_runs: real.size,
      n_benchmark: bench.size,
      runs: point_columns(sample_runs(real)),
      benchmark: point_columns(bench.sort_by { |r| r['nber_cols'].to_i }),
      models: {
        time_min: curve(models.call(method.id, 't'), 't', genes, sizes.min),
        ram_gb: curve(models.call(method.id, 'm'), 'm', genes, sizes.min)
      }.compact
    }
  end

  # A point: { "id" (run id or "benchmark"), "t" (s), "m" (KB), "c" (cores), "nber_cols", "nber_rows" }; other keys
  # (pred_params of the run) are dropped.
  def usable_point?(r)
    r.is_a?(Hash) && r['nber_cols'].to_i.positive? && r['nber_rows'].to_i.positive? &&
      (r['t'].to_f.positive? || r['m'].to_f.positive?)
  end

  # Only the public fields, as columns (POINT_FIELDS).
  def point_columns(points)
    {
      cells: points.map { |r| r['nber_cols'].to_i },
      genes: points.map { |r| r['nber_rows'].to_i },
      time_min: points.map { |r| minutes(r['t']) },
      ram_gb: points.map { |r| gigabytes(r['m']) },
      cores: points.map { |r| r['c'].to_i.positive? ? r['c'].to_i : nil }
    }
  end

  # At most max runs, spread over the sizes: 0.1-decade bins of cells, small bins kept whole, the others sampled evenly
  # along their run times (shortest and longest kept). Deterministic, so the cache and the page are stable.
  def sample_runs(runs, max = MAX_RUN_POINTS)
    sorted = runs.sort_by { |r| [r['nber_cols'].to_i, r['t'].to_f] }
    return sorted if sorted.size <= max

    bins = sorted.chunk_while { |a, b| size_bin(a) == size_bin(b) }.to_a
    quotas = water_fill(bins.map(&:size), max)
    bins.zip(quotas).flat_map { |bin, q| evenly(bin.sort_by { |r| r['t'].to_f }, q) }
        .sort_by { |r| [r['nber_cols'].to_i, r['t'].to_f] }
  end

  def size_bin(run)
    (Math.log10(run['nber_cols'].to_f) * 10).floor
  end

  # Shares total among bins of the given sizes, the smallest bins first, none above its size.
  def water_fill(sizes, total)
    quotas = Array.new(sizes.size, 0)
    left = total
    order = sizes.each_index.sort_by { |i| sizes[i] }
    order.each_with_index do |i, k|
      quotas[i] = [sizes[i], left / (order.size - k)].min
      left -= quotas[i]
    end
    quotas
  end

  def evenly(list, n)
    return list if n >= list.size
    return [] if n <= 0
    return [list[list.size / 2]] if n == 1

    (0...n).map { |i| list[(i * (list.size - 1).to_f / (n - 1)).round] }
  end

  # The model curve over the sizes it predicts without the "extrapolated" flag, for the median gene count of the
  # method's points.
  def curve(model, measure, genes, min_cells)
    return nil unless model.is_a?(Hash) && model['max_nber_cols'].to_f.positive?

    hi = model['max_nber_cols'].to_f * RunResourcePrediction::EXTRAPOLATION_FACTOR
    lo = [min_cells.to_f.positive? ? min_cells.to_f : hi / 100, hi / 10].min
    rows = genes.to_i.positive? ? genes.to_i : model['max_nber_rows'].to_i
    step = Math.log(hi / lo) / (CURVE_POINTS - 1)
    cells = (0...CURVE_POINTS).map { |i| (lo * Math.exp(step * i)).round }
    values = cells.map do |c|
      v, _extrapolated = RunResourcePrediction.evaluate(model, nber_rows: rows, nber_cols: c)
      measure == 't' ? minutes(v) : gigabytes(v)
    end
    { cells: cells, values: values, genes: rows, n: model['n'].to_i, max_cells: model['max_nber_cols'].to_i }
  end

  # ---- helpers ------------------------------------------------------------------------------------------------

  def minutes(seconds)
    round_sig(seconds.to_f / 60.0)
  end

  def gigabytes(kb)
    round_sig(kb.to_f / 1e6)
  end

  def round_sig(x, digits = 3)
    return nil unless x.is_a?(Numeric) && x.finite? && x.positive?

    x.round(digits - 1 - Math.log10(x).floor).to_f
  end

  def median(values)
    v = values.select(&:positive?).sort
    return nil if v.empty?

    v[v.size / 2]
  end

  def method_label(method)
    method.label.presence || method.name
  end

  def step_label(step)
    step.label.presence || step.name
  end

  # Project types a method is restricted to (obj_attrs_json project_types, names or tags), as sorted tags; nil when it
  # is offered to every type.
  def audience(method, project_type_tags)
    types = Array(Basic.safe_parse_json(method.obj_attrs_json, {}).then { |h| h.is_a?(Hash) ? h['project_types'] : nil })
    return nil if types.empty?

    types.map { |t| project_type_tags.fetch(t.to_s, t.to_s) }.uniq.sort.join('+')
  end

  def audience_label(audience)
    audience.to_s.split('+').map { |t| AUDIENCE_LABELS.fetch(t, t) }.join(' and ')
  end

  def asap_image(version)
    version && Basic.get_asap_docker(version)
  rescue KeyError # ASAP_DOCKER_NAME unset
    nil
  end

  def run_stats_path(version_id)
    PredModelsBuilder.run_stats_path(version_id)
  rescue KeyError # PROD_DATA_DIR unset
    nil
  end

  def models_dir(version_id)
    RunResourcePrediction.models_dir(version_id)
  rescue KeyError
    nil
  end

  def load_run_stats(path)
    return {} unless path && File.file?(path)

    list = JSON.parse(File.read(path))
    return {} unless list.is_a?(Array)

    list.each_with_object({}) { |e, h| h[e['std_method_id'].to_i] = e if e.is_a?(Hash) }
  rescue JSON::ParserError, SystemCallError => e
    Rails.logger.warn("[MethodScalability] #{path}: #{e.class}: #{e.message}")
    {}
  end
end
