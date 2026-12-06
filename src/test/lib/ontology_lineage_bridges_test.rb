# frozen_string_literal: true

require_relative '../services/test_base_without_fixtures'

# Lineage linking rules used by rake extract_ids_from_ontologies.
class OntologyLineageBridgesTest < TestBaseWithoutFixtures
  Bridges = AsapData::OntologyLineageBridges

  test 'plant ontologies are linked only among themselves' do
    assert Bridges.lineage_link_allowed?('PO:0000282', 'PO:0009011')
    assert Bridges.lineage_link_allowed?('PSO:0000001', 'PO:0009011')
    assert Bridges.lineage_link_allowed?('PECO:0007359', 'PO:0000003')

    refute Bridges.lineage_link_allowed?('PO:0025131', 'EFO:0000786')
    refute Bridges.lineage_link_allowed?('PO:0000282', 'UBERON:0001062')
    refute Bridges.lineage_link_allowed?('CL:0000282', 'PO:0000282')
  end

  test 'non-plant ontologies keep cross-ontology links' do
    assert Bridges.lineage_link_allowed?('FBbt:00007002', 'CL:0000000')
    assert Bridges.lineage_link_allowed?('XAO:0003012', 'CL:0000000')
    assert Bridges.lineage_link_allowed?('HAO:0000000', 'UBERON:0001062')
    assert Bridges.lineage_link_allowed?('CTENO:0000024', 'UBERON:0000069')
  end

  test 'only Uberon merged products contribute links of term copies' do
    assert Bridges.merged_product_tag?('UBERON')
    refute Bridges.merged_product_tag?('EFO')
    refute Bridges.merged_product_tag?('CL')
  end
end
