# frozen_string_literal: true

require 'test_helper'

# required_if rules with "min": the doublet Sample field is required from 100,000 cells in the input matrix.
class ReqsRequiredIfMinTest < ActiveSupport::TestCase
  ATTRS = {
    'sample_meta' => {
      'label' => 'Sample (capture)',
      'widget' => 'input_data',
      'min_nber_items' => 0,
      'constraints' => { 'required_if' => [{ 'attr' => 'input_matrix.nber_cols', 'min' => 100_000 }] }
    }
  }.freeze

  def errors_for(values)
    ReqsController.new.send(:validate_required_if_constraints, ATTRS, values)
  end

  test 'required when the selected input has 100,000 cells or more' do
    values = { 'input_matrix' => [{ 'run_id' => '1', 'output_attr_name' => 'output_matrix', 'nber_cols' => 1_306_127 }] }
    assert_equal ['Sample (capture): This field is required'], errors_for(values)
    assert_equal ['Sample (capture): This field is required'], errors_for(values.merge('sample_meta' => []))
  end

  test 'not required below 100,000 cells or once filled' do
    small = { 'input_matrix' => [{ 'nber_cols' => 99_999 }] }
    assert_empty errors_for(small)
    filled = { 'input_matrix' => [{ 'nber_cols' => 1_306_127 }], 'sample_meta' => [{ 'output_dataset' => '/col_attrs/sample' }] }
    assert_empty errors_for(filled)
  end

  test 'equals rules still compare values' do
    attrs = { 'x' => { 'label' => 'X', 'constraints' => { 'required_if' => [{ 'attr' => 'mode', 'equals' => 'custom' }] } } }
    controller = ReqsController.new
    assert_equal ['X: This field is required'], controller.send(:validate_required_if_constraints, attrs, { 'mode' => 'custom' })
    assert_empty controller.send(:validate_required_if_constraints, attrs, { 'mode' => 'auto' })
  end
end
