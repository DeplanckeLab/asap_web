# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'

# Clade semantics of CellOntology#tax_ids, Basic taxonomy priority, and rules.yaml organism maps
# (cross_field.organism_taxon_match: self_or_descendant). Lineages are stubbed (no DB taxonomy needed).
class TaxonCladeApplicabilityTest < TestBaseWithoutFixtures
  # Real NCBI ids: Diptera > Culicidae ... > Aedes aegypti; Diptera > ... > Drosophila melanogaster.
  LINEAGES = {
    7159 => [7159, 7158, 7157, 7148, 7147, 50557, 33208, 1],     # Aedes aegypti
    7227 => [7227, 32351, 7215, 7214, 43746, 7147, 50557, 33208, 1], # Drosophila melanogaster
    7240 => [7240, 32351, 7215, 7214, 43746, 7147, 50557, 33208, 1], # Drosophila simulans
    7237 => [7237, 32351, 7215, 7214, 43746, 7147, 50557, 33208, 1], # Drosophila pseudoobscura
    10116 => [10116, 10114, 9989, 40674, 7742, 33208, 1],         # Rattus norvegicus
    6645 => [6645, 6643, 6605, 6447, 33208, 1],                   # Octopus vulgaris (Cephalopoda)
    7460 => [7460, 7459, 7458, 7434, 7399, 50557, 33208, 1],     # Apis mellifera (Hymenoptera)
    8355 => [8355, 8353, 8352, 8342, 7742, 33208, 1],            # Xenopus laevis
    3702 => [3702, 3701, 3700, 3398, 58024, 3193, 35493, 33090, 2759, 1], # Arabidopsis thaliana
    6238 => [6238, 6237, 55885, 6236, 6231, 33208, 1],         # Caenorhabditis briggsae
    6279 => [6279, 6278, 6296, 6295, 6274, 6236, 6231, 33208, 1], # Brugia malayi (Nematoda)
    6183 => [6183, 6181, 31245, 6179, 6178, 6157, 33208, 1],      # Schistosoma mansoni (Platyhelminthes)
    9606 => [9606, 9605, 207598, 9443, 40674, 7742, 33208, 1],   # Homo sapiens
    10090 => [10090, 10088, 10066, 9989, 40674, 7742, 33208, 1]  # Mus musculus
  }.freeze

  class LineageStub
    def initialize(lineages)
      @lineages = lineages
    end

    def self_and_ancestors(tax_id)
      tax_id = tax_id.to_i
      return [] unless tax_id.positive?

      @lineages.fetch(tax_id, [tax_id])
    end

    def distance_to_nearest(tax_id, candidates)
      ids = candidates.map(&:to_i)
      self_and_ancestors(tax_id).index { |id| ids.include?(id) }
    end
  end

  Term = Struct.new(:id, :original, :cell_ontology, keyword_init: true)

  def lineage
    @lineage ||= LineageStub.new(LINEAGES)
  end

  def with_shared_lineage(&block)
    NcbiTaxonomyLineageResolver.stub(:shared, lineage, &block)
  end

  test 'CellOntology tax_ids apply to the listed clade and its descendants only' do
    fbdv = CellOntology.new(tag: 'FBdv', tax_ids: '7147')
    fbbt = CellOntology.new(tag: 'FBbt', tax_ids: '7147')
    cl = CellOntology.new(tag: 'CL', tax_ids: '')

    assert fbdv.applies_to_tax_id?(7159, lineage: lineage)
    assert fbdv.applies_to_tax_id?('7227', lineage: lineage)
    refute fbdv.applies_to_tax_id?(9606, lineage: lineage)
    assert fbbt.applies_to_tax_id?(7227, lineage: lineage)
    assert fbbt.applies_to_tax_id?(7159, lineage: lineage)
    refute fbbt.applies_to_tax_id?(9606, lineage: lineage)
    assert cl.applies_to_tax_id?(9606, lineage: lineage)
    assert cl.applies_to_tax_id?(nil, lineage: lineage)
    refute fbdv.applies_to_tax_id?(nil, lineage: lineage)

    assert_equal 5, fbbt.taxon_distance(7227, lineage: lineage)
    assert_equal 4, fbdv.taxon_distance(7159, lineage: lineage)
    assert_equal Float::INFINITY, cl.taxon_distance(7159, lineage: lineage)
  end

  test 'Basic prefers the most specific applicable ontology' do
    species = Term.new(id: 3, original: true, cell_ontology: CellOntology.new(tax_ids: '7227'))
    clade = Term.new(id: 2, original: true, cell_ontology: CellOntology.new(tax_ids: '7147'))
    neutral = Term.new(id: 1, original: true, cell_ontology: CellOntology.new(tax_ids: ''))
    other = Term.new(id: 4, original: true, cell_ontology: CellOntology.new(tax_ids: '9606'))
    terms = [neutral, clade, species, other]

    assert_equal [species], Basic.pick_terms_by_taxonomy_priority(terms, 7227, lineage: lineage)
    assert_equal [clade], Basic.pick_terms_by_taxonomy_priority(terms, 7159, lineage: lineage)
    assert_equal [neutral], Basic.pick_terms_by_taxonomy_priority(terms, 10090, lineage: lineage)

    assert_equal :exact, Basic.cell_ontology_match_tier(species, 7227, lineage: lineage)
    assert_equal :clade, Basic.cell_ontology_match_tier(clade, 7159, lineage: lineage)
    assert_equal :universal, Basic.cell_ontology_match_tier(neutral, 7159, lineage: lineage)
    assert_nil Basic.cell_ontology_match_tier(other, 7159, lineage: lineage)
    refute Basic.cell_ontology_term_applicable_to_tax_id?(other, 7159, lineage: lineage)
  end

  test 'rules.yaml uses clade matching for organism maps' do
    assert_equal 'self_or_descendant', Scfair::Rules.organism_taxon_match

    with_shared_lineage do
      assert_equal 'FBdv', Scfair::Rules.organism_dev_stage_prefix_for('NCBITaxon:7159')
      assert_equal 'FBdv', Scfair::Rules.organism_dev_stage_prefix_for('NCBITaxon:7227')
      assert_equal 'HsapDv', Scfair::Rules.organism_dev_stage_prefix_for('NCBITaxon:9606')
      # WBls covers Nematoda (6231) and Platyhelminthes (6157), not only C. elegans.
      assert_equal 'WBls', Scfair::Rules.organism_dev_stage_prefix_for('NCBITaxon:6238')
      assert_equal 'WBls', Scfair::Rules.organism_dev_stage_prefix_for('NCBITaxon:6279')
      assert_equal 'WBls', Scfair::Rules.organism_dev_stage_prefix_for('NCBITaxon:6183')
      assert_nil Scfair::Rules.organism_dev_stage_prefix_for('')
      # UBERON for any metazoan; the clade stage prefix only within its clade.
      assert_equal %w[UBERON FBdv], Scfair::Rules.organism_dev_stage_prefixes_for('NCBITaxon:7159')
      assert_equal %w[UBERON HsapDv], Scfair::Rules.organism_dev_stage_prefixes_for('NCBITaxon:9606')
      assert_equal %w[UBERON WBls], Scfair::Rules.organism_dev_stage_prefixes_for('NCBITaxon:6238')
      assert_equal %w[UBERON], Scfair::Rules.organism_dev_stage_prefixes_for('NCBITaxon:7460')
      # WBbt (cell type, tissue) stays C. elegans only.
      refute_includes Scfair::Rules.organism_cell_type_prefixes_for('NCBITaxon:6238'), 'WBbt'
      refute_includes Scfair::Rules.organism_tissue_prefixes_for('NCBITaxon:6279'), 'WBbt'

      # FBbt, like FBdv, covers Diptera (scFAIR Appendix B).
      assert_includes Scfair::Rules.organism_cell_type_prefixes_for('NCBITaxon:7227'), 'FBbt'
      assert_includes Scfair::Rules.organism_cell_type_prefixes_for('NCBITaxon:7159'), 'FBbt'
      assert Scfair::Rules.organism_tissue_mapped?('NCBITaxon:7240')
      refute_includes Scfair::Rules.organism_cell_type_prefixes_for('NCBITaxon:9606'), 'FBbt'

      # New clade-specific ontologies.
      assert_equal 'XAO', Scfair::Rules.organism_dev_stage_prefix_for('NCBITaxon:8355')
      assert_equal %w[CL XAO], Scfair::Rules.organism_cell_type_prefixes_for('NCBITaxon:8355')
      assert_equal %w[UBERON HAO], Scfair::Rules.organism_tissue_prefixes_for('NCBITaxon:7460')
      assert_equal %w[CL], Scfair::Rules.organism_cell_type_prefixes_for('NCBITaxon:7460')
      assert_nil Scfair::Rules.organism_dev_stage_prefix_for('NCBITaxon:7460')

      # Viridiplantae: PO replaces UBERON and CL.
      assert_equal 'PO', Scfair::Rules.organism_dev_stage_prefix_for('NCBITaxon:3702')
      assert_equal %w[PO], Scfair::Rules.organism_dev_stage_prefixes_for('NCBITaxon:3702')
      assert_equal %w[PO], Scfair::Rules.organism_cell_type_prefixes_for('NCBITaxon:3702')
      assert_equal %w[PO], Scfair::Rules.organism_tissue_prefixes_for('NCBITaxon:3702')
      assert Scfair::Rules.plant_organism?('NCBITaxon:3702')
      refute Scfair::Rules.plant_organism?('NCBITaxon:9606')
    end
  end

  test 'semantic rules apply the most specific organism override' do
    with_shared_lineage do
      default = Scfair::Rules.semantic_rules_for('tissue_ontology_term_id')
      assert_equal %w[UBERON:0001062], default[:any_roots]
      refute default.key?(:organism_overrides)

      human = Scfair::Rules.semantic_rules_for('tissue_ontology_term_id', organism: 'NCBITaxon:9606')
      assert_equal default, human

      bee = Scfair::Rules.semantic_rules_for('tissue_ontology_term_id', organism: 'NCBITaxon:7460')
      assert_equal %w[UBERON:0001062 HAO:0000000], bee[:any_roots]

      plant_tissue = Scfair::Rules.semantic_rules_for('tissue_ontology_term_id', organism: 'NCBITaxon:3702')
      assert_equal %w[PO:0025131], plant_tissue[:any_roots]
      assert_equal %w[PO:0009002], plant_tissue[:forbidden_branches]

      plant_cell = Scfair::Rules.semantic_rules_for('cell_type_ontology_term_id', organism: 'NCBITaxon:3702')
      assert_equal %w[PO:0009002], plant_cell[:any_roots]
      assert_empty Array(plant_cell[:forbidden_branches])
      assert_includes plant_cell[:forbidden_exact], 'CL:0000255'
      assert_equal %w[na unknown], plant_cell[:allowed_special_values]

      plant_stage = Scfair::Rules.semantic_rules_for('development_stage_ontology_term_id', organism: 'NCBITaxon:3702')
      assert_equal %w[PO:0009012], plant_stage[:any_roots]

      plant_disease = Scfair::Rules.semantic_rules_for('disease_ontology_term_id', organism: 'NCBITaxon:3702')
      assert_equal %w[PSO:0000001], plant_disease[:any_roots]
      assert_equal %w[PATO:0000461], plant_disease[:allowed_exact]
    end
  end

  test 'development stage prefixes combine every applying species and clade ontology' do
    with_shared_lineage do
      # Uberon species life-stage ontologies (Appendix B.1), each for its own species.
      assert_equal %w[UBERON DpseDv FBdv], Scfair::Rules.organism_dev_stage_prefixes_for('NCBITaxon:7237')
      assert_equal %w[UBERON DsimDv FBdv], Scfair::Rules.organism_dev_stage_prefixes_for('NCBITaxon:7240')
      assert_equal %w[UBERON RnorDv], Scfair::Rules.organism_dev_stage_prefixes_for('NCBITaxon:10116')
      assert_equal %w[UBERON FBdv], Scfair::Rules.organism_dev_stage_prefixes_for('NCBITaxon:7227')
      # Cephalopoda and Porifera carry their own stage terms.
      assert_equal %w[UBERON CEPH], Scfair::Rules.organism_dev_stage_prefixes_for('NCBITaxon:6645')
      assert_equal %w[UBERON PORO], Scfair::Rules.organism_dev_stage_prefixes_for('NCBITaxon:6040')
      # The most specific key still names the single mapped prefix.
      assert_equal 'DpseDv', Scfair::Rules.organism_dev_stage_prefix_for('NCBITaxon:7237')
      %w[CEPH PORO RnorDv DpseDv SsalDv].each do |prefix|
        assert_includes Scfair::Rules.ontology_prefixes('development_stage_ontology_term_id'), prefix
      end
    end
  end

  test 'development stage semantic rules add the taxon-specific roots to UBERON:0000105' do
    with_shared_lineage do
      default = Scfair::Rules.semantic_rules_for('development_stage_ontology_term_id')
      assert_equal %w[UBERON:0000105], default[:any_roots]
      assert_equal %w[UBERON:0000071], default[:forbidden_branches]
      # ZFS:0000000 and the 26 root equivalents of UBERON:0000105 (genus + in_taxon).
      assert_equal 27, default[:forbidden_exact].size
      %w[ZFS:0000000 HsapDv:0000000 MmusDv:0000000 RnorDv:0000000 FBdv:00007012 WBls:0000002 XAO:1000000].each do |term|
        assert_includes default[:forbidden_exact], term
      end

      human = Scfair::Rules.semantic_rules_for('development_stage_ontology_term_id', organism: 'NCBITaxon:9606')
      assert_equal %w[UBERON:0000105 HsapDv:0000000], human[:any_roots]
      mouse = Scfair::Rules.semantic_rules_for('development_stage_ontology_term_id', organism: 'NCBITaxon:10090')
      assert_equal %w[UBERON:0000105 MmusDv:0000000], mouse[:any_roots]

      fly = Scfair::Rules.semantic_rules_for('development_stage_ontology_term_id', organism: 'NCBITaxon:7237')
      assert_equal %w[UBERON:0000105 FBdv:00007014 FBdv:00005259 FBdv:00007011 FBdv:00007022 FBdv:00007023], fly[:any_roots]
      # No override sets its own forbidden_exact: the default list (with FBdv:00007012) applies.
      assert_equal default[:forbidden_exact], fly[:forbidden_exact]
      assert_equal %w[UBERON:0000071], fly[:forbidden_branches]

      %w[NCBITaxon:6238 NCBITaxon:6279 NCBITaxon:6183].each do |worm_taxon|
        worm = Scfair::Rules.semantic_rules_for('development_stage_ontology_term_id', organism: worm_taxon)
        assert_equal %w[UBERON:0000105 WBls:0000075], worm[:any_roots], worm_taxon
        assert_nil worm[:allowed_exact], worm_taxon
      end
      assert_equal default[:any_roots], Scfair::Rules.semantic_rules_for('development_stage_ontology_term_id', organism: 'NCBITaxon:7460')[:any_roots]
    end
  end

  test 'organism-specific evaluator accepts FBdv for a non-melanogaster dipteran' do
    result = with_shared_lineage do
      Scfair::OrganismSpecificConstraintEvaluator.new(
        field_values: {
          'uns/organism_ontology_term_id' => ['NCBITaxon:7159'],
          'obs/development_stage_ontology_term_id' => ['FBdv:00005369']
        },
        format: 'h5ad'
      ).call
    end

    dev = result[:valid_checks].find { |check| check[:field] == 'ontology.organism_specific.development_stage' }
    assert_equal 'passed', dev[:status]
  end

  test 'organism-specific evaluator rejects FBdv for a non-dipteran' do
    result = with_shared_lineage do
      Scfair::OrganismSpecificConstraintEvaluator.new(
        field_values: {
          'uns/organism_ontology_term_id' => ['NCBITaxon:10090'],
          'obs/development_stage_ontology_term_id' => ['FBdv:00005369']
        },
        format: 'h5ad'
      ).call
    end

    assert result[:errors].any? { |entry| entry[:field] == 'ontology.organism_specific.development_stage' }
  end
end
