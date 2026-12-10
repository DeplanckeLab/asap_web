# frozen_string_literal: true

require_relative '../services/test_base_without_fixtures'
require 'minitest/mock'

# The fix form offers, for development_stage, every prefix the validator allows for the organism
# (Scfair::Rules.organism_dev_stage_prefixes_for), not only the most specific mapped one.
class ComplianceDevStagePrefixesTest < TestBaseWithoutFixtures
  LineageStub = Struct.new(:lineages) do
    def self_and_ancestors(tax_id)
      lineages.fetch(tax_id.to_i, [tax_id.to_i])
    end
  end
  # Drosophila pseudoobscura (7237) is under Diptera (7147); Arabidopsis thaliana (3702) under Viridiplantae (33090).
  LINEAGES = {
    7237 => [7237, 7215, 7214, 7147, 6656, 33208, 2759, 1],
    3702 => [3702, 3701, 3700, 3398, 58024, 3193, 35493, 33090, 2759, 1],
    10090 => [10090, 10088, 39107, 40674, 7742, 33208, 2759, 1],
    6279 => [6279, 6278, 6296, 6295, 6274, 6236, 6231, 33208, 2759, 1], # Brugia malayi (Nematoda)
    6183 => [6183, 6181, 31245, 6179, 6178, 6157, 33208, 2759, 1], # Schistosoma mansoni (Platyhelminthes)
    8355 => [8355, 8353, 8352, 8342, 7742, 33208, 2759, 1] # Xenopus laevis
  }.freeze
  DEV_PREFIXES = %w[UBERON HsapDv MmusDv FBdv DpseDv PO WBls].freeze

  def restrict(prefixes, tax_id)
    NcbiTaxonomyLineageResolver.stub(:shared, LineageStub.new(LINEAGES)) do
      ComplianceController.new.send(:restrict_development_stage_prefixes, prefixes, tax_id)
    end
  end

  test 'mouse gets MmusDv and UBERON' do
    assert_equal %w[MmusDv UBERON], restrict(DEV_PREFIXES, '10090')
  end

  test 'a species with its own stage ontology inside a mapped clade gets every applying prefix' do
    assert_equal %w[DpseDv FBdv UBERON], restrict(DEV_PREFIXES, '7237')
  end

  test 'nematodes and flatworms get WBls and UBERON' do
    assert_equal %w[WBls UBERON], restrict(DEV_PREFIXES, '6279')
    assert_equal %w[WBls UBERON], restrict(DEV_PREFIXES, '6183')
  end

  test 'Viridiplantae use PO only' do
    assert_equal %w[PO], restrict(DEV_PREFIXES, '3702')
  end

  test 'other fields and unmapped organisms are not restricted' do
    assert_nil restrict(%w[CL FBbt], '10090')
    assert_nil restrict(DEV_PREFIXES, '4932')
  end
end
