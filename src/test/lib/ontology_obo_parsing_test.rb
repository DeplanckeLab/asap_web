# frozen_string_literal: true

require_relative '../services/test_base_without_fixtures'

class OntologyOboParsingTest < TestBaseWithoutFixtures
  test 'xref with sssom annotation is stripped' do
    assert_equal 'ZFS:0100000', AsapData::OntologyOboParsing.normalize_multi_value('xref', 'ZFS:0100000')

    annotated = 'HsapDv:0000000 {sssom:mapping_justification="https://w3id.org/semapv/vocab/UnspecifiedMatching"}'
    assert_equal 'HsapDv:0000000', AsapData::OntologyOboParsing.normalize_multi_value('xref', annotated)
  end

  test 'is_a with inferred qualifier is stripped' do
    raw = 'CL:0002306 {is_inferred="true"}'
    assert_equal 'CL:0002306', AsapData::OntologyOboParsing.normalize_multi_value('is_a', raw)
  end

  test 'intersection_of lines keep the genus and the differentiae without labels or qualifiers' do
    parse = ->(line) { AsapData::OntologyOboParsing.intersection_of_entry(line) }

    assert_equal 'UBERON:0000105', parse.call('intersection_of: UBERON:0000105 ! life cycle stage')
    assert_equal 'in_taxon NCBITaxon:9606', parse.call('intersection_of: in_taxon NCBITaxon:9606 ! Homo sapiens')
    assert_equal 'CL:0000000', parse.call('intersection_of: CL:0000000 {source="FBbt"} ! cell')
    assert_equal 'RO:0002162 NCBITaxon:7227', parse.call('intersection_of: RO:0002162 NCBITaxon:7227')
    assert_nil parse.call('is_a: UBERON:0000105 ! life cycle stage')
    assert_equal 1, AsapData::OntologyOboParsing::FORMAT_VERSION
  end

  test 'synonym qualifiers are preserved' do
    raw = '"developmental stage" EXACT []'
    assert_equal '"developmental stage" EXACT []', AsapData::OntologyOboParsing.normalize_multi_value('synonyms', raw)
  end
end
