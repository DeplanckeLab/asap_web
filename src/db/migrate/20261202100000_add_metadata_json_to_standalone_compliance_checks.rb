# frozen_string_literal: true

# Compact facet block (label + ontology id + cell counts, n_obs) per standalone check,
# kept apart from result_json so the results payload stays small. NULL = recorded
# before facet metadata existed (re-validate to fill it).
class AddMetadataJsonToStandaloneComplianceChecks < ActiveRecord::Migration[8.1]
  def change
    add_column :standalone_compliance_checks, :metadata_json, :jsonb
  end
end
