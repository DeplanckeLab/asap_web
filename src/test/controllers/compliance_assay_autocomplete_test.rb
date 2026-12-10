# frozen_string_literal: true

require_relative '../services/test_base_without_fixtures'
require 'minitest/mock'

# The fix form offers, for assay, only the terms validation accepts (semantic_rules
# assay_ontology_term_id): strict descendants of the roots on the is_a lineage, without the forbidden
# exact terms and branches. A small standalone ontology stands for EFO.
class ComplianceAssayAutocompleteTest < TestBaseWithoutFixtures
  setup do
    @tag = "TE#{SecureRandom.hex(3).upcase}"
    @ontology = register_for_test_cleanup(
      CellOntology.create!(name: "Test #{@tag}", tag: @tag, obsolete: false,
                           isa_lineage_version: AsapData::OntologyIsaLineage::FORMAT_VERSION,
                           obo_format_version: AsapData::OntologyOboParsing::FORMAT_VERSION)
    )
    @root = term('2772', isa: [])
    @assay = term('9922', isa: [@root])
    @visium = term('0961', isa: [@root])
    @visium_slide = term('2857', isa: [@visium, @root])
    @geomx = term('0109', isa: [@root])
    @geomx_child = term('0110', isa: [@geomx, @root])
    @instrument = term('5555', isa: [])
    # part_of only: the older lineage reaches the root, the is_a lineage does not.
    @part = term('7777', isa: [], legacy: [@root])
    @rules = {
      any_roots: [id('2772')], include_roots: false,
      forbidden_exact: [id('0961')], forbidden_branches: [id('0109')]
    }
  end

  def id(suffix) = "#{@tag}:#{suffix}"

  def term(suffix, isa:, legacy: nil)
    register_for_test_cleanup(
      CellOntologyTerm.create!(cell_ontology_id: @ontology.id, identifier: id(suffix), name: "term #{suffix}",
                               original: true, obsolete: false, isa_lineage: isa.map(&:id).join(','),
                               lineage: (legacy || isa).map(&:id).join(','))
    )
  end

  def with_rules(&block)
    rules_for = ->(field, organism: nil) { field.to_s == 'assay_ontology_term_id' ? @rules : Scfair::Rules.semantic_rules_for(field, organism: organism) }
    Scfair::OntologySemanticRules.stub(:rules_for, rules_for, &block)
  end

  test 'assay autocomplete keeps only the terms validation accepts' do
    controller = ComplianceController.new
    rows = CellOntologyTerm.where(cell_ontology_id: @ontology.id).order(:id).pluck(*controller.send(:assay_autocomplete_columns))

    kept = with_rules { controller.send(:filter_assay_autocomplete_rows, rows) }.map { |row| row[1] }

    assert_equal [id('9922'), id('2857')], kept
  end

  test 'resolving an assay name or id applies the same rules' do
    controller = ComplianceController.new
    assay_prefixes = Scfair::Rules.ontology_prefixes('assay_ontology_term_id')

    with_rules do
      assert controller.send(:ontology_term_allowed_for_prefixes?, id('9922'), assay_prefixes)
      refute controller.send(:ontology_term_allowed_for_prefixes?, id('2772'), assay_prefixes)
      refute controller.send(:ontology_term_allowed_for_prefixes?, id('0961'), assay_prefixes)
      refute controller.send(:ontology_term_allowed_for_prefixes?, id('0110'), assay_prefixes)
      refute controller.send(:ontology_term_allowed_for_prefixes?, id('7777'), assay_prefixes)
      # Another field's prefixes are not filtered here.
      assert controller.send(:ontology_term_allowed_for_prefixes?, id('2772'), %w[CL])
    end
  end
end
