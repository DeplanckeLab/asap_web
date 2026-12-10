# frozen_string_literal: true

# How the scFAIR-compliant H5AD export handles genes sharing an Ensembl ID (keep_max, keep_first or sum; see
# Scfair::GenePolicy). Chosen on the compliance fix page; nil until the owner chooses.
class AddScfairGenePolicyToProjects < ActiveRecord::Migration[8.1]
  def change
    add_column :projects, :scfair_gene_policy, :string
  end
end
