# frozen_string_literal: true

require_relative '../services/test_base_without_fixtures'

# The is_a lineage of the scFAIR validator (schema.md "Descendants and cross-referenced terms"):
# is_a plus intersection_of genus, within one ontology file, without part_of or bridges.
class OntologyIsaLineageTest < TestBaseWithoutFixtures
  Lineage = AsapData::OntologyIsaLineage

  # A slice of collected-metazoan as stored in content_json (OBO stanzas of the release of 2026-11).
  COLLECTED = {
    'UBERON:0000105' => { 'is_a' => ['BFO:0000015'] },
    'UBERON:0000071' => { 'is_a' => ['UBERON:0000105'] },
    'HsapDv:0000000' => { 'xref' => ['UBERON:0000105'],
                          'intersection_of' => ['UBERON:0000105', 'in_taxon NCBITaxon:9606'],
                          'relationship' => { 'BFO:0000066' => ['NCBITaxon:9606'] } },
    'HsapDv:0000001' => { 'is_a' => ['HsapDv:0000000'], 'intersection_of' => ['UBERON:0000104', 'in_taxon NCBITaxon:9606'] },
    'UBERON:0001062' => { 'is_a' => ['BFO:0000004'] },
    'UBERON:0000468' => { 'is_a' => ['UBERON:0001062'] },
    'UBERON:0003100' => { 'is_a' => ['UBERON:0000468'] },
    'UBERON:0000992' => { 'is_a' => ['UBERON:0001062'], 'relationship' => { 'part_of' => ['UBERON:0003100'] } },
    'FBbt:00007011' => { 'is_a' => ['FBbt:00000001'], 'intersection_of' => ['UBERON:0003100', 'in_taxon NCBITaxon:7227'] },
    'FBbt:00000001' => { 'is_a' => ['FBbt:10000000'], 'intersection_of' => ['UBERON:0000468', 'in_taxon NCBITaxon:7227'] },
    'FBbt:10000000' => { 'is_a' => ['CARO:0000000'], 'intersection_of' => %w[CARO:0000000 UBERON:0001062] },
    'ZFS:0100000' => { 'xref' => ['UBERON:0000105'] }
  }.freeze

  test 'parents are the is_a targets and the intersection_of genus only' do
    assert_equal %w[UBERON:0000105], Lineage.parent_identifiers(COLLECTED['HsapDv:0000000'])
    assert_equal %w[FBbt:00000001 UBERON:0003100], Lineage.parent_identifiers(COLLECTED['FBbt:00007011'])
    assert_equal %w[UBERON:0001062], Lineage.parent_identifiers(COLLECTED['UBERON:0000992'])
    assert_empty Lineage.parent_identifiers(COLLECTED['ZFS:0100000'])
    assert_equal %w[EFO:0010891], Lineage.parent_identifiers({ 'is_a' => ['efo:EFO_0010891 {is_inferred="true"}'] })
    assert_empty Lineage.parent_identifiers(nil)
  end

  test 'closure follows is_a and genus inside the file, not part_of nor xref' do
    ancestors = Lineage.ancestors_by_identifier(COLLECTED.transform_values { |h_cot| Lineage.parent_identifiers(h_cot) })

    # Genus: HsapDv:0000000 is UBERON:0000105 in Homo sapiens, so its descendants reach UBERON:0000105.
    assert_equal %w[UBERON:0000105], ancestors['HsapDv:0000000']
    assert_equal %w[HsapDv:0000000 UBERON:0000105], ancestors['HsapDv:0000001'].sort
    # Sexed organisms descend from UBERON:0003100; ovary is only part_of it.
    assert_includes ancestors['FBbt:00007011'], 'UBERON:0003100'
    assert_includes ancestors['FBbt:00007011'], 'UBERON:0001062'
    refute_includes ancestors['UBERON:0000992'], 'UBERON:0003100'
    # An xref is not a parent (ZFS is standalone); identifiers outside the file (BFO, CARO) are dropped.
    assert_empty ancestors['ZFS:0100000']
    assert_equal [], ancestors['UBERON:0000105']
  end

  test 'cycles terminate and a term is never its own ancestor' do
    ancestors = Lineage.ancestors_by_identifier('A:1' => ['A:2'], 'A:2' => ['A:3'], 'A:3' => ['A:1'], 'A:4' => ['A:1'])

    assert_equal %w[A:2 A:3], ancestors['A:1'].sort
    assert_equal %w[A:1 A:2 A:3], ancestors['A:4'].sort
  end

  test 'row lineages map ancestor identifiers to row ids of the same file' do
    rows = [[10, 'UBERON:0000105', { 'is_a' => ['BFO:0000015'] }.to_json],
            [11, 'HsapDv:0000000', { 'intersection_of' => ['UBERON:0000105', 'in_taxon NCBITaxon:9606'] }.to_json],
            [12, 'HsapDv:0000095', { 'is_a' => ['HsapDv:0000000'], 'part_of' => ['HsapDv:0000001'] }.to_json],
            [13, 'HsapDv:0000001', { 'is_a' => ['HsapDv:0000000'] }.to_json]]

    lineages = Lineage.lineage_ids_by_row(rows)

    assert_equal [], lineages[10]
    assert_equal [10], lineages[11]
    assert_equal [10, 11], lineages[12]
  end

  test 'compute_for_ontology! needs content parsed with intersection_of, then marks the ontology' do
    suffix = SecureRandom.hex(4)
    co = register_for_test_cleanup(CellOntology.create!(name: "Test merged #{suffix}", tag: "TMG#{suffix}", obsolete: false))
    root = CellOntologyTerm.create!(cell_ontology_id: co.id, identifier: "TMG#{suffix}:0105", original: true,
                                    content_json: {}.to_json)
    stage = CellOntologyTerm.create!(cell_ontology_id: co.id, identifier: "TDV#{suffix}:0000", original: false,
                                     content_json: { 'intersection_of' => ["TMG#{suffix}:0105", 'in_taxon NCBITaxon:9606'] }.to_json)
    register_for_test_cleanup(stage, root)

    message = Lineage.compute_for_ontology!(co)
    assert_includes message, 'skipped'
    assert_nil co.reload.isa_lineage_version
    assert_nil stage.reload.isa_lineage

    co.update_columns(obo_format_version: AsapData::OntologyOboParsing::FORMAT_VERSION)
    Lineage.compute_for_ontology!(co)

    assert_equal Lineage::FORMAT_VERSION, co.reload.isa_lineage_version
    assert_equal root.id.to_s, stage.reload.isa_lineage
    assert_equal '', root.reload.isa_lineage
  end
end
