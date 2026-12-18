# frozen_string_literal: true

# Suggested range for the number of PCs, from the per-PC variances a PCA run stores (output.json pca_sc.variance):
# - lower end: findPC's default method (Zhuang et al. 2022, Bioinformatics 38:2949, doi:10.1093/bioinformatics/btac235),
#   the "perpendicular line" elbow of the standard deviations of the first 30 PCs, computed as findPC.R does;
# - upper end: the PCs whose variance is above the Marchenko-Pastur noise edge for unit-variance noise,
#   (1 + sqrt(genes / cells))^2: SCTransform residuals and z-scored genes have unit variance where there is no signal.
# Seurat and benchmarks (pipeComp, Germain et al. 2020) find the elbow too conservative and advise erring high.
module PcaDimensionSuggestion
  ELBOW_PCS = 30

  module_function

  # variance: per-PC variances, largest first. Returns nil when they cannot be used.
  def compute(variance:, n_cells:, n_features:)
    v = Array(variance).map { |x| Float(x, exception: false) }
    return nil if v.size < 3 || v.any? { |x| x.nil? || !x.finite? || x.negative? }

    sdev = v.map { |x| Math.sqrt(x) }
    threshold = nil
    above = nil
    if n_cells.to_i.positive? && n_features.to_i.positive?
      threshold = (1 + Math.sqrt(n_features.to_f / n_cells.to_f))**2
      above = v.count { |x| x > threshold }
    end
    { n_pcs: v.size, sdev: sdev, elbow: elbow(sdev.first([ELBOW_PCS, sdev.size].min)),
      noise_threshold: threshold, above_noise: above }
  end

  # findPC.R "perpendicular line": the PC farthest from the line through the first and the last point
  # (x = PC number, y = standard deviation, in raw units); the first one on ties, as which.max
  def elbow(sdev)
    n = sdev.size
    ax = 1.0
    ay = sdev[0]
    bx = n.to_f
    by = sdev[n - 1]
    len = Math.hypot(bx - ax, by - ay)
    best = 2
    best_d = -1.0
    (2..(n - 1)).each do |i|
      d = ((bx - ax) * (sdev[i - 1] - ay) - (by - ay) * (i - ax)).abs / len
      if d > best_d
        best = i
        best_d = d
      end
    end
    best
  end
end
