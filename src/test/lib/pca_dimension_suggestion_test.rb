require 'test_helper'

class PcaDimensionSuggestionTest < ActionView::TestCase
  # Standard deviations falling fast for 5 PCs, then slowly: the farthest point from the line through PC 1 and PC 30
  def curve
    (1..50).map { |k| k <= 5 ? 10.0 - 1.6 * (k - 1) : 3.6 - 0.02 * (k - 5) }
  end

  test 'elbow is the perpendicular-line point of the first 30 standard deviations, as findPC' do
    s = PcaDimensionSuggestion.compute(variance: curve.map { |sd| sd**2 }, n_cells: 100_000, n_features: 2_000)
    assert_equal 5, s[:elbow]
    assert_equal 50, s[:n_pcs]
    # noise edge (1 + sqrt(2000 / 100000))^2 = 1.302; every PC here has variance above it
    assert_in_delta 1.3028, s[:noise_threshold], 1e-4
    assert_equal 50, s[:above_noise]
  end

  test 'PCs above the noise edge are counted' do
    v = [50.0, 20.0, 8.0, 3.0, 1.5, 1.2, 1.1, 1.0, 0.9]
    s = PcaDimensionSuggestion.compute(variance: v, n_cells: 1_000_000, n_features: 2_000)
    assert_in_delta 1.0914, s[:noise_threshold], 1e-4   # (1 + sqrt(2000 / 1e6))^2
    assert_equal 7, s[:above_noise]                       # down to 1.1
  end

  test 'unusable variances give nil' do
    assert_nil PcaDimensionSuggestion.compute(variance: nil, n_cells: 10, n_features: 10)
    assert_nil PcaDimensionSuggestion.compute(variance: [3.0, 2.0], n_cells: 10, n_features: 10)
    assert_nil PcaDimensionSuggestion.compute(variance: [3.0, 'x', 1.0], n_cells: 10, n_features: 10)
  end

  test 'the card shows the range and the scree plot' do
    s = PcaDimensionSuggestion.compute(variance: curve.map { |sd| sd**2 }, n_cells: 100_000, n_features: 2_000)
    html = render(partial: 'runs/pca_dimension_card', locals: { s: s })
    assert_includes html, 'Suggested range: <strong>5</strong> to'
    assert_includes html, '50 or more'
    assert_equal 50, html.scan('<circle').size
    File.write(ENV['DUMP_PCA_CARD'], html) if ENV['DUMP_PCA_CARD'].present?
  end
end
