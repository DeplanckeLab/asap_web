# frozen_string_literal: true

# scFAIR "descendant" (schema.md General Requirements, "Descendants and cross-referenced terms"): the
# transitive is_a closure plus the genus of intersection_of axioms, computed within one ontology file
# (collected-metazoan for the ontologies merged into it, the ontology itself otherwise), without part_of
# or cross-reference bridges. The existing cell_ontology_terms.lineage keeps ASAP's broader lineage
# (part_of, xref bridges), which gene sets and the CLA term types still read.
#
# - cell_ontology_terms.isa_lineage: ids of the rows of the same ontology file that are is_a / genus
#   ancestors of this row (comma-separated); NULL until rake extract_ids_from_ontologies has computed it.
# - cell_ontologies.obo_format_version: set by rake load_ontologies once the file has been parsed with
#   intersection_of kept in content_json (AsapData::OntologyOboParsing::FORMAT_VERSION).
# - cell_ontologies.isa_lineage_version: set by rake extract_ids_from_ontologies once isa_lineage is
#   computed for every row of the ontology (AsapData::OntologyIsaLineage::FORMAT_VERSION). Until then
#   Scfair::OntologyLineageResolver reports descent as not verified (or falls back to the old lineage).
# - index on (identifier, cell_ontology_id): finds the copy of a term inside another ontology file.
#
# Idempotent (column_exists? / index_exists?), so it can be applied to a database already patched by hand.
class AddIsaLineageToCellOntologyTerms < ActiveRecord::Migration[8.1]
  INDEX_NAME = 'idx_cot_identifier_cell_ontology'

  def up
    add_column :cell_ontology_terms, :isa_lineage, :text unless column_exists?(:cell_ontology_terms, :isa_lineage)
    add_column :cell_ontologies, :obo_format_version, :integer unless column_exists?(:cell_ontologies, :obo_format_version)
    add_column :cell_ontologies, :isa_lineage_version, :integer unless column_exists?(:cell_ontologies, :isa_lineage_version)
    return if index_exists?(:cell_ontology_terms, [:identifier, :cell_ontology_id], name: INDEX_NAME)

    add_index :cell_ontology_terms, [:identifier, :cell_ontology_id], name: INDEX_NAME
  end

  def down
    remove_index :cell_ontology_terms, name: INDEX_NAME if index_exists?(:cell_ontology_terms, [:identifier, :cell_ontology_id], name: INDEX_NAME)
    remove_column :cell_ontologies, :isa_lineage_version if column_exists?(:cell_ontologies, :isa_lineage_version)
    remove_column :cell_ontologies, :obo_format_version if column_exists?(:cell_ontologies, :obo_format_version)
    remove_column :cell_ontology_terms, :isa_lineage if column_exists?(:cell_ontology_terms, :isa_lineage)
  end
end
