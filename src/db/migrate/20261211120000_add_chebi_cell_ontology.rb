# frozen_string_literal: true

# scFAIR schema 7.1.0, experimental_condition_ontology_term_id and Appendix B: a chemical perturbation is a
# descendant of CHEBI:24431 (chemical entity), with a list of excluded terms and branches, and its
# experimental_condition label is the ChEBI name. Registers ChEBI so that `rake load_ontologies` imports it
# (then `rake extract_ids_from_ontologies` for the is_a lineage) and the validator checks CHEBI terms offline,
# as for EFO and PECO.
#
# chebi_lite.obo holds ids, names, definitions, alt_id (secondary ids), is_a and relationships (about 220,000
# terms, 55 MB; release 258 of 2026-12-04). The purl redirects to the EBI FTP copy, replaced at each monthly
# release. tax_ids blank: ChEBI is taxon-neutral (Appendix B.1), so it applies to every organism
# (CellOntology#applies_to_all_organisms?). Linked to the experimental_condition annotation type when that
# type exists.
class AddChebiCellOntology < ActiveRecord::Migration[7.2]
  TAG = 'CHEBI'
  TYPE_NAME = 'experimental_condition'

  def up
    co = CellOntology.find_or_initialize_by(tag: TAG)
    co.assign_attributes(
      name: 'Chemical Entities of Biological Interest',
      format: 'obo',
      tax_ids: nil,
      file_url: 'http://purl.obolibrary.org/obo/chebi/chebi_lite.obo',
      url: 'https://www.ebi.ac.uk/chebi/',
      obsolete: false
    )
    co.url_mask = 'https://www.ebi.ac.uk/chebi/{ID}' if co.url_mask.blank?
    co.save!

    ott = experimental_condition_type
    return unless ott

    ids = id_list(ott)
    ott.update!(cell_ontology_ids: (ids + [co.id]).join(',')) unless ids.include?(co.id)
  end

  def down
    co = CellOntology.find_by(tag: TAG)
    return unless co

    ott = experimental_condition_type
    ott&.update!(cell_ontology_ids: (id_list(ott) - [co.id]).join(','))
    execute("DELETE FROM cell_ontology_terms WHERE cell_ontology_id = #{co.id.to_i}")
    co.destroy!
  end

  private

  def experimental_condition_type
    OntologyTermType.find_by(field_group_id: TYPE_NAME) || OntologyTermType.find_by(name: TYPE_NAME)
  end

  def id_list(ott)
    ott.cell_ontology_ids.to_s.split(',').map(&:strip).reject(&:blank?).map(&:to_i)
  end
end
