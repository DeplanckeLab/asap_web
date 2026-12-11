# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

# Metadata categories are mapped to ontology terms by name or ID (Basic.h_cell_ontology_terms_by_cat_label: add_clas,
# rake init_annotations, rake cla_asap_verify). Terms of non-cell ontologies loaded in ASAP
# (Basic::CAT_LABEL_EXCLUDED_ONTOLOGY_TAGS, ChEBI) are never matched: a category "glucose" stays unmapped.
class BasicCatLabelOntologyTermsTest < TestBaseWithoutFixtures
  TERMS = {
    'CHEBI' => ['Chemical Entities of Biological Interest', 'CHEBI:17234', 'glucose'],
    'CL' => ['Cell Ontology', 'CL:0000540', 'neuron']
  }.freeze

  # The test database may hold CHEBI and CL rows copied from development (without terms): they are used, made
  # active for the test and restored. Only the two terms created here are deleted.
  setup do
    identifiers = TERMS.values.map { |entry| entry[1] }
    names = TERMS.values.map(&:last)
    if CellOntologyTerm.where(identifier: identifiers).or(CellOntologyTerm.where(name: names)).exists?
      skip 'glucose or neuron terms are loaded in the test database'
    end

    @created_ontologies = []
    @restored_obsolete = {}
    @terms = TERMS.to_h do |tag, (name, identifier, term_name)|
      ontology = CellOntology.where(tag: tag).order(:id).first
      if ontology
        @restored_obsolete[ontology] = ontology.obsolete
        ontology.update_columns(obsolete: false)
      else
        ontology = CellOntology.create!(tag: tag, name: name, format: 'obo', obsolete: false)
        @created_ontologies << ontology
      end
      term = CellOntologyTerm.create!(cell_ontology_id: ontology.id, identifier: identifier, name: term_name,
                                      original: true, obsolete: false)
      [tag, term]
    end
  end

  teardown do
    CellOntologyTerm.where(id: @terms.values.map(&:id)).delete_all if @terms
    (@restored_obsolete || {}).each { |ontology, obsolete| ontology.update_columns(obsolete: obsolete) }
    (@created_ontologies || []).each(&:destroy!)
  end

  test 'a category named like a ChEBI term is not mapped; a Cell Ontology name or ID still is' do
    mapped = Basic.h_cell_ontology_terms_by_cat_label(%w[glucose CHEBI:17234 neuron CL:0000540])

    assert_nil mapped['glucose'], 'ChEBI names are not cell annotations'
    assert_nil mapped['CHEBI:17234']
    assert_equal @terms['CL'].id, mapped['neuron']&.id
    assert_equal @terms['CL'].id, mapped['CL:0000540']&.id

    # rake cla_asap_verify lists the same candidates.
    assert_empty Basic.cell_ontology_terms_matching_cat_labels(%w[glucose]).to_a
    assert_equal [@terms['CL'].id], Basic.cell_ontology_terms_matching_cat_labels(%w[neuron]).map(&:id)
  end
end
