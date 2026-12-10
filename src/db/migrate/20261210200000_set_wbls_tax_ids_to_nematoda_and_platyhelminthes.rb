# frozen_string_literal: true

# scFAIR schema.md development_stage_ontology_term_id: WBls covers Nematoda (NCBITaxon:6231) and
# Platyhelminthes (NCBITaxon:6157), validation root WBls:0000075 (worm life stage), not only
# C. elegans. cell_ontologies.tax_ids lists clade nodes (CellOntology#applies_to_tax_id?: organism =
# node or descendant), matching rules.yaml cross_field.organism_dev_stage_mapping, so the compliance
# fix form (Scfair::ProjectOntologyResolutionChecker) resolves WBls stages of any nematode or flatworm.
# WBbt (cell type, tissue) stays C. elegans only and is not changed.
class SetWblsTaxIdsToNematodaAndPlatyhelminthes < ActiveRecord::Migration[8.1]
  NEMATODA_AND_PLATYHELMINTHES = '6231,6157'
  C_ELEGANS = '6239'

  def up
    execute("UPDATE cell_ontologies SET tax_ids = '#{NEMATODA_AND_PLATYHELMINTHES}' WHERE tag = 'WBls'")
  end

  def down
    execute("UPDATE cell_ontologies SET tax_ids = '#{C_ELEGANS}' WHERE tag = 'WBls'")
  end
end
