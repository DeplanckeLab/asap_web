require 'test_helper'

class InputOptionLineageDataTest < ActionView::TestCase
  include ApplicationHelper

  FakeMethod = Struct.new(:name)
  FakeRun = Struct.new(:id, :lineage_run_ids, :attrs_json, :std_method)

  test 'input matrix options carry their ancestry, the run itself included, and method' do
    run = FakeRun.new(15, '3,7', '{}', FakeMethod.new('seurat_sct'))
    assert_equal({ 'ancestry-run-ids' => '3,7,15', 'std-method-name' => 'seurat_sct' },
                 input_option_lineage_data('input_matrix', {}, run))
  end

  test 'options of a lineage pre-selected widget carry the run their run took as input matrix' do
    attr = { 'preselect_from_input_lineage' => { 'skip_input_methods' => ['seurat_sct'] } }
    stored_as_string = FakeRun.new(21, '3', { 'input_matrix' => '[{"run_id":7,"annot_id":1}]' }.to_json, nil)
    stored_as_object = FakeRun.new(22, '3', { 'input_matrix' => { 'run_id' => 8 } }.to_json, nil)
    assert_equal({ 'input-run-id' => '7' }, input_option_lineage_data('variable_features_dataset', attr, stored_as_string))
    assert_equal({ 'input-run-id' => '8' }, input_option_lineage_data('variable_features_dataset', attr, stored_as_object))
    assert_equal({}, input_option_lineage_data('variable_features_dataset', {}, stored_as_string))
    assert_equal({}, input_option_lineage_data('input_matrix', {}, nil))
  end
end
