# frozen_string_literal: true

require 'minitest/mock'
require_relative 'test_base_without_fixtures'

class ScfairOntologyLineageResolverTest < TestBaseWithoutFixtures
  test 'exists? is false for obsolete term excluded from active lookup' do
    obsolete_term = CellOntologyTerm.find_by(identifier: 'EFO:0009310', original: true)
    skip 'EFO:0009310 obsolete term not loaded; run load_ontologies' unless obsolete_term&.obsolete?

    refute Scfair::OntologyLineageResolver.new.exists?('EFO:0009310')
  end

  test 'exists? is true for active replacement term' do
    skip 'EFO:0009899 not loaded; run load_ontologies' unless CellOntologyTerm.active_original_by_identifier('EFO:0009899')

    assert Scfair::OntologyLineageResolver.new.exists?('EFO:0009899')
  end

  # A small database: a merged product ("collected-metazoan", tag M), the own ontology of a merged prefix
  # (C, like CL), a species stage prefix loaded only inside M (S, like RnorDv), and two standalone
  # ontologies (E, like EFO; H holding copies of A terms, like HANCESTRO importing AfPO).
  setup do
    @s = SecureRandom.hex(3).upcase
    @m_tag = "TM#{@s}"
    @c_tag = "TC#{@s}"
    @sp_tag = "TS#{@s}"
    @e_tag = "TE#{@s}"
    @h_tag = "TH#{@s}"
    @a_tag = "TA#{@s}"
    version = AsapData::OntologyIsaLineage::FORMAT_VERSION
    @m = ontology(@m_tag, version)
    @c = ontology(@c_tag, version)
    @e = ontology(@e_tag, version)
    @h = ontology(@h_tag, version)

    # Merged product: life cycle stage root, a species root defined by genus, a part_of-only child.
    @m_root = term(@m, "#{@m_tag}:0105", original: true, isa: [])
    @m_species_root = term(@m, "#{@sp_tag}:0000", isa: [@m_root])
    @m_species_stage = term(@m, "#{@sp_tag}:0010", isa: [@m_species_root, @m_root])
    @m_cell = term(@m, "#{@c_tag}:0000", isa: [])
    @m_neuron = term(@m, "#{@c_tag}:0540", isa: [@m_cell])
    # Legacy lineage (part_of) says the gonad descends from the root; the is_a lineage does not.
    @m_gonad = term(@m, "#{@m_tag}:0992", original: true, isa: [], legacy: [@m_root])
    # Own ontology of C: the canonical terms, plus a term absent from the merged product.
    @c_cell = term(@c, "#{@c_tag}:0000", original: true, isa: [])
    @c_neuron = term(@c, "#{@c_tag}:0540", original: true, isa: [@c_cell])
    @c_new = term(@c, "#{@c_tag}:9999", original: true, isa: [@c_cell])
    # Standalone: E terms; H imports A terms below its root.
    @e_root = term(@e, "#{@e_tag}:2772", original: true, isa: [])
    @e_assay = term(@e, "#{@e_tag}:9922", original: true, isa: [@e_root])
    @h_root = term(@h, "#{@h_tag}:0601", original: true, isa: [])
    @h_copy = term(@h, "#{@a_tag}:0056", isa: [@h_root])
  end

  def ontology(tag, version)
    register_for_test_cleanup(
      CellOntology.create!(name: "Test #{tag}", tag: tag, obsolete: false, isa_lineage_version: version,
                           obo_format_version: AsapData::OntologyOboParsing::FORMAT_VERSION)
    )
  end

  def term(ontology, identifier, isa:, original: false, legacy: nil)
    register_for_test_cleanup(
      CellOntologyTerm.create!(cell_ontology_id: ontology.id, identifier: identifier, name: identifier, original: original,
                               obsolete: false, isa_lineage: isa.map(&:id).join(','),
                               lineage: (legacy || isa).map(&:id).join(','))
    )
  end

  def with_merged_config(&block)
    Scfair::Rules.stub(:ontology_lineage_merged_product_tag, @m_tag) do
      Scfair::Rules.stub(:ontology_lineage_merged_prefixes, [@m_tag, @c_tag, @sp_tag]) do
        block.call(Scfair::OntologyLineageResolver.new)
      end
    end
  end

  test 'a root is not its own descendant unless include_self' do
    with_merged_config do |resolver|
      assert_equal :no, resolver.descent("#{@c_tag}:0000", "#{@c_tag}:0000")
      assert_equal :yes, resolver.descent("#{@c_tag}:0000", "#{@c_tag}:0000", include_self: true)
      refute resolver.descendant_of?("#{@e_tag}:2772", "#{@e_tag}:2772")
      assert resolver.descendant_of?("#{@e_tag}:2772", "#{@e_tag}:2772", include_self: true)
    end
  end

  test 'merged prefixes are checked in the merged product, through the intersection_of genus' do
    with_merged_config do |resolver|
      assert_equal :yes, resolver.descent("#{@c_tag}:0540", "#{@c_tag}:0000")
      # The species root is a descendant of the life cycle stage root (genus), as HsapDv:0000000.
      assert_equal :yes, resolver.descent("#{@sp_tag}:0000", "#{@m_tag}:0105")
      assert_equal :yes, resolver.descent("#{@sp_tag}:0010", "#{@sp_tag}:0000")
    end
  end

  test 'part_of links of the older lineage are not followed' do
    with_merged_config do |resolver|
      assert_equal :no, resolver.descent("#{@m_tag}:0992", "#{@m_tag}:0105")
      refute resolver.descendant_of?("#{@m_tag}:0992", "#{@m_tag}:0105")
    end
  end

  test 'a term missing from the merged product is checked in its own ontology' do
    with_merged_config do |resolver|
      assert_equal :yes, resolver.descent("#{@c_tag}:9999", "#{@c_tag}:0000")
      assert_equal :no, resolver.descent("#{@c_tag}:9999", "#{@m_tag}:0105")
    end
  end

  test 'standalone roots are checked in their own ontology, including the copies it imports' do
    with_merged_config do |resolver|
      assert_equal :yes, resolver.descent("#{@e_tag}:9922", "#{@e_tag}:2772")
      assert_equal :yes, resolver.descent("#{@a_tag}:0056", "#{@h_tag}:0601")
      assert_equal :no, resolver.descent("#{@c_tag}:0540", "#{@e_tag}:2772")
    end
  end

  test 'unknown when the root ontology is not loaded or its is_a lineage is not computed' do
    with_merged_config do |resolver|
      missing = resolver.check("#{@e_tag}:9922", "ZZ#{@s}:0001")
      assert_equal :unknown, missing.status
      assert_includes missing.reason, 'not loaded in ASAP'
    end

    @m.update_columns(isa_lineage_version: nil)
    with_merged_config do |resolver|
      stale = resolver.check("#{@m_tag}:0992", "#{@m_tag}:0105")
      assert_equal :unknown, stale.status
      assert_includes stale.reason, 'not computed'
      # descendant_of? falls back to the older lineage (here through part_of), as before the reload.
      assert resolver.descendant_of?("#{@m_tag}:0992", "#{@m_tag}:0105")
    end
  end

  test 'a term without a computed is_a lineage is unknown' do
    @m_species_stage.update_columns(isa_lineage: nil)
    @m_neuron.update_columns(isa_lineage: nil)
    with_merged_config do |resolver|
      unknown = resolver.check("#{@sp_tag}:0010", "#{@sp_tag}:0000")
      assert_equal :unknown, unknown.status
      assert_includes unknown.reason, 'not computed'
      # The own ontology of C still holds the lineage of the neuron.
      assert_equal :yes, resolver.descent("#{@c_tag}:0540", "#{@c_tag}:0000")
    end
  end

  test 'exists? accepts a merged-product copy of a prefix that has no ontology of its own' do
    with_merged_config do |resolver|
      assert resolver.exists?("#{@sp_tag}:0010")
      assert resolver.ontology_loaded_for?("#{@sp_tag}:0010")
      refute resolver.exists?("#{@sp_tag}:0099")
      # Not a merged prefix: the copy inside H does not make the A term exist.
      refute resolver.exists?("#{@a_tag}:0056")
      refute resolver.ontology_loaded_for?("#{@a_tag}:0056")
    end
  end
end
