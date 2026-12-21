# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# ComplianceAutoFix: label columns rewritten from their ontology IDs, feature_is_filtered computed from the matrices,
# through the fix form's write path.
class ComplianceAutoFixTest < ActiveSupport::TestCase
  TERMS = {
    'CL:1000334' => 'villus tip enterocyte',
    'CL:0000236' => 'B cell',
    'UBERON:0002108' => 'small intestine',
    'NCBITaxon:9606' => 'Homo sapiens'
  }.freeze
  CELL_TYPE_ID = '/col_attrs/cell_type_ontology_term_id'
  CELL_TYPE = '/col_attrs/cell_type'

  setup do
    @user = register_for_test_cleanup(User.create!(email: "autofix_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    @project = create_test_project!(user_id: @user.id)
    @fixer = ComplianceAutoFix.new(@project)
    @pairs = {}
    @attrs = {}
  end

  # Loom reads and term lookups of the planning, from @pairs ({ [id_path, label_path] => pairs }) and @attrs.
  def with_loom(&block)
    pairs = @pairs
    attrs = @attrs
    term = ->(id) { TERMS[id] && Struct.new(:name).new(TERMS[id]) }
    H5DataService.stub(:unique_value_pairs, ->(_loom, a, b) { pairs[[a, b]] }) do
      H5DataService.stub(:read_global_attr_string, ->(_loom, path) { attrs[path] }) do
        CellOntologyTerm.stub(:active_original_by_identifier, term, &block)
      end
    end
  end

  test 'expected labels: term names, joined for several terms, the ID itself for a special value' do
    with_loom do
      assert_equal 'villus tip enterocyte', @fixer.expected_label('cell_type_ontology_term_id', 'CL:1000334')
      assert_equal 'B cell || villus tip enterocyte',
                   @fixer.expected_label('cell_type_ontology_term_id', 'CL:0000236 || CL:1000334')
      special = Array(Scfair::OntologySemanticRules.allowed_special_values_for('cell_type_ontology_term_id')).first
      assert_equal special, @fixer.expected_label('cell_type_ontology_term_id', special) if special
      assert_nil @fixer.expected_label('cell_type_ontology_term_id', 'CL:9999999'), 'unresolvable'
      assert_nil @fixer.expected_label('cell_type_ontology_term_id', 'CL:0000236 || CL:9999999')
      assert_nil @fixer.expected_label('cell_type_ontology_term_id', '')
    end
  end

  test 'a renamed term rewrites the label column from the IDs, with a map covering every ID' do
    @pairs[[CELL_TYPE_ID, CELL_TYPE]] = [
      ['CL:1000334', 'enterocyte of epithelium of small intestine', 1090],
      ['CL:0000236', 'B cell', 50],
      ['CL:9999999', 'some cell', 3] # unresolvable: keeps its label
    ]
    plan = with_loom { @fixer.plan_label_fixes('/x/output.loom') }

    assert_equal [CELL_TYPE], plan.keys
    fix = plan[CELL_TYPE][:fix]
    assert_equal 'resolve_paired', fix[:action]
    assert_equal CELL_TYPE_ID, fix[:source]
    assert_equal({ 'CL:1000334' => 'villus tip enterocyte', 'CL:0000236' => 'B cell', 'CL:9999999' => 'some cell' },
                 JSON.parse(fix[:resolve_map]))
    assert_equal [['CL:1000334', 'enterocyte of epithelium of small intestine', 'villus tip enterocyte']],
                 plan[CELL_TYPE][:changes]
  end

  test 'no fix when every label matches, or when an unresolvable ID carries several labels' do
    @pairs[[CELL_TYPE_ID, CELL_TYPE]] = [['CL:0000236', 'B cell', 50]]
    assert_empty with_loom { @fixer.plan_label_fixes('/x/output.loom') }

    @pairs[[CELL_TYPE_ID, CELL_TYPE]] = [
      ['CL:1000334', 'enterocyte of epithelium of small intestine', 10],
      ['CL:9999999', 'a', 1], ['CL:9999999', 'b', 1]
    ]
    assert_empty with_loom { @fixer.plan_label_fixes('/x/output.loom') }, 'one label per ID in the map: left alone'
  end

  test 'the uns organism label is set from its ID' do
    @attrs['/attrs/organism_ontology_term_id'] = 'NCBITaxon:9606'
    @attrs['/attrs/organism'] = 'human'
    plan = with_loom { @fixer.plan_label_fixes('/x/output.loom') }

    assert_equal({ action: 'set_value', value: 'Homo sapiens' }, plan['/attrs/organism'][:fix])
  end

  def stub_run(before:, after:, label_plan: {})
    reports = [before, after]
    validated = []
    @fixer.define_singleton_method(:find_project_loom_path) { |_project| __FILE__ }
    @fixer.define_singleton_method(:validate!) { |loom| validated << loom; reports.shift }
    @fixer.define_singleton_method(:plan_label_fixes) { |_loom| label_plan }
    validated
  end

  test 'applies the label fixes with the archive policy and computes feature_is_filtered, then validates again' do
    filtered_error = { 'field' => 'var.cross_field.feature_is_filtered', 'message' => '3 features are all zeros in X' }
    label_plan = { CELL_TYPE => { fix: { action: 'resolve_paired', source: CELL_TYPE_ID, resolve_map: '{}' },
                                  changes: [%w[CL:1000334 old new]] } }
    validated = stub_run(before: { 'errors' => [filtered_error, { 'field' => 'x', 'message' => 'other' }] },
                         after: { 'errors' => [{ 'field' => 'x', 'message' => 'other' }] }, label_plan: label_plan)
    applied = []
    computed = []
    @fixer.define_singleton_method(:apply_compliance_fixes) do |_project, _loom, fixes, previous_metadata_policy:|
      applied << [fixes, previous_metadata_policy]
      { status: 'ok', applied: [], errors: [], computed_paths: [], n_files: 1 }
    end

    result = ComplianceComputedFixJob.stub(:perform_now, ->(*args) { computed << args; { 'loom' => {} } }) do
      @fixer.call
    end

    assert_equal 'fixed', result[:status]
    assert_equal [2, 1], [result[:errors_before], result[:errors_after]]
    assert_equal ['x: other'], result[:remaining]
    assert_equal [[{ CELL_TYPE => label_plan[CELL_TYPE][:fix] }, 'archive']], applied
    assert_equal 1, computed.size
    assert computed.first[1].end_with?('/feature_is_filtered')
    assert_equal({ 'validate' => false }, computed.first[3])
    assert_equal 2, validated.size
  end

  test 'nothing to fix, and a plan without apply, change nothing' do
    stub_run(before: { 'errors' => [{ 'field' => 'x', 'message' => 'other' }] }, after: nil)
    @fixer.define_singleton_method(:apply_compliance_fixes) { |*| flunk 'must not write' }
    assert_equal 'nothing_to_fix', @fixer.call[:status]

    fixer = ComplianceAutoFix.new(@project)
    @fixer = fixer
    stub_run(before: { 'errors' => [{ 'field' => 'var.cross_field.feature_is_filtered', 'message' => 'm' }] }, after: nil)
    fixer.define_singleton_method(:apply_compliance_fixes) { |*| flunk 'must not write' }
    ComplianceComputedFixJob.stub(:perform_now, ->(*) { flunk 'must not compute' }) do
      result = fixer.call(apply: false)
      assert_equal 'planned', result[:status]
      assert result[:plan][:feature_is_filtered]
    end
  end

  test 'a failed computation raises' do
    stub_run(before: { 'errors' => [{ 'field' => 'var.cross_field.feature_is_filtered', 'message' => 'm' }] }, after: {})
    ComplianceComputedFixJob.stub(:perform_now, nil) do
      assert_raises(RuntimeError) { @fixer.call }
    end
  end
end
