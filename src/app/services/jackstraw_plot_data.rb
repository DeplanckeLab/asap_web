# frozen_string_literal: true

require 'json'

# Data of the JackStraw card of a run page (runs/_jackstraw_card, jackstraw_plot_controller.js), from the run's
# output.json (jackstraw block) and the QQ table jackstraw.v8.py writes into the Loom:
# - the JackStraw plot, as Seurat's JackStrawPlot draws it: for each PC, the sorted empirical p-values of the genes
#   against the uniform quantiles, on 0-0.1 x 0-0.3 (JackStrawPlot's xmax and ymax);
# - the PC p-values (ScoreJackStraw), as -log10(p) by PC. A p-value of 0 (below double precision) is drawn at
#   -log10(P_FLOOR).
class JackstrawPlotData
  QQ_X_MAX = 0.1
  QQ_Y_MAX = 0.3
  QQ_POINTS = 100 # points per PC curve
  P_FLOOR = 1e-300
  DEFAULT_PC_THRESH = 0.05
  # Okabe-Ito blue and orange, apart under deutan, protan and tritan simulation (CIEDE2000 >= 54)
  COLOURS = { 'significant' => '#0072B2', 'not_significant' => '#E69F00', 'reference' => '#444444' }.freeze
  QQ_READ_TIMEOUT_SECONDS = 30

  class << self
    # Card data of a successful JackStraw run, or nil when its output.json has no usable jackstraw block.
    def for_run(run, project:, project_dir:, h_res:, cache_version: nil)
      qq = qq_for_run(run, project_dir: project_dir, h_res: h_res, cache_version: cache_version)
      data = build(h_res, qq: qq)
      return nil unless data

      data[:downstream_pcs] = downstream_pcs(run, project)
      data
    end

    # h_res: parsed output.json. qq: { 'x' => [...], 'y' => [[PC 1 values], ...] } from read_qq_table, or nil.
    def build(h_res, qq: nil)
      js = h_res.is_a?(Hash) ? h_res['jackstraw'] : nil
      return nil unless js.is_a?(Hash)

      p_values = Array(js['pc_pvalues']).map { |v| Float(v, exception: false) }
      return nil if p_values.empty? || p_values.any? { |v| v.nil? || v.nan? || v.negative? }

      thresh = Float(h_res.dig('parameters', 'pc_thresh') || DEFAULT_PC_THRESH, exception: false) || DEFAULT_PC_THRESH
      significant = p_values.map { |v| v < thresh }
      n_leading = JackstrawV8StdMethods.leading_pcs(h_res) || 0
      {
        n_pcs: p_values.size,
        pc_thresh: thresh,
        n_significant: significant.count(true),
        n_leading: n_leading,
        n_features: js['n_features'],
        n_cells: js['n_cells'],
        pcs: (1..p_values.size).to_a,
        p_values: p_values.map { |v| round_sig(v) },
        neg_log10_p: p_values.map { |v| round_sig(Math.log10([v, P_FLOOR].max).abs) },
        below_floor: p_values.map { |v| v < P_FLOOR },
        floor_neg_log10: -Math.log10(P_FLOOR),
        significant: significant,
        qq: qq_curves(qq, p_values.size),
        x_max: QQ_X_MAX,
        y_max: QQ_Y_MAX,
        colours: COLOURS
      }
    end

    # QQ curves cut to x <= QQ_X_MAX (plus the first point beyond, so that the lines reach the edge), at most
    # QQ_POINTS points each (evenly spaced ranks, first and last kept), 4 significant digits. nil when unusable.
    def qq_curves(qq, n_pcs)
      return nil unless qq.is_a?(Hash)

      x = Array(qq['x']).map { |v| Float(v, exception: false) }
      ys = Array(qq['y'])
      return nil if x.empty? || x.any?(&:nil?) || ys.size != n_pcs
      return nil unless ys.all? { |col| col.is_a?(Array) && col.size == x.size }

      last = x.index { |v| v > QQ_X_MAX } || (x.size - 1)
      idx = thin_indexes(last + 1, QQ_POINTS)
      {
        x: idx.map { |i| round_sig(x[i]) },
        y: ys.map { |col| idx.map { |i| (v = Float(col[i], exception: false)) && !v.nan? ? round_sig(v) : nil } }
      }
    end

    # n evenly spaced indexes among 0...size, the first and the last included
    def thin_indexes(size, n)
      return (0...size).to_a if size <= n

      (0...n).map { |k| (k * (size - 1).to_f / (n - 1)).round }.uniq
    end

    # The PCs UMAP, t-SNE and clustering propose for the PCA this run tested (from the latest JackStraw run on it)
    def downstream_pcs(run, project)
      sel = JackstrawV8StdMethods.selection(Basic.safe_parse_json(run.attrs_json.to_s, {})['input_matrix'])
      annot = sel && Annot.find_by(id: sel['annot_id'])
      return nil unless annot

      JackstrawV8StdMethods.leading_pcs_by_pca_annot(project, [annot])[annot.id]
    end

    def qq_for_run(run, project_dir:, h_res:, cache_version: nil)
      name = qq_dataset_name(h_res)
      return nil unless name

      annot = Annot.where(run_id: run.id, name: name).first
      return nil unless annot&.filepath.present?

      loom = (Pathname.new(project_dir.to_s) + annot.filepath).to_s
      return nil unless File.exist?(loom)

      Rails.cache.fetch(['jackstraw_qq', run.id, name, cache_version], expires_in: 30.days, skip_nil: true) do
        read_qq_table(loom, name, h_res.dig('jackstraw', 'n_pcs').to_i)
      end
    rescue StandardError => e
      Rails.logger.warn("[JackstrawPlotData] QQ table of run #{run&.id} not read: #{e.class}: #{e.message}")
      nil
    end

    def qq_dataset_name(h_res)
      return nil unless h_res.is_a?(Hash)

      name = h_res.dig('parameters', 'output_qq_loom_path').presence
      name ||= Array(h_res['metadata']).map { |m| m.is_a?(Hash) ? m['name'].to_s : '' }.find { |n| n.end_with?('_qq') }
      name.presence
    end

    # The rows of the QQ table with x <= QQ_X_MAX, and the next one: { 'x' => [...], 'y' => [[PC 1], [PC 2], ...] }.
    # Read in the asap_run container with h5py, without the HDF5 file lock (as the other web-side reads).
    def read_qq_table(loom_path, dataset, n_pcs)
      stdout, stderr, status = H5DataService.docker_exec_h5_python3!(
        loom_path.to_s, dataset.to_s, QQ_X_MAX.to_s, n_pcs.to_s,
        stdin_data: QQ_READ_SCRIPT, timeout_seconds: QQ_READ_TIMEOUT_SECONDS
      )
      raise "QQ table read failed (exit #{status&.exitstatus}): #{stderr.to_s.strip[0, 500]}" unless status&.success?

      JSON.parse(stdout)
    end

    def round_sig(v, digits = 4)
      return v if v.zero? || !v.finite?

      v.round(digits - 1 - Math.log10(v.abs).floor)
    end
  end

  QQ_READ_SCRIPT = <<~PY
    import json, sys
    import h5py
    import numpy as np
    path, ds, x_max, n_pcs = sys.argv[1], sys.argv[2], float(sys.argv[3]), int(sys.argv[4])
    with h5py.File(path, "r") as f:
        a = np.asarray(f[ds][...], dtype=np.float64)
    if a.ndim != 2:
        sys.exit("QQ table is not 2D")
    if n_pcs > 0 and a.shape[1] != n_pcs + 1 and a.shape[0] == n_pcs + 1:
        a = a.T
    k = min(int(np.searchsorted(a[:, 0], x_max, side="right")) + 1, a.shape[0])
    a = a[:k]
    def col(v):
        return [None if not np.isfinite(e) else float(e) for e in v]
    print(json.dumps({"x": col(a[:, 0]), "y": [col(a[:, j]) for j in range(1, a.shape[1])]}))
  PY
end
