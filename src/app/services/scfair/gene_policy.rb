# frozen_string_literal: true

module Scfair
  # How a project's H5AD export (output.h5ad, the only one per loom) handles genes sharing an Ensembl ID and genes
  # not found in Ensembl. Stored per project in projects.scfair_gene_policy; each export run records the one it used.
  #
  # ASAP keeps every row of the uploaded file, so the loom's Accession repeats an Ensembl ID for copies of one gene
  # (R make.unique Flg, Flg.1) and for a gene and its alias, and is "__unknown" for every gene not found in Ensembl.
  # scFAIR needs one row per Ensembl ID: the reducing policies leave the unknown genes out and reduce each repeated
  # ID (asap_run loom_to_h5ad.v8.py --scfair_genes). KEEP_ALL exports every row, so that H5AD is not scFAIR-compliant:
  # it is never offered for a project that is public or being made public.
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
      },
      'keep_all' => {
        label: 'Keep every row (not scFAIR-compliant)',
        description: 'Export every row of the loom, with the genes not found in Ensembl. The H5AD is then not ' \
                     'compliant with scFAIR, and cannot be used to make the project public.',
        effect: 'every row is kept'
      }
    }.freeze
    KEEP_ALL = 'keep_all'
    # The policies whose H5AD has one row per Ensembl ID (passed to the exporter as --scfair_genes).
    REDUCING = (POLICIES.keys - [KEEP_ALL]).freeze

    module_function

    def valid?(policy)
      POLICIES.key?(policy.to_s)
    end

    # A policy whose export is scFAIR-compliant (one row per Ensembl ID); false for KEEP_ALL and invalid values.
    def reduces?(policy)
      REDUCING.include?(policy.to_s)
    end

    # The policies an owner may pick: never KEEP_ALL for a project that is public or being made public.
    def selectable(project, publishing: false)
      return REDUCING if publishing || project.try(:public?) || project.try(:publishing?)

      POLICIES.keys
    end

    def selectable?(policy, project, publishing: false)
      selectable(project, publishing: publishing).include?(policy.to_s)
    end

    def label(policy)
      POLICIES.dig(policy.to_s, :label)
    end

    def effect(policy)
      POLICIES.dig(policy.to_s, :effect)
    end

    # Whether the owner has a choice to make, from the report's gene_index (VarIndexValidator.gene_index_summary):
    # some Ensembl ID is on several rows, or some gene was not found in Ensembl. Without a gene_index (a report from
    # before it was recorded) the choice is offered, as before.
    def choice_needed?(gene_index)
      return true unless gene_index.is_a?(Hash)

      index = gene_index.transform_keys(&:to_s)
      index['n_repeated_ids'].to_i.positive? || index['n_unknown'].to_i.positive?
    end
  end
end
