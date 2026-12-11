# frozen_string_literal: true

require 'minitest/mock'
require_relative 'test_base_without_fixtures'

class ScfairOrganismLabelPairValidatorTest < TestBaseWithoutFixtures
  setup do
    @human = Organism.find_by(tax_id: 9606) || Organism.create!(name: 'Homo sapiens', tax_id: 9606)
    @mouse = Organism.find_by(tax_id: 10090) || Organism.create!(name: 'Mus musculus', tax_id: 10090)
  end

  test 'passes when organism label matches organisms table for term id' do
    result = Scfair::OrganismLabelPairValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/organism' => [@human.name]
      },
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    assert_equal 'passed', result[:valid_checks].first[:status]
  end

  test 'fails when organism label does not match organisms table' do
    result = Scfair::OrganismLabelPairValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/organism' => [@mouse.name]
      },
      format: 'h5ad'
    ).call

    assert_equal 1, result[:errors].size
    assert_match(/must match the name/, result[:errors].first[:message])
    assert_equal 'failed', result[:valid_checks].first[:status]
  end

  # schema.md: the label is the name of the NCBITaxon term, i.e. the NCBI scientific name, which may differ from
  # ASAP's Organism.name.
  test 'compares the label with the NCBI scientific name when the taxonomy has the tax_id' do
    dog = Organism.find_by(tax_id: 9615) || Organism.create!(name: 'Dog', tax_id: 9615)
    scientific = ->(tax_id) { tax_id.to_i == 9615 ? 'Canis lupus familiaris' : nil }

    Scfair::OrganismLabelPairValidator.stub(:ncbi_scientific_name, scientific) do
      passed = Scfair::OrganismLabelPairValidator.new(
        field_values: { 'uns/organism_ontology_term_id' => ['NCBITaxon:9615'], 'uns/organism' => ['Canis lupus familiaris'] },
        format: 'h5ad'
      ).call
      assert_empty passed[:errors]
      assert_equal 'passed', passed[:valid_checks].first[:status]

      if dog.name != 'Canis lupus familiaris'
        failed = Scfair::OrganismLabelPairValidator.new(
          field_values: { 'uns/organism_ontology_term_id' => ['NCBITaxon:9615'], 'uns/organism' => [dog.name] },
          format: 'h5ad'
        ).call
        assert_equal 1, failed[:errors].size
        assert_includes failed[:errors].first[:message], 'expected "Canis lupus familiaris"'
      end

      assert_equal 'Canis lupus familiaris', Scfair::OrganismLabelPairValidator.expected_label(dog)
    end
  end

  test 'falls back to the organisms table name when the taxonomy has no row' do
    Scfair::OrganismLabelPairValidator.stub(:ncbi_scientific_name, ->(_tax_id) { nil }) do
      result = Scfair::OrganismLabelPairValidator.new(
        field_values: { 'uns/organism_ontology_term_id' => ['NCBITaxon:10090'], 'uns/organism' => [@mouse.name] },
        format: 'h5ad'
      ).call
      assert_empty result[:errors]
      assert_equal @mouse.name.strip, Scfair::OrganismLabelPairValidator.expected_label(@mouse)
    end
  end

  test 'fails when term id is unknown in organisms table' do
    result = Scfair::OrganismLabelPairValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:999999'],
        'uns/organism' => ['Unknown species']
      },
      format: 'h5ad'
    ).call

    assert_match(/not a known organism/, result[:errors].first[:message])
  end

  test 'uses extracted label pairs when present' do
    result = Scfair::OrganismLabelPairValidator.new(
      field_values: {
        'uns/organism_ontology_term_id#label_pairs' => ["NCBITaxon:10090 || #{@mouse.name}"]
      },
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    assert_equal 'passed', result[:valid_checks].first[:status]
  end

  test 'uses loom attrs paths' do
    result = Scfair::OrganismLabelPairValidator.new(
      field_values: {
        '/attrs/organism_ontology_term_id' => ['NCBITaxon:10090'],
        '/attrs/organism' => [@mouse.name]
      },
      format: 'loom'
    ).call

    assert_empty result[:errors]
  end

  test 'skips when organism metadata is absent' do
    result = Scfair::OrganismLabelPairValidator.new(
      field_values: {},
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    assert_equal 'skipped', result[:valid_checks].first[:status]
  end
end
