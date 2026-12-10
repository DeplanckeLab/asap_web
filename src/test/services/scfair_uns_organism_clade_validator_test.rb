# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

# schema.md organism_ontology_term_id: "this MUST be NCBITaxon:33208 for Metazoa or NCBITaxon:33090 for
# Viridiplantae, or a descendant of either".
class ScfairUnsOrganismCladeValidatorTest < TestBaseWithoutFixtures
  FIELD = 'ontology.semantics.organism_ontology_term_id.lineage'

  LineageStub = Struct.new(:lineages, :available, keyword_init: true) do
    def self_and_ancestors(tax_id)
      lineages.fetch(tax_id.to_i, [tax_id.to_i])
    end

    def taxonomy_available?
      available
    end
  end

  # NCBI lineages (self first, root last), trimmed to a few ranks.
  LINEAGES = {
    9606 => [9606, 9605, 9604, 7711, 33208, 33154, 2759, 131_567, 1],
    3702 => [3702, 3701, 3700, 58_024, 3193, 35_493, 33_090, 2759, 131_567, 1],
    4932 => [4932, 4930, 4893, 4891, 4751, 33_154, 2759, 131_567, 1],
    562 => [562, 561, 543, 91_347, 1224, 2, 131_567, 1]
  }.freeze

  def validate(organism, available: true)
    Scfair::UnsOrganismCladeValidator.new(
      field_values: { 'uns/organism_ontology_term_id' => [organism] },
      format: 'h5ad',
      lineage: LineageStub.new(lineages: LINEAGES, available: available)
    ).call
  end

  def check(result)
    result[:valid_checks].find { |entry| entry[:field] == FIELD }
  end

  test 'clades come from rules.yaml' do
    assert_equal %w[NCBITaxon:33208 NCBITaxon:33090],
                 Scfair::Rules.ontology_field('organism_ontology_term_id')[:allowed_clades].map(&:to_s)
  end

  test 'passes descendants of Metazoa and Viridiplantae' do
    assert_equal 'passed', check(validate('NCBITaxon:9606'))[:status]
    assert_equal 'passed', check(validate('NCBITaxon:3702'))[:status]
    assert_match(/descendant of NCBITaxon:33090/, check(validate('NCBITaxon:3702'))[:message])
  end

  test 'passes the clade terms themselves, even without the taxonomy table' do
    assert_equal 'passed', check(validate('NCBITaxon:33208', available: false))[:status]
    assert_equal 'passed', check(validate('NCBITaxon:33090'))[:status]
  end

  test 'fails fungi and bacteria' do
    %w[NCBITaxon:4932 NCBITaxon:562].each do |organism|
      result = validate(organism)

      assert_equal 'failed', check(result)[:status], organism
      assert_equal [{ field: FIELD, message: "organism_ontology_term_id must be NCBITaxon:33208 or NCBITaxon:33090 or a descendant (found #{organism})" }],
                   result[:errors]
    end
  end

  # Maintainer decision 8: a kingdom ASAP cannot check for lack of data is "not verified", a warning.
  test 'warns not verified when the taxonomy is not loaded or the taxon is not in it' do
    not_loaded = check(validate('NCBITaxon:4932', available: false))
    assert_equal 'warning', not_loaded[:status]
    assert_equal 'Organism kingdom not verified: NCBI taxonomy not loaded in ASAP', not_loaded[:message]

    unknown = validate('NCBITaxon:123456789')
    assert_equal 'warning', check(unknown)[:status]
    assert_equal 'Organism kingdom not verified: NCBITaxon:123456789 is not in the ASAP NCBI taxonomy table', check(unknown)[:message]
    assert_empty unknown[:errors]
  end

  test 'skips when the organism is missing or not an NCBITaxon term' do
    assert_equal 'skipped', check(validate(''))[:status]
    assert_equal 'skipped', check(validate('9606'))[:status]
  end
end
