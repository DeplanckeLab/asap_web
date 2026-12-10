# frozen_string_literal: true

module Scfair
  # Ontology PREFIX:ID format checks from extracted field values.
  class ExtractOntologyFormatValidator
    def initialize(field_values:, format:)
      @field_values = field_values || {}
      @format = format.to_s
    end

    def call
      errors = []
      warnings = []
      valid_checks = []
      @organism_term_id = TissueOntologyValidation.organism_from(@field_values, @format)

      Rules.ontology_paths(@format).each do |path, prefixes|
        values = distinct_values(path)
        next if values.empty?

        issues = 0
        term_checks(path, values, prefixes).each do |term, term_prefixes, term_specials|
          next if special_value?(path, term) || term_specials.include?(term)

          unless Rules.valid_ontology_term_identifier_format?(term, field_name(path))
            errors << CheckResult.ontology_format(
              field: path,
              format: @format,
              status: 'failed',
              code: Rules.cellosaurus_ontology_term?(term) ? 'cellosaurus_disallowed' : 'invalid_obo',
              message: Rules.ontology_format_error_message(term, field_name(path))
            )
            issues += 1
            next
          end

          prefix = Rules.ontology_term_prefix(term)
          next if Rules.ontology_term_matches_prefixes?(term, term_prefixes)

          errors << CheckResult.ontology_format(
            field: path,
            format: @format,
            status: 'failed',
            code: 'unexpected_prefix',
            message: "Unexpected ontology prefix '#{prefix}' for #{path}"
          )
          issues += 1
        end

        next unless issues.zero?

        valid_checks << CheckResult.ontology_format(
          field: path,
          format: @format,
          status: 'passed',
          code: 'valid'
        )
      end

      { errors: errors, warnings: warnings, valid_checks: valid_checks }
    end

    private

    def field_name(path)
      path.to_s.split('/').last
    end

    def distinct_values(path)
      Array(@field_values[path] || @field_values[path.to_sym]).map(&:to_s).reject(&:blank?)
    end

    def special_value?(path, term)
      specials = Rules.allowed_special_values(@format)[path] ||
                 Rules.allowed_special_values(@format)[path.to_sym] ||
                 []
      specials.include?(term)
    end

    # [term, allowed prefixes, extra special values] triples. Tissue prefixes depend on the
    # tissue_type of the cells carrying each term (UBERON for tissue, CVCL for cell line, CL for
    # primary cell culture, which also allows "unknown").
    def term_checks(path, values, default_prefixes)
      unless TissueOntologyValidation.field?(field_name(path))
        return values.flat_map { |value| Rules.split_multi_value(value) }.uniq.map { |term| [term, default_prefixes, []] }
      end

      TissueOntologyValidation.tissue_terms_by_type(@field_values, @format).flat_map do |tissue_type, terms|
        prefixes = TissueOntologyValidation.format_prefixes(
          tissue_type: tissue_type,
          organism: @organism_term_id,
          default_prefixes: default_prefixes
        )
        specials = TissueOntologyValidation.special_values(tissue_type: tissue_type)
        terms.map { |term| [term, prefixes, specials] }
      end.uniq
    end
  end
end
