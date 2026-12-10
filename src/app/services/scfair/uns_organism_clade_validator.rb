# frozen_string_literal: true

module Scfair
  # uns organism_ontology_term_id kingdom rule. schema.md: "In this schema version, this MUST be
  # NCBITaxon:33208 for Metazoa or NCBITaxon:33090 for Viridiplantae, or a descendant of either."
  # The clades come from rules.yaml ontology_fields.organism_ontology_term_id.allowed_clades; the lineage
  # from the ASAP NCBI taxonomy table (NcbiTaxonomyLineageResolver, loaded by ncbi_taxonomy:load_nodes).
  # Without that table, or for a taxon absent from it, the rule is not verified: a warning (maintainer decision 8).
  class UnsOrganismCladeValidator
    CHECK_FIELD = 'ontology.semantics.organism_ontology_term_id.lineage'
    TERM_FIELD = 'organism_ontology_term_id'

    def initialize(field_values:, format:, lineage: ::NcbiTaxonomyLineageResolver.shared)
      @field_values = field_values || {}
      @format = format.to_s
      @lineage = lineage
    end

    def call
      term_id = first_value(Rules.field_path(@format, :uns, TERM_FIELD))
      return skip("#{TERM_FIELD} not set") if term_id.blank?

      tax_id = term_id[/\ANCBITaxon:(\d+)\z/, 1]&.to_i
      return skip("#{TERM_FIELD} #{term_id.inspect} is not an NCBITaxon term") unless tax_id&.positive?

      clades = allowed_clades
      return skip('No allowed organism clades configured') if clades.empty?

      clade = clades.find { |_term, id| id == tax_id }&.first
      return pass(term_id, clade) if clade

      return not_verified('NCBI taxonomy not loaded in ASAP') unless @lineage.taxonomy_available?

      ancestors = Array(@lineage.self_and_ancestors(tax_id))
      return not_verified("#{term_id} is not in the ASAP NCBI taxonomy table") if ancestors.size <= 1

      clade = clades.find { |_term, id| ancestors.include?(id) }&.first
      return pass(term_id, clade) if clade

      message = "#{TERM_FIELD} must be #{clades.keys.join(' or ')} or a descendant (found #{term_id})"
      {
        errors: [{ field: CHECK_FIELD, message: message }],
        valid_checks: [{ field: CHECK_FIELD, status: 'failed', message: message }]
      }
    end

    private

    # { "NCBITaxon:33208" => 33208, ... }
    def allowed_clades
      Array(Rules.ontology_field(TERM_FIELD)[:allowed_clades]).map(&:to_s).each_with_object({}) do |term, out|
        id = term[/\ANCBITaxon:(\d+)\z/, 1]
        out[term] = id.to_i if id
      end
    end

    def first_value(path)
      Array(@field_values[path] || @field_values[path.to_sym]).first.to_s.strip.presence
    end

    def pass(term_id, clade)
      message = term_id == clade ? "#{TERM_FIELD} is #{clade}" : "#{TERM_FIELD} #{term_id} is a descendant of #{clade}"
      { errors: [], valid_checks: [{ field: CHECK_FIELD, status: 'passed', message: message }] }
    end

    def skip(message)
      { errors: [], valid_checks: [{ field: CHECK_FIELD, status: 'skipped', message: message }] }
    end

    def not_verified(reason)
      message = "Organism kingdom not verified: #{reason}"
      { errors: [], valid_checks: [{ field: CHECK_FIELD, status: 'warning', message: message }] }
    end
  end
end
