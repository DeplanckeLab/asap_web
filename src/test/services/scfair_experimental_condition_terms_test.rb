# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'

class ScfairExperimentalConditionTermsTest < TestBaseWithoutFixtures
  KEY = Scfair::ObsCombinations::KEY
  COLUMNS = %w[experimental_condition_ontology_term_id experimental_condition perturbation_types].freeze

  # EFO:0002757 (high fat diet) is under EFO:0002755 (diet); CHEBI:25000 under CHEBI:50906 (role).
  LineageStub = Struct.new(:edges) do
    def exists?(_term) = true
    def descendant_of?(term, root) = edges.include?([term, root])
  end
  EDGES = [%w[EFO:0002757 EFO:0002755], %w[CHEBI:25000 CHEBI:50906]].freeze

  def validate(ids, rows: nil, types: ['chemical'])
    values = {
      Scfair::Rules.metadata_column_list_key('obs') => COLUMNS,
      'obs/experimental_condition_ontology_term_id' => ids,
      'obs/experimental_condition' => ids.map { |id| id == 'na' ? 'na' : 'label' },
      'obs/perturbation_types' => types
    }
    values[KEY] = { 'experimental_condition' => { 'columns' => COLUMNS, 'rows' => rows } } if rows
    Scfair::OntologyLineageResolver.stub(:new, LineageStub.new(EDGES)) do
      Scfair::ExperimentalConditionValidator.new(field_values: values, format: 'h5ad').call
    end
  end

  def check(result, name)
    result[:valid_checks].find { |c| c[:field] == "obs.experimental_condition.#{name}" }
  end

  test 'accepts chemical, protein, antibody, diet and temperature terms' do
    result = validate(['CHEBI:16412 || EFO:0001702 || EFO:0002757 || anti-uniprot:Q99467 || uniprot:P05112', 'na'])

    assert_equal 'passed', check(result, 'terms')[:status], result[:errors].inspect
  end

  test 'rejects forbidden CHEBI terms, forbidden branches, other EFO terms and unknown prefixes' do
    result = validate(['CHEBI:24431', 'CHEBI:25000', 'EFO:0000001', 'MONDO:0000001', 'uniprot:not-an-accession', 'na'])
    message = check(result, 'terms')[:message]

    assert_equal 'failed', check(result, 'terms')[:status]
    assert_includes message, 'CHEBI:24431 is a CHEBI term that MUST NOT be used'
    assert_includes message, 'CHEBI:25000 is under CHEBI:50906'
    assert_includes message, 'EFO:0000001: EFO terms must be diet'
    assert_includes message, 'MONDO:0000001: not a CHEBI, UniProt'
    assert_includes message, 'uniprot:not-an-accession: not a UniProt accession'
  end

  test 'rejects na combined with condition terms' do
    result = validate(['CHEBI:16412 || na'])

    assert_match(/cannot be combined/, check(result, 'terms')[:message])
  end

  test 'perturbation_types must match the condition terms of each cell' do
    good = validate(%w[CHEBI:16412 EFO:0002757 na], rows: [
      ['CHEBI:16412', 'lipopolysaccharide', 'chemical', 5],
      ['CHEBI:16412 || EFO:0002757', 'lipopolysaccharide || high fat diet', 'chemical || diet || genetic', 2],
      ['na', 'na', 'no perturbations', 3],
      ['na', 'na', 'genetic', 1]
    ])
    assert_equal 'passed', check(good, 'perturbation_type_derivation')[:status], good[:errors].inspect

    bad = validate(%w[CHEBI:16412 EFO:0001702 na], rows: [
      ['CHEBI:16412', 'lipopolysaccharide', 'diet', 5],
      ['EFO:0001702', 'temperature', 'no perturbations', 2],
      ['na', 'na', 'chemical', 3]
    ])
    message = check(bad, 'perturbation_type_derivation')[:message]
    assert_equal 'failed', check(bad, 'perturbation_type_derivation')[:status]
    assert_includes message, 'missing chemical; unexpected diet'
    assert_includes message, 'EFO:0001702 with "no perturbations"'
  end

  test 'without combinations only checks that required types appear somewhere' do
    ok = validate(%w[CHEBI:16412 na], types: ['chemical', 'no perturbations'])
    assert_equal 'passed', check(ok, 'perturbation_type_derivation')[:status]

    missing = validate(%w[CHEBI:16412 na], types: ['no perturbations'])
    assert_match(/no observation lists chemical/, check(missing, 'perturbation_type_derivation')[:message])
  end
end
