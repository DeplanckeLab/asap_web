# frozen_string_literal: true

require 'test_helper'
require Rails.root.join('lib/scaling_v8_std_methods').to_s

class ScalingV8StdMethodsTest < ActiveSupport::TestCase
  Row = Struct.new(:attrs_json, :command_json, :attr_layout_json)

  # Shaped like the Scanpy Scaling row of asap-test (18 Dec 2026 form survey)
  def scanpy_row
    Row.new(
      { 'input_matrix' => { 'widget' => 'input_data', 'label' => 'Input matrix' },
        'zero_center' => { 'widget' => 'checkbox', 'label' => 'Zero center' },
        'max_value' => { 'widget' => 'textfield', 'label' => 'Max value', 'type' => 'float', 'min_val' => 0 } }.to_json,
      { 'program' => 'python scaling.v8.py',
        'opts' => [{ 'opt' => '-f', 'param_key' => 'input_matrix_filename' }, { 'opt' => '--max_value', 'param_key' => 'max_value' }] }.to_json,
      [{ 'horiz_elements' => [{ 'type' => 'card', 'card-header' => 'Input data', 'attr_list' => ['input_matrix'] },
                              { 'type' => 'card', 'card-header' => 'Parameters', 'attr_list' => %w[zero_center max_value] }] }].to_json
    )
  end

  def apply(row)
    f = ScalingV8StdMethods.patched_fields(row)
    Row.new(f[:attrs_json], f[:command_json], f[:attr_layout_json] || row.attr_layout_json)
  end

  test 'adds the features field after the input matrix, its option, and folds the Scanpy options' do
    out = apply(scanpy_row)
    attrs = JSON.parse(out.attrs_json)
    assert_equal 'input_data', attrs['variable_features_dataset']['widget']
    assert_equal({ 'skip_input_methods' => ['seurat_sct'] }, attrs['variable_features_dataset']['preselect_from_input_lineage'])
    assert_equal true, attrs['zero_center']['advanced']
    assert_equal true, attrs['max_value']['advanced']
    assert_equal 0, attrs['max_value']['min_val'], 'existing keys are kept'

    opts = JSON.parse(out.command_json)['opts']
    assert_equal 1, opts.count { |o| o['opt'] == '--features' }
    assert_equal({ 'opt' => '--features', 'param_key' => 'variable_features_dataset', 'omit_when_null' => true }, opts.last)

    cards = JSON.parse(out.attr_layout_json).first['horiz_elements']
    assert_equal %w[input_matrix variable_features_dataset], cards[0]['attr_list']
    assert_equal %w[zero_center max_value], cards[1]['attr_list']
  end

  test 'running it twice changes nothing more' do
    once = apply(scanpy_row)
    twice = apply(once)
    assert_equal JSON.parse(once.attrs_json), JSON.parse(twice.attrs_json)
    assert_equal JSON.parse(once.command_json), JSON.parse(twice.command_json)
    assert_equal JSON.parse(once.attr_layout_json), JSON.parse(twice.attr_layout_json)
  end

  test 'Seurat row: no Scanpy options to fold, no layout leaves the layout alone' do
    row = Row.new({ 'input_matrix' => {}, 'covariates' => { 'widget' => 'input_data' } }.to_json,
                  { 'program' => 'Rscript scaling.v8.R', 'opts' => [] }.to_json, nil)
    f = ScalingV8StdMethods.patched_fields(row)
    attrs = JSON.parse(f[:attrs_json])
    refute attrs['covariates'].key?('advanced')
    refute attrs.key?('zero_center')
    assert_nil f[:attr_layout_json]
  end
end
