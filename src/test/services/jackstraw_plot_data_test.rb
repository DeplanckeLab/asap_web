# frozen_string_literal: true

require 'test_helper'

# Data and card of the JackStraw run page: PC p-values by PC, the JackStraw plot curves, the text above them.
class JackstrawPlotDataTest < ActiveSupport::TestCase
  # output.json of jackstraw.v8.py: n leading significant PCs, then non-significant ones
  def h_res(p, leading: nil, pc_thresh: 0.05, qq_path: '/attrs/_jackstraw_1_jackstraw_qq')
    js = { 'pc_pvalues' => p, 'n_pcs' => p.size, 'n_features' => 2000, 'n_cells' => 2700 }
    js['n_leading_significant_pcs'] = leading if leading
    params = { 'pc_thresh' => pc_thresh }
    params['output_qq_loom_path'] = qq_path if qq_path
    { 'parameters' => params, 'jackstraw' => js }
  end

  # QQ table as read_qq_table returns it: x = ppoints, one sorted column of gene p-values per PC
  def qq_table(n_points, n_pcs)
    x = (1..n_points).map { |i| (i - 0.5) / n_points }
    { 'x' => x, 'y' => (1..n_pcs).map { |k| x.map { |v| k == 1 ? 0.0 : v**(1.0 / k) } } }
  end

  test 'PC p-values: significance, leading PCs, and p = 0 drawn at the 1e-300 floor' do
    d = JackstrawPlotData.build(h_res([0.0, 1e-12, 0.2, 0.001, 1.0], leading: 2))
    assert_equal 5, d[:n_pcs]
    assert_equal [1, 2, 3, 4, 5], d[:pcs]
    assert_equal [true, true, false, true, false], d[:significant]
    assert_equal 3, d[:n_significant]
    assert_equal 2, d[:n_leading]
    assert_equal [300.0, 12.0, 0.699, 3.0, 0.0], d[:neg_log10_p]
    assert_equal [true, false, false, false, false], d[:below_floor]
    assert_equal 300.0, d[:floor_neg_log10]
    assert_equal 0.05, d[:pc_thresh]
    assert_not d[:neg_log10_p].last.to_s.start_with?('-'), 'p = 1 gives 0, not -0.0'
    assert_equal '#0072B2', d[:colours]['significant']
    assert_equal '#E69F00', d[:colours]['not_significant']
  end

  test 'the PC threshold of the run is used, and leading PCs are computed when output.json lacks them' do
    d = JackstrawPlotData.build(h_res([1e-5, 0.005, 0.02, 1e-4], pc_thresh: 0.01))
    assert_equal [true, true, false, true], d[:significant]
    assert_equal 2, d[:n_leading]
    assert_equal 0.01, d[:pc_thresh]
  end

  test 'no card without usable PC p-values' do
    assert_nil JackstrawPlotData.build({})
    assert_nil JackstrawPlotData.build({ 'jackstraw' => { 'pc_pvalues' => [] } })
    assert_nil JackstrawPlotData.build(h_res([0.1, nil]))
    assert_nil JackstrawPlotData.build(h_res([0.1, -1]))
    assert_nil JackstrawPlotData.build(nil)
  end

  test 'JackStraw plot curves: cut at x = 0.1 (first point beyond kept), at most 100 points, NaN as gaps' do
    qq = qq_table(2000, 3)
    qq['y'][2][0] = Float::NAN
    curves = JackstrawPlotData.qq_curves(qq, 3)
    assert_equal 100, curves[:x].size
    assert_equal 0.00025, curves[:x].first
    assert_equal 0.1003, curves[:x].last # 201st point (x = 0.10025): the line reaches the edge of the plot
    assert_equal 3, curves[:y].size
    assert(curves[:y].all? { |col| col.size == 100 })
    assert(curves[:y][0].all?(&:zero?))
    assert_nil curves[:y][2][0]
    assert_equal 0.03536, curves[:y][1][1] # sqrt(0.00125) = 0.0353553..., 4 significant digits

    short = JackstrawPlotData.qq_curves(qq_table(50, 2), 2)
    assert_equal 6, short[:x].size # x = 0.01 ... 0.11: kept whole
  end

  test 'no JackStraw plot from an unusable QQ table' do
    assert_nil JackstrawPlotData.qq_curves(nil, 2)
    assert_nil JackstrawPlotData.qq_curves(qq_table(50, 2), 3)
    bad = qq_table(50, 2)
    bad['y'][1] = bad['y'][1].first(10)
    assert_nil JackstrawPlotData.qq_curves(bad, 2)
    assert_nil JackstrawPlotData.qq_curves({ 'x' => [], 'y' => [] }, 0)
  end

  test 'thin_indexes keeps the first and last rank, evenly spaced' do
    assert_equal [0, 1, 2], JackstrawPlotData.thin_indexes(3, 100)
    idx = JackstrawPlotData.thin_indexes(201, 100)
    assert_equal 100, idx.size
    assert_equal [0, 200], [idx.first, idx.last]
    assert_equal idx.sort.uniq, idx
  end

  test 'the QQ dataset comes from parameters, else from the metadata entries' do
    assert_equal '/attrs/_jackstraw_3_jackstraw_qq', JackstrawPlotData.qq_dataset_name(h_res([0.1], qq_path: '/attrs/_jackstraw_3_jackstraw_qq'))
    from_meta = { 'metadata' => [{ 'name' => '/row_attrs/_jackstraw_3_jackstraw' }, { 'name' => '/attrs/_jackstraw_3_jackstraw_qq' }] }
    assert_equal '/attrs/_jackstraw_3_jackstraw_qq', JackstrawPlotData.qq_dataset_name(from_meta)
    assert_nil JackstrawPlotData.qq_dataset_name({ 'metadata' => [] })
  end

  test 'for_run: no QQ annot means no JackStraw plot, the PC p-values are still shown' do
    run = Run.new(id: 0, attrs_json: '{}')
    d = JackstrawPlotData.for_run(run, project: nil, project_dir: '/nonexistent', h_res: h_res([0.0, 0.3], leading: 1))
    assert_equal 2, d[:n_pcs]
    assert_nil d[:qq]
    assert_nil d[:downstream_pcs]
  end

  test 'card: counts, downstream default, legend encoded twice, both plots' do
    d = JackstrawPlotData.build(h_res([0.0] * 24 + [0.3, 0.01] + [1.0] * 24, leading: 24), qq: qq_table(2000, 50))
    d[:downstream_pcs] = 24
    html = ApplicationController.render(partial: 'runs/jackstraw_card', locals: { d: d })
    text = CGI.unescapeHTML(html.gsub(/<[^>]+>/, ' ')).squish
    assert_includes text, '25 of the 50 PCs tested are significant (JackStraw p < 0.05); the first 24 all are'
    assert_includes text, 'start from 24 PCs by default'
    assert_includes text, 'drawn at 300' # p = 0 explained once, under the plot
    assert_includes html, 'data-controller="jackstraw-plot"'
    assert_includes html, 'data-jackstraw-plot-target="qq"'
    assert_includes html, 'data-jackstraw-plot-target="pvalues"'
    # Legend: colour plus line type and marker shape
    assert_includes html, 'Significant PC (p &lt; 0.05)'
    assert_includes html, 'stroke-dasharray'
    data = JSON.parse(CGI.unescapeHTML(html[/data-jackstraw-plot-data-value="([^"]*)"/, 1]))
    assert_equal 50, data['n_pcs']
    assert_equal 100, data['qq']['x'].size

    no_qq = JackstrawPlotData.build(h_res([0.001, 0.4], leading: 1))
    html = ApplicationController.render(partial: 'runs/jackstraw_card', locals: { d: no_qq })
    assert_includes html, 'could not be read from the Loom file'
    assert_not_includes html, 'start from'
    assert_not_includes html, 'drawn at 300'
  end
end
