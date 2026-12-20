# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairRulesMultiValueFieldsTest < TestBaseWithoutFixtures
  test 'lists schema fields that allow delimiter-separated multi-values' do
    names = Scfair::Rules.multi_value_field_names

    assert_includes names, 'disease_ontology_term_id'
    assert_includes names, 'disease'
    assert_includes names, 'experimental_condition_ontology_term_id'
    assert_includes names, 'experimental_condition'
    assert_includes names, 'self_reported_ethnicity_ontology_term_id'
    assert_includes names, 'self_reported_ethnicity'
    assert_includes names, 'genetic_perturbation_id'
    assert_includes names, 'perturbation_types'
    assert_includes names, 'cell_type_ontology_term_id'
    assert_includes names, 'cell_type'
    assert_includes names, 'development_stage_ontology_term_id'
    assert_includes names, 'development_stage'
    assert_includes names, 'tissue_ontology_term_id'
    assert_includes names, 'tissue'

    refute_includes names, 'assay_ontology_term_id'
  end

  test 'development_stage ontology semantics require sorted multi-value ordering' do
    rules = Scfair::OntologySemanticRules.rules_for('development_stage_ontology_term_id')

    assert rules[:sorted_multi]
  end

  test 'cell_type ontology semantics require sorted multi-value ordering' do
    rules = Scfair::OntologySemanticRules.rules_for('cell_type_ontology_term_id')

    assert rules[:sorted_multi]
  end

  test 'tissue ontology semantics require sorted multi-value ordering' do
    rules = Scfair::OntologySemanticRules.rules_for('tissue_ontology_term_id')

    assert rules[:sorted_multi]
  end

  test 'disease ontology semantics require sorted multi-value ordering' do
    rules = Scfair::OntologySemanticRules.rules_for('disease_ontology_term_id')

    assert rules[:sorted_multi]
  end

  test 'obs_field_name_from_path extracts obs column from loom paths' do
    assert_equal 'cell_type_ontology_term_id', Scfair::Rules.obs_field_name_from_path('/col_attrs/cell_type_ontology_term_id')
    assert_equal 'cell_type_ontology_term_id', Scfair::Rules.obs_field_name_from_path('col_attrs/cell_type_ontology_term_id')
    assert_equal 'organism_ontology_term_id', Scfair::Rules.obs_field_name_from_path('/attrs/organism_ontology_term_id')
  end

  test 'compliance_field_message_paths includes var logical paths for row_attrs' do
    Scfair::Rules.with_bundle('scfair_7_1_0') do
      paths = Scfair::Rules.compliance_field_message_paths('/row_attrs/feature_name')
      assert_includes paths, '/row_attrs/feature_name'
      assert_includes paths, 'var/feature_name'
    end
  end

  test 'compliance_field_message_paths includes h5ad and ensembl check ids' do
    paths = Scfair::Rules.compliance_field_message_paths('/attrs/ensembl_release')

    assert_includes paths, '/attrs/ensembl_release'
    assert_includes paths, 'uns/ensembl_release'
    assert_includes paths, 'uns.ensembl.release'
  end

  test 'the feature_is_filtered group gets the error of the check against X and raw.X' do
    assert_includes Scfair::Rules.compliance_field_message_paths('/row_attrs/feature_is_filtered'),
                    'var.cross_field.feature_is_filtered'
    refute_includes Scfair::Rules.compliance_field_message_paths('/row_attrs/feature_name'),
                    'var.cross_field.feature_is_filtered'
  end

  test 'a fix form compute_action outside the known ones is refused' do
    bundle = Scfair::Rules.current_bundle
    assert_nil bundle.send(:fix_form_compute_action, nil)
    assert_equal 'from_matrices', bundle.send(:fix_form_compute_action, 'from_matrices')
    error = assert_raises(ArgumentError) { bundle.send(:fix_form_compute_action, 'from_thin_air') }
    assert_match(/compute_action must be one of from_matrices/, error.message)
  end
end
