# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'

class ScfairExperimentalConditionValidatorTest < TestBaseWithoutFixtures
  test 'passes when experimental condition columns are absent' do
    result = Scfair::ExperimentalConditionValidator.new(
      field_values: {
        'metadata/obs/columns' => %w[assay tissue_type donor_id]
      },
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    presence = result[:valid_checks].find { |entry| entry[:field] == 'obs/experimental_condition' }
    assert_equal 'passed', presence[:status]
  end

  test 'fails when id column is present but all values are na' do
    result = Scfair::ExperimentalConditionValidator.new(
      field_values: {
        'metadata/obs/columns' => %w[experimental_condition_ontology_term_id],
        'obs/experimental_condition_ontology_term_id' => %w[na na]
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:message].include?('MUST NOT be present') }
  end

  test 'requires label and perturbation_types when id column is present' do
    result = Scfair::ExperimentalConditionValidator.new(
      field_values: {
        'metadata/obs/columns' => %w[experimental_condition_ontology_term_id],
        'obs/experimental_condition_ontology_term_id' => ['CHEBI:16412']
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:message].include?('experimental_condition is required') }
    assert result[:errors].any? { |entry| entry[:message].include?('perturbation_types is required') }
  end

  test 'passes with id label and perturbation_types' do
    result = Scfair::ExperimentalConditionValidator.new(
      field_values: {
        'metadata/obs/columns' => %w[
          experimental_condition_ontology_term_id
          experimental_condition
          perturbation_types
        ],
        'obs/experimental_condition_ontology_term_id' => ['CHEBI:16412'],
        'obs/experimental_condition' => ['lipopolysaccharide'],
        'obs/perturbation_types' => ['chemical']
      },
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    assert_equal 'passed', result[:valid_checks].find { |entry| entry[:field] == 'obs/experimental_condition' }[:status]
  end

  test 'requires perturbation_types when genetic_perturbation_id is present' do
    result = Scfair::ExperimentalConditionValidator.new(
      field_values: {
        'metadata/obs/columns' => %w[genetic_perturbation_id],
        'obs/genetic_perturbation_id' => ['perturb-1']
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:message].include?('perturbation_types is required') }
  end

  PLANT_COLUMNS = %w[experimental_condition_ontology_term_id experimental_condition perturbation_types].freeze

  def plant_condition_check(organism:, ids:, types:)
    result = Scfair::ExperimentalConditionValidator.new(
      field_values: {
        'metadata/obs/columns' => PLANT_COLUMNS,
        'uns/organism_ontology_term_id' => [organism],
        'obs/experimental_condition_ontology_term_id' => ids,
        'obs/experimental_condition' => ids.map { |id| id == 'na' ? 'na' : 'label' },
        'obs/perturbation_types' => types
      },
      format: 'h5ad'
    ).call
    [result, result[:valid_checks].find { |entry| entry[:field] == 'obs.experimental_condition.plant_condition_terms' }]
  end

  # PECO terms loaded in ASAP, all under PECO:0001001 (plant exposure); none loaded = PECO not loaded in ASAP.
  PecoLoaded = Struct.new(:loaded) do
    def exists?(term) = loaded.include?(term)
    def ontology_loaded_for?(_term) = loaded.any?
    def descendant_of?(_term, _root) = true
  end

  test 'accepts PECO terms with a matching perturbation type for Viridiplantae' do
    result, check = Scfair::OntologyLineageResolver.stub(:new, PecoLoaded.new(%w[PECO:0007183])) do
      plant_condition_check(
        organism: 'NCBITaxon:33090',
        ids: ['PECO:0007183', 'na'],
        types: ['environmental', 'no perturbations']
      )
    end

    assert_equal 'passed', check[:status]
    assert_empty result[:errors]
  end

  # Maintainer decision 8: with PECO not loaded in ASAP, PECO terms are not verified (a warning). With PECO loaded, a
  # term missing from it is an error (ScfairExperimentalConditionLoadedOntologiesTest).
  test 'PECO terms not loaded in ASAP are not verified' do
    result, check = Scfair::OntologyLineageResolver.stub(:new, PecoLoaded.new([])) do
      plant_condition_check(organism: 'NCBITaxon:33090', ids: ['PECO:0007183'], types: ['environmental'])
    end

    assert_equal 'warning', check[:status]
    assert_includes check[:message], 'not verified (PECO not loaded in ASAP, existence and descent from PECO:0001001 not ' \
                                     'checked): PECO:0007183'
    assert_empty result[:errors]
  end

  test 'rejects PECO terms outside Viridiplantae' do
    result, check = plant_condition_check(organism: 'NCBITaxon:9606', ids: ['PECO:0007183'], types: ['environmental'])

    assert_equal 'failed', check[:status]
    assert result[:errors].any? { |entry| entry[:message].include?('only allowed for Viridiplantae') }
  end

  test 'rejects no perturbations for an observation carrying a PECO term' do
    result, check = plant_condition_check(organism: 'NCBITaxon:33090', ids: ['PECO:0007183'], types: ['no perturbations'])

    assert_equal 'failed', check[:status]
    assert result[:errors].any? { |entry| entry[:message].include?('MUST include one of chemical, diet, temperature, environmental') }
  end

  test 'accepts environmental as a perturbation type' do
    result, = plant_condition_check(organism: 'NCBITaxon:33090', ids: ['PECO:0007183'], types: ['chemical || environmental'])

    type_check = result[:valid_checks].find { |entry| entry[:field] == 'obs.experimental_condition.perturbation_type_values' }
    assert_equal 'passed', type_check[:status]
  end

  test 'skips the plant condition check without PECO terms' do
    _result, check = plant_condition_check(organism: 'NCBITaxon:9606', ids: ['CHEBI:16412'], types: ['chemical'])

    assert_equal 'skipped', check[:status]
  end

  test 'PECO terms must descend from PECO:0001001 (plant exposure)' do
    # Strict like the real resolver: "one or more descendants of PECO:0001001" excludes the root itself.
    resolver = Struct.new(:edges) do
      def exists?(_term) = true
      def ontology_loaded_for?(_term) = true
      def descendant_of?(term, root, include_self: false) = (include_self && term == root) || edges.include?([term, root])
    end
    edges = [%w[PECO:0007183 PECO:0001001], %w[PECO:0007183 PECO:0007359], %w[PECO:0001001 PECO:0007359]]

    Scfair::OntologyLineageResolver.stub(:new, resolver.new(edges)) do
      _result, ok = plant_condition_check(organism: 'NCBITaxon:33090', ids: ['PECO:0007183'], types: ['chemical'])
      assert_equal 'passed', ok[:status]

      # PECO:0007359 (plant experimental condition) is above plant exposure.
      _result, bad = plant_condition_check(organism: 'NCBITaxon:33090', ids: ['PECO:0007359'], types: ['environmental'])
      assert_equal 'failed', bad[:status]
      assert_includes bad[:message], 'must be under PECO:0001001'

      _result, root = plant_condition_check(organism: 'NCBITaxon:33090', ids: ['PECO:0001001'], types: ['chemical'])
      assert_equal 'failed', root[:status]
    end
  end
end
