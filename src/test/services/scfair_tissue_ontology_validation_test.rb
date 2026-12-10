# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairTissueOntologyValidationTest < TestBaseWithoutFixtures
  test 'format_prefixes uses CL for primary cell culture' do
    prefixes = Scfair::TissueOntologyValidation.format_prefixes(
      tissue_type: 'primary cell culture',
      organism: 'NCBITaxon:9606',
      default_prefixes: %w[UBERON CVCL]
    )

    assert_includes prefixes, 'CL'
    refute_includes prefixes, 'UBERON'
  end

  test 'semantic_rules uses cell type rules for primary cell culture' do
    rules = Scfair::TissueOntologyValidation.semantic_rules(tissue_type: 'primary cell culture')
    cell_type = Scfair::OntologySemanticRules.rules_for('cell_type_ontology_term_id')

    # Same rules as cell_type, but only "unknown" as a special value ("na" is for cell lines).
    assert_equal cell_type.except(:allowed_special_values), rules.except(:allowed_special_values)
    assert_equal %w[unknown], rules[:allowed_special_values]
  end

  test 'special_values allows "unknown" tissue only for primary cell culture' do
    assert_equal %w[unknown], Scfair::TissueOntologyValidation.special_values(tissue_type: 'primary cell culture')
    assert_empty Scfair::TissueOntologyValidation.special_values(tissue_type: 'tissue')
    assert_empty Scfair::TissueOntologyValidation.special_values(tissue_type: 'cell line')
  end
end
