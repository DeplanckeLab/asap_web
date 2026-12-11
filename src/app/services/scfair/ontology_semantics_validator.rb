# frozen_string_literal: true

module Scfair
  class OntologySemanticsValidator
    def initialize(field_values:, format:)
      @field_values = field_values || {}
      @format = format
      @resolver = OntologyLineageResolver.new
      @errors = []
      @warnings = []
      @valid_checks = []
    end

    def call
      checks = []
      @tissue_type = TissueOntologyValidation.tissue_type_from(@field_values, @format)
      @organism = TissueOntologyValidation.organism_from(@field_values, @format)
      field_names.each do |field_name|
        rules = semantic_rules_for(field_name)
        next if rules.blank?
        path = path_for(field_name)
        values = split_values(@field_values[path])
        next if values.empty?

        allowed_check_failed = false
        existence_check_failed = false
        existence_check_tested = false
        banned_check_failed = false
        lineage_check_failed = false
        special_check_failed = false
        ordering_check_failed = false
        allowed_specials = OntologySemanticRules.allowed_special_values_for(field_name)

        ordering_failures = []
        if rules[:sorted_multi]
          ordering_failures = multi_value_ordering_failures(@field_values[path], allowed_specials)
          if ordering_failures.any?
            delimiter = Rules.multi_value_delimiter
            @errors << {
              field: "ontology.semantics.#{field_name}.ordering",
              message: "#{field_name} values must be unique and sorted lexically with '#{delimiter}' separator — #{ordering_failures.join('; ')}"
            }
            ordering_check_failed = true
          end
        end

        standalone_failures = standalone_term_failures(@field_values[path], rules[:standalone_terms])
        standalone_failures.each do |failure|
          @errors << { field: "ontology.semantics.#{field_name}.allowed_terms", message: failure }
          allowed_check_failed = true
        end

        term_checks = semantic_term_checks(field_name, values, rules)
        existence_seen = Set.new
        # Checks that ASAP cannot make (schema decision: a WARNING "not verified", not a silent pass):
        # { existence: [[term, reason]], descendants: [[term, reason]], banned_terms: [[term, reason]] }.
        not_verified = Hash.new { |hash, key| hash[key] = [] }
        term_checks.each do |identifier, term_rules|
          # Tissue terms of primary cell culture cells carry their own special values ("unknown").
          next if special_value?(identifier, allowed_specials) || special_value?(identifier, term_rules[:allowed_special_values])

          existence_check_tested = true
          first_seen = existence_seen.add?(identifier)
          unless @resolver.exists?(identifier)
            next unless first_seen

            unless @resolver.ontology_loaded_for?(identifier)
              prefix = Rules.ontology_term_prefix(identifier)
              not_verified[:existence] << [identifier, "the #{prefix} ontology is not loaded in ASAP"]
              next
            end

            obsolete = CellOntologyTerm.original.find_by(identifier: identifier.to_s)
            if obsolete&.obsolete?
              successor = CellOntologyTerm.successor_identifier(identifier)
              hint = successor.present? ? " (obsolete; consider #{successor})" : ' (obsolete)'
              @errors << {
                field: "ontology.semantics.#{field_name}.existence",
                message: "#{identifier}: obsolete term not allowed for compliance#{hint}"
              }
            else
              @errors << { field: "ontology.semantics.#{field_name}.existence", message: "#{identifier}: term not found in ontology DB" }
            end
            existence_check_failed = true
            allowed_check_failed = true
            next
          end

          if term_rules[:allowed_exact]&.include?(identifier)
            next
          end

          next if cellosaurus_term?(field_name, identifier)

          if term_rules[:any_roots].present?
            roots = term_rules[:any_roots]
            # Strict unless the rule says include_roots: the schema's "the most accurate descendant of X"
            # excludes X itself (schema.md "Descendants and cross-referenced terms").
            include_roots = term_rules[:include_roots] == true
            root_checks = roots.map { |root| @resolver.check(identifier, root, include_self: include_roots) }
            unknown = root_checks.select { |check| check.status == :unknown }
            if root_checks.any? { |check| check.status == :yes }
              nil # a descendant of one root
            elsif unknown.any?
              not_verified[:descendants] << [identifier, unknown.map(&:reason).uniq.join('; ')]
            else
              message = if !include_roots && roots.include?(identifier)
                          "#{identifier}: must be a descendant of #{roots.join(' or ')}, not a root itself"
                        else
                          "#{identifier}: must be under #{roots.join(' or ')}"
                        end
              @errors << { field: "ontology.semantics.#{field_name}.lineage", message: message }
              lineage_check_failed = true
            end
          elsif term_rules[:allowed_exact].present?
            @errors << {
              field: "ontology.semantics.#{field_name}.allowed_terms",
              message: "#{identifier}: not an allowed term for #{field_name}"
            }
            allowed_check_failed = true
          end

          if term_rules[:forbidden_branches].present?
            # A forbidden branch is the root and its descendants ("X and its descendants").
            term_rules[:forbidden_branches].each do |root|
              branch_check = @resolver.check(identifier, root, include_self: true)
              case branch_check.status
              when :yes
                @errors << { field: "ontology.semantics.#{field_name}.lineage", message: "#{identifier}: must not be under #{root}" }
                banned_check_failed = true
              when :unknown
                not_verified[:banned_terms] << [identifier, "#{root}: #{branch_check.reason}"]
              end
            end
          end

          if term_rules[:forbidden_exact]&.include?(identifier)
            @errors << { field: "ontology.semantics.#{field_name}.forbidden", message: "#{identifier}: forbidden term for #{field_name}" }
            banned_check_failed = true
          end
        end

        pair = check_label_id_pair(field_name, values, allowed_specials)
        if pair[:error]
          @errors << pair[:error]
          checks << {
            field: pair[:error][:field],
            status: 'failed',
            message: pair[:error][:message]
          }
          special_check_failed = true if pair[:error][:field].to_s.include?('special')
        elsif pair[:check]
          checks << pair[:check]
        end

        checks << {
          field: "ontology.semantics.#{field_name}.allowed_terms",
          status: allowed_check_failed ? 'failed' : 'passed',
          message: allowed_check_failed ? 'Allowed/known ontology term checks failed' : 'Allowed/known ontology term checks passed'
        }

        if existence_check_tested
          checks << subcheck(field_name, 'existence', existence_check_failed, not_verified[:existence],
                             failed_message: 'Ontology term existence checks failed',
                             passed_message: 'Ontology term existence checks passed',
                             what: 'existence')
        end

        if term_checks.any? { |_term, term_rules| term_rules[:forbidden_exact].present? || term_rules[:forbidden_branches].present? }
          checks << subcheck(field_name, 'banned_terms', banned_check_failed, not_verified[:banned_terms],
                             failed_message: 'Banned ontology term checks failed',
                             passed_message: 'Banned ontology term checks passed',
                             what: 'descent from a forbidden branch')
        end

        if term_checks.any? { |_term, term_rules| term_rules[:any_roots].present? }
          checks << subcheck(field_name, 'descendants', lineage_check_failed, not_verified[:descendants],
                             failed_message: 'Descendant/root restriction checks failed',
                             passed_message: 'Descendant/root restriction checks passed',
                             what: 'descent from the validation roots')
        end

        if rules[:sorted_multi]
          checks << {
            field: "ontology.semantics.#{field_name}.sorted_multi",
            status: ordering_check_failed ? 'failed' : 'passed',
            message: if ordering_check_failed
                       "Multi-value ordering/uniqueness failed — #{ordering_failures.join('; ')}"
                     else
                       'Multi-value ordering/uniqueness passed'
                     end
          }
        end

        if allowed_specials.any?
          special_list = allowed_specials.join(', ')
          checks << {
            field: "ontology.semantics.#{field_name}.special_values",
            status: special_check_failed ? 'failed' : 'passed',
            message: if special_check_failed
                       "Special-value checks failed (allowed: #{special_list})"
                     else
                       "Special-value checks passed (allowed: #{special_list})"
                     end
          }
        end
      end

      { errors: @errors.uniq, warnings: @warnings.uniq, valid_checks: (@valid_checks + checks).uniq }
    end

    private

    NOT_VERIFIED_EXAMPLES = 5

    # One subcheck entry: failed, else "warning" when some terms could not be verified (each such case
    # is also a warning: schema decision, "not verified" rather than a silent pass), else passed.
    def subcheck(field_name, suffix, failed, unverified, failed_message:, passed_message:, what:)
      field = "ontology.semantics.#{field_name}.#{suffix}"
      warning = not_verified_message(what, unverified)
      @warnings << { field: field, message: warning } if warning
      return { field: field, status: 'failed', message: failed_message } if failed
      return { field: field, status: 'warning', message: warning } if warning

      { field: field, status: 'passed', message: passed_message }
    end

    # "Not verified: <what> of 2 terms (RnorDv:0000001, RnorDv:0000002): <reason>".
    def not_verified_message(what, entries)
      return nil if entries.blank?

      terms = entries.map(&:first).uniq
      examples = terms.first(NOT_VERIFIED_EXAMPLES).join(', ')
      examples += ", ... (#{terms.size - NOT_VERIFIED_EXAMPLES} more)" if terms.size > NOT_VERIFIED_EXAMPLES
      reasons = entries.map(&:last).uniq.first(3).join('; ')
      "Not verified: #{what} of #{terms.size} #{'term'.pluralize(terms.size)} (#{examples}): #{reasons}"
    end

    def field_names
      Rules.semantic_field_names
    end

    # [term, rules] pairs. Tissue rules depend on the tissue_type of the cells carrying each
    # term (UBERON roots for tissue, CL roots for primary cell culture, Cellosaurus for cell line).
    def semantic_term_checks(field_name, values, rules)
      return values.uniq.map { |term| [term, rules] } unless TissueOntologyValidation.field?(field_name)

      groups = TissueOntologyValidation.tissue_terms_by_type(@field_values, @format)
      return values.uniq.map { |term| [term, rules] } if groups.empty?

      groups.flat_map do |tissue_type, terms|
        group_rules = TissueOntologyValidation.semantic_rules(tissue_type: tissue_type, organism: @organism) || {}
        terms.map { |term| [term, group_rules] }
      end.uniq
    end

    def semantic_rules_for(field_name)
      if TissueOntologyValidation.field?(field_name)
        return TissueOntologyValidation.semantic_rules(tissue_type: @tissue_type, organism: @organism)
      end

      OntologySemanticRules.rules_for(field_name, organism: @organism)
    end

    def path_for(field_name)
      if @format == 'h5ad'
        "obs/#{field_name}"
      else
        "/col_attrs/#{field_name}"
      end
    end

    def split_values(raw)
      Array(raw).flat_map { |v| Rules.split_multi_value(v) }
    end

    def multi_value_ordering_failures(raw_values, allowed_specials)
      delimiter = Rules.multi_value_delimiter
      Array(raw_values).filter_map do |raw|
        parts = Rules.split_multi_value(raw)
        next if parts.size <= 1

        normalized = parts.reject { |v| special_value?(v, allowed_specials) }
        next if normalized.empty?

        issues = []
        if normalized.uniq.size != normalized.size
          dups = normalized.group_by(&:itself).select { |_term, occurrences| occurrences.size > 1 }.keys
          issues << "duplicate #{'term'.pluralize(dups.size)} #{dups.join(', ')}"
        end
        if normalized != normalized.sort
          issues << "not sorted lexically (expected #{normalized.sort.join(delimiter)})"
        end
        next if issues.empty?

        %("#{raw}": #{issues.join('; ')})
      end
    end

    # Terms valid only as the whole value (semantic_rules.<field>.standalone_terms: disease PATO:0000461 normal,
    # and the special values "unknown" and "na" of tissue, cell type, development stage, sex and ethnicity): one
    # message per value that combines such a term with others.
    def standalone_term_failures(raw_values, standalone_terms)
      standalone = Array(standalone_terms).map(&:to_s)
      return [] if standalone.empty?

      Array(raw_values).filter_map do |raw|
        parts = Rules.split_multi_value(raw)
        next if parts.size <= 1

        found = parts & standalone
        next if found.empty?

        %(#{found.join(', ')} must be the only term of the value, not combined with other terms ("#{raw}"))
      end.uniq
    end

    def special_value?(v, allowed_specials = nil)
      return false if allowed_specials.blank?

      allowed_specials.include?(v)
    end

    def cellosaurus_term?(field_name, identifier)
      Rules.cellosaurus_ontology_term?(identifier) && Rules.ontology_allows_cellosaurus_format?(field_name)
    end

    def check_label_id_pair(field_name, id_values, allowed_specials = [])
      return {} if Rules.obs_label_pair_fields.key?(field_name.to_s)
      label_field = OntologySemanticRules.label_field_name(field_name)
      return {} if label_field.blank?

      path = path_for(field_name)
      pairs_key = "#{path}#label_pairs"
      pair_entries = Array(@field_values[pairs_key]).map(&:to_s).map(&:strip).reject(&:blank?)
      return check_extracted_label_pairs(field_name, pair_entries, allowed_specials) if pair_entries.any?

      label_path = path_for(label_field)
      labels = split_values(@field_values[label_path])
      return {} if labels.empty?

      if labels.size != id_values.size
        return {
          error: {
            field: "ontology.semantics.#{field_name}.label_pair",
            message: "#{field_name} and #{label_field} must contain the same number of ' || '-separated values"
          }
        }
      end

      id_values.each_with_index do |identifier, idx|
        pair_error = validate_label_for_identifier(field_name, identifier, labels[idx].to_s, allowed_specials)
        return pair_error if pair_error
      end

      {
        check: {
          field: "ontology.semantics.#{field_name}.label_pair",
          status: 'passed',
          message: 'ID/label pairs are coherent'
        }
      }
    end

    def check_extracted_label_pairs(field_name, pair_entries, allowed_specials)
      label_field = OntologySemanticRules.label_field_name(field_name)
      pair_entries.each do |entry|
        pairs = Rules.label_pair_token_pairs(entry)
        if pairs.nil?
          return {
            error: {
              field: "ontology.semantics.#{field_name}.label_pair",
              message: "#{field_name} and #{label_field} must contain the same number of ' || '-separated values"
            }
          }
        end

        pairs.each do |id_val, label_val|
          next if id_val.blank?

          pair_error = validate_label_for_identifier(field_name, id_val, label_val.to_s, allowed_specials)
          return pair_error if pair_error
        end
      end

      {
        check: {
          field: "ontology.semantics.#{field_name}.label_pair",
          status: 'passed',
          message: 'ID/label pairs are coherent'
        }
      }
    end

    def validate_label_for_identifier(field_name, identifier, label, allowed_specials)
      if special_value?(identifier, allowed_specials)
        return nil if label == identifier

        return {
          error: {
            field: "ontology.semantics.#{field_name}.special_label_pair",
            message: "Label must match special ontology id value -- expected #{identifier}, got #{label}"
          }
        }
      end

      term = CellOntologyTerm.active_original_by_identifier(identifier)
      # strip: Cellosaurus names loaded before the load_ontologies fix carry a leading space.
      return nil if term && term.name.to_s.strip == label

      if term.nil?
        successor = CellOntologyTerm.active_original_or_successor(identifier)
        if successor
          expected = successor.name.to_s.strip
          return {
            error: {
              field: "ontology.semantics.#{field_name}.label_pair",
              message: "ID/label mismatch for obsolete #{identifier}: replace with #{successor.identifier} ('#{expected}'), got '#{label}'"
            }
          }
        end
      end

      expected = term&.name.to_s.strip.presence || 'n/a'
      {
        error: {
          field: "ontology.semantics.#{field_name}.label_pair",
          message: "ID/label mismatch for #{identifier}: expected '#{expected}', got '#{label}'"
        }
      }
    end
  end
end
