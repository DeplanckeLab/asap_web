# frozen_string_literal: true

require 'test_helper'

# The DE results table and the Markers picker showed raw run parameters ("all_against_compl:true", empty values).
class RunParamLabelTest < ActionView::TestCase
  include ApplicationHelper

  test 'parameter label: the method attr label, else the humanized key' do
    attrs = { 'all_against_compl' => { 'label' => 'Against all other cells' }, 'fdr' => { 'label' => '' } }
    assert_equal 'Against all other cells', run_param_label('all_against_compl', attrs)
    assert_equal 'Fdr', run_param_label('fdr', attrs), 'blank label falls back to the key'
    assert_equal 'Min pct', run_param_label(:min_pct, attrs)
    assert_equal 'Min pct', run_param_label('min_pct', nil)
  end

  test 'parameter value: blank hidden, booleans as yes/no, long values truncated' do
    assert_nil run_param_display_value(nil)
    assert_nil run_param_display_value('  ')
    assert_equal 'yes', run_param_display_value(true)
    assert_equal 'yes', run_param_display_value('true')
    assert_equal 'no', run_param_display_value(false)
    assert_equal 'no', run_param_display_value('false')
    assert_equal '0.25', run_param_display_value(0.25)
    assert_equal 30, run_param_display_value('x' * 50).size
  end
end

# Scaling offered "Parsing - _StableID" (the cell index) as a covariate to regress out.
class LoomIndexAnnotTest < ActionView::TestCase
  include ApplicationHelper

  test 'the cell and gene indexes are not analysis inputs' do
    assert loom_index_annot?(Annot.new(name: '/col_attrs/_StableID'))
    assert loom_index_annot?(Annot.new(name: '/row_attrs/_StableID'))
    refute loom_index_annot?(Annot.new(name: '/col_attrs/_Depth'))
    refute loom_index_annot?(Annot.new(name: '/col_attrs/CellID'))
    refute loom_index_annot?(nil)
  end
end

# Run pages hid every parameter left at its default (t-SNE listed only its PCA matrix), and the Gene enrichment form did
# not say which DE cutoffs it uses.
class RunParamDefaultsTest < ActionView::TestCase
  include ApplicationHelper

  ATTRS = {
    'perplexity' => { 'label' => 'Perplexity', 'default' => 30 },
    'seed' => { 'label' => 'Seed', 'default' => 42 }
  }.freeze

  test 'compact lists hide defaults; the run page card shows them last, greyed and dashed' do
    run = Run.new
    h_run = { 'seed' => '42', 'perplexity' => '50' }

    compact = display_run_attrs(run, h_run, ATTRS, {})
    assert_includes compact, 'Perplexity'
    refute_includes compact, 'Seed'

    card = display_run_attrs(run, h_run, ATTRS, { mute_defaults: true })
    badges = Nokogiri::HTML.fragment(card).css('span[data-controller="run-param-info"]')
    assert_equal %w[perplexity seed], badges.map { |b| b['data-run-param-info-name-value'] }
    perplexity, seed = badges.to_a
    assert_includes seed['class'], 'border-dashed'
    assert_equal 'Default value', seed['title']
    refute_includes perplexity['class'], 'border-dashed'
    assert_nil perplexity['title']
  end

  test 'Gene enrichment note gives the project DE filter' do
    p = Project.new(de_filter_json: { fc_cutoff: 1.5, fdr_cutoff: 0.01 }.to_json)
    assert_includes ge_de_filter_note(p), 'FDR ≤ 0.01 and |FC| ≥ 1.5'
    assert_includes ge_de_filter_note(Project.new), 'FDR ≤ 0.05 and |FC| ≥ 2'
  end
end
