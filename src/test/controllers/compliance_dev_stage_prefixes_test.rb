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

  # The cell type and tissue lists hold mapped stage prefixes (XAO) besides their own (CL, ZFA).
  test 'a cell type or tissue prefix list is not taken for the development stage set' do
    cell_type = Scfair::Rules.ontology_prefixes('cell_type_ontology_term_id')
    tissue = Scfair::Rules.ontology_prefixes('tissue_ontology_term_id')
    assert_includes cell_type, 'XAO'
    assert_nil restrict(cell_type, '8355')
    assert_nil restrict(tissue, '8355')
    assert_nil restrict(%w[CL XAO], '8355')
    assert_equal %w[XAO UBERON], restrict(Scfair::Rules.ontology_prefixes('development_stage_ontology_term_id'), '8355')
  end

  ProjectStub = Struct.new(:organism)
  OrganismStub = Struct.new(:tax_id)

  # R5: a name present in several allowed ontologies resolves to the organism's own stage ontology.
  test 'development stage names prefer the organism stage ontology, most specific first, then UBERON' do
    mouse = ProjectStub.new(OrganismStub.new(10090))
    order = Project.stub(:find_by, mouse) do
      NcbiTaxonomyLineageResolver.stub(:shared, LineageStub.new(LINEAGES)) do
        ComplianceController.new.send(:development_stage_prefix_preference, %w[MmusDv UBERON], '42')
      end
    end
    assert_equal %w[MmusDv UBERON], order

    pseudoobscura = ProjectStub.new(OrganismStub.new(7237))
    order = Project.stub(:find_by, pseudoobscura) do
      NcbiTaxonomyLineageResolver.stub(:shared, LineageStub.new(LINEAGES)) do
        ComplianceController.new.send(:development_stage_prefix_preference, DEV_PREFIXES, 'abc')
      end
    end
    assert_equal %w[DpseDv FBdv UBERON], order

    assert_nil ComplianceController.new.send(:development_stage_prefix_preference, DEV_PREFIXES, nil)
  end

  test 'a name shared by several ontologies resolves by prefix preference before the lowest id' do
    s = SecureRandom.hex(3).upcase
    generic_tag = "TU#{s}"
    species_tag = "TM#{s}"
    generic = register_for_test_cleanup(CellOntology.create!(name: "Test #{generic_tag}", tag: generic_tag, obsolete: false))
    species = register_for_test_cleanup(CellOntology.create!(name: "Test #{species_tag}", tag: species_tag, obsolete: false))
    term = lambda do |ontology, identifier, obsolete: false|
      register_for_test_cleanup(
        CellOntologyTerm.create!(cell_ontology_id: ontology.id, identifier: identifier, name: "adult #{s}",
                                 original: true, obsolete: obsolete)
      )
    end
    term.call(generic, "#{generic_tag}:0000113")
    term.call(species, "#{species_tag}:0000110")
    scope = CellOntologyTerm.where(original: true, cell_ontology_id: [generic.id, species.id])
    controller = ComplianceController.new
    name = "Adult #{s}"

    lowest = controller.send(:batch_find_ontology_terms_by_name, scope, [name])
    assert_equal "#{generic_tag}:0000113", lowest[name][:identifier]

    preferred = controller.send(:batch_find_ontology_terms_by_name, scope, [name], prefix_order: [species_tag, generic_tag])
    assert_equal "#{species_tag}:0000110", preferred[name][:identifier]
    assert_equal "adult #{s}", preferred[name][:name]

    # An active term still wins over an obsolete one of the preferred ontology.
    term.call(species, "#{species_tag}:0000001", obsolete: true)
    CellOntologyTerm.where(identifier: "#{species_tag}:0000110").update_all(obsolete: true)
    fallback = controller.send(:batch_find_ontology_terms_by_name, scope, [name], prefix_order: [species_tag, generic_tag])
    assert_equal "#{generic_tag}:0000113", fallback[name][:identifier]
  end
end
