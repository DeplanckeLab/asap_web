# frozen_string_literal: true

module Scfair
  # How the scFAIR-compliant H5AD export reduces a project's genes to one row per Ensembl ID
  # (asap_run loom_to_h5ad.v8.py --scfair_genes). Stored per project in projects.scfair_gene_policy.
  #
  # ASAP keeps every row of the uploaded file, so the loom's Accession repeats an Ensembl ID for copies of one gene
  # (R make.unique Flg, Flg.1) and for a gene and its alias, and is "__unknown" for every gene not found in Ensembl.
  # scFAIR needs one row per Ensembl ID: the scFAIR export leaves the unknown genes out and reduces each repeated ID
  # with the chosen policy. The plain H5AD export keeps every row.
  module GenePolicy
    DEFAULT = 'keep_max'
    POLICIES = {
      'keep_max' => {
        label: 'Keep the most expressed row',
        description: 'For each Ensembl ID, keep the row with the most counts and drop the others. ' \
                     "Never mixes two genes' counts.",
        effect: 'the row with the most counts is kept'
      },
      'sum' => {
        label: 'Sum the rows',
        description: 'Add the rows of each Ensembl ID, in every matrix (counts, normalized values and layers). ' \
                     "Keeps every count, but may add another gene's counts under that ID.",
        effect: 'the rows are summed'
      },
      'keep_first' => {
        label: 'Keep the first row',
        description: 'For each Ensembl ID, keep the first row of the file and drop the others.',
        effect: 'the first row is kept'
      }
    }.freeze

    module_function

    def valid?(policy)
      POLICIES.key?(policy.to_s)
    end

    def label(policy)
      POLICIES.dig(policy.to_s, :label)
    end

    def effect(policy)
      POLICIES.dig(policy.to_s, :effect)
    end
  end
end
