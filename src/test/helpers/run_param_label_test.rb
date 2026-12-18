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
