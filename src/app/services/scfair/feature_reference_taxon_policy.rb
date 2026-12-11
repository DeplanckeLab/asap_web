# frozen_string_literal: true

module Scfair
  # feature_reference allowance for var metadata: any Ensembl species (lineage roots and Ensembl
  # division subdomains from constants.feature_reference_policy) and Ensembl COVID-19.
  class FeatureReferenceTaxonPolicy
    def self.allowed?(reference, biotype:)
      new.allowed?(reference, biotype:)
    end

    def self.allowed_gene_reference?(reference)
      new.allowed_gene_reference?(reference)
    end

    def initialize(lineage_resolver: ::NcbiTaxonomyLineageResolver.shared, remote_lookup: EnsemblReferenceLookup.new)
      @lineage_resolver = lineage_resolver
      @remote_lookup = remote_lookup
      @config = Rules.feature_reference_policy
    end

    def allowed?(reference, biotype:)
      ref = reference.to_s
      case biotype.to_s
      when 'spike-in'
        ref == spike_in_taxon
      when 'gene'
        allowed_gene_reference?(ref)
      else
        allowed_gene_reference?(ref) || ref == spike_in_taxon
      end
    end

    def allowed_gene_reference?(reference)
      tax_id = extract_tax_id(reference)
      return false unless tax_id

      return true if tax_id == covid_tax_id
      return true if lineage_allowed?(tax_id)
      return true if remote_ensembl_organism?(tax_id)

      false
    end

    def rejection_message(reference, biotype:)
      ref = reference.to_s
      case biotype.to_s
      when 'spike-in'
        return nil if ref == spike_in_taxon

        "#{ref}: spike-in feature_reference must be #{spike_in_taxon}"
      when 'gene'
        return nil if allowed_gene_reference?(ref)

        "#{ref}: not an allowed feature_reference for feature_biotype \"gene\" (#{Rules.feature_reference_policy_requirement_text})"
      else
        return nil if allowed?(ref, biotype:)

        "#{ref}: not an allowed feature_reference for feature_biotype #{biotype.inspect}"
      end
    end

    # True when ASAP cannot decide whether an NCBITaxon term not otherwise allowed descends from an allowed root:
    # the NCBI taxonomy is not loaded (the clade check of organism_ontology_term_id is then not verified either).
    def lineage_unverifiable?(reference)
      extract_tax_id(reference.to_s).present? && !@lineage_resolver.taxonomy_available?
    end

    def lineage_allowed?(tax_id)
      lineage_root_tax_ids.any? { |root_tax_id| @lineage_resolver.descendant_of?(tax_id, root_tax_id) }
    end

    def remote_ensembl_organism?(tax_id)
      return false unless @remote_lookup.remote_available?

      organism = @remote_lookup.remote_organism_for_tax_id(tax_id)
      return false unless organism

      subdomain = @remote_lookup.ensembl_subdomain_for_organism(organism).to_s
      @config[:ensembl_subdomains].include?(subdomain)
    rescue StandardError
      false
    end

    private

    def spike_in_taxon
      @config[:spike_in_taxon]
    end

    def covid_tax_id
      @config[:covid_tax_id]
    end

    def lineage_root_tax_ids
      @config[:lineage_root_tax_ids]
    end

    def extract_tax_id(reference)
      match = reference.to_s.match(/\ANCBITaxon:(\d+)\z/)
      return nil unless match

      match[1].to_i
    end
  end
end
