# frozen_string_literal: true

module Scfair
  # Validates scFAIR experimental_condition_* and perturbation_types obs fields.
  class ExperimentalConditionValidator
    CHECK_PREFIX = 'obs.experimental_condition'

    def initialize(field_values:, format:)
      @field_values = field_values || {}
      @format = format.to_s
      @rules = Rules.experimental_condition_rules
      @delimiter = @rules[:delimiter]
      @na_value = @rules[:na_value]
      @no_perturbations = @rules[:no_perturbations_value]
      @perturbation_types = Rules.enum_field_values('perturbation_types')
      @term_rules = Rules.experimental_condition_term_rules
      @resolver = OntologyLineageResolver.new
      @term_family_cache = {}
    end

    def call
      errors = []
      valid_checks = []

      obs_columns = column_names_for('obs')
      if obs_columns.empty?
        valid_checks << skip_check(obs_path(@rules[:label_field]), 'Observation column list not available; check skipped')
        valid_checks << skip_check(obs_path(@rules[:perturbation_types_field]), 'Observation column list not available; check skipped')
        return { errors: errors, valid_checks: valid_checks }
      end

      id_field = @rules[:id_field]
      label_field = @rules[:label_field]
      perturb_field = @rules[:perturbation_types_field]
      genetic_field = @rules[:genetic_perturbation_id_field]

      id_present = obs_columns.include?(id_field)
      label_present = obs_columns.include?(label_field)
      perturb_present = obs_columns.include?(perturb_field)
      genetic_present = obs_columns.include?(genetic_field)

      id_values = values_for_obs(id_field)
      all_na = id_values.empty? || id_values.all? { |value| value == @na_value }

      validate_id_presence(errors, valid_checks, id_present:, all_na:)
      validate_label_presence(errors, valid_checks, id_present:, label_present:)
      validate_perturbation_types_presence(
        errors,
        valid_checks,
        id_present:,
        perturb_present:,
        genetic_present:
      )

      if id_present
        validate_id_values(errors, valid_checks, id_values)
        validate_condition_terms(errors, valid_checks, id_values)
        validate_label_values(errors, valid_checks, label_present:) if label_present
        validate_plant_condition_terms(errors, valid_checks, id_values, perturb_present:)
        validate_perturbation_type_derivation(errors, valid_checks, id_values) if perturb_present
      end

      if perturb_present
        validate_perturbation_type_values(errors, valid_checks)
      end

      { errors: errors, valid_checks: valid_checks }
    end

    private

    def validate_id_presence(errors, valid_checks, id_present:, all_na:)
      check_field = obs_path(@rules[:label_field])

      if id_present && all_na
        message = "#{@rules[:id_field]} is present but all values are \"#{@na_value}\"; the column MUST NOT be present when every observation has no experimental condition"
        record_failure(errors, valid_checks, check_field:, message:)
      elsif id_present
        valid_checks << {
          field: check_field,
          status: 'passed',
          message: "#{@rules[:id_field]} column present with experimental condition metadata"
        }
      else
        valid_checks << {
          field: check_field,
          status: 'passed',
          message: "No #{@rules[:id_field]} column (all observations have no experimental condition)"
        }
      end
    end

    def validate_label_presence(errors, valid_checks, id_present:, label_present:)
      check_field = "#{CHECK_PREFIX}.label"

      if id_present && !label_present
        message = "#{@rules[:label_field]} is required when #{@rules[:id_field]} is present"
        record_failure(errors, valid_checks, check_field:, message:)
      elsif id_present
        valid_checks << { field: check_field, status: 'passed', message: "#{@rules[:label_field]} is present" }
      else
        valid_checks << { field: check_field, status: 'skipped', message: "#{@rules[:label_field]} not required" }
      end
    end

    def validate_perturbation_types_presence(errors, valid_checks, id_present:, perturb_present:, genetic_present:)
      check_field = "#{CHECK_PREFIX}.perturbation_types"
      required = id_present || genetic_present

      if required && !perturb_present
        message = "#{@rules[:perturbation_types_field]} is required when #{@rules[:id_field]} or #{@rules[:genetic_perturbation_id_field]} is present"
        record_failure(errors, valid_checks, check_field:, message:)
      elsif required
        valid_checks << { field: check_field, status: 'passed', message: "#{@rules[:perturbation_types_field]} is present" }
      else
        valid_checks << { field: check_field, status: 'skipped', message: "#{@rules[:perturbation_types_field]} not required" }
      end
    end

    def validate_id_values(errors, valid_checks, id_values)
      check_field = "#{CHECK_PREFIX}.id_values"
      invalid = []

      id_values.each do |value|
        next if value == @na_value

        terms = split_multi(value)
        if terms != terms.sort.uniq
          invalid << value
        end
      end

      if invalid.any?
        sample = invalid.first(3).join('; ')
        message = "#{@rules[:id_field]} multi-values must be unique and in ascending lexical order separated by \"#{@delimiter.strip}\" (invalid: #{sample})"
        record_failure(errors, valid_checks, check_field:, message:)
      else
        valid_checks << {
          field: check_field,
          status: 'passed',
          message: "#{@rules[:id_field]} values use valid ordering for multi-value entries"
        }
      end
    end

    # schema.md: values are "na" or CHEBI chemicals, UniProt proteins (anti-uniprot for
    # antibodies), EFO diet (EFO:0002755 or descendant) or temperature (EFO:0001702), plus PECO
    # for plants (validate_plant_condition_terms). "No other values MUST be present."
    def validate_condition_terms(errors, valid_checks, id_values)
      check_field = "#{CHECK_PREFIX}.terms"
      issues = []

      id_values.each do |value|
        next if value == @na_value

        terms = split_multi(value)
        issues << "#{value.inspect}: \"#{@na_value}\" cannot be combined with condition terms" if terms.include?(@na_value)
        terms.each do |term|
          next if term == @na_value

          issue = condition_term_issue(term)
          issues << issue if issue
        end
      end

      issues.uniq!
      if issues.any?
        sample = issues.first(5).join('; ')
        more = issues.size > 5 ? " (and #{issues.size - 5} more)" : ''
        record_failure(errors, valid_checks, check_field:, message: "#{@rules[:id_field]} terms are not allowed: #{sample}#{more}")
      else
        valid_checks << {
          field: check_field,
          status: 'passed',
          message: "#{@rules[:id_field]} uses allowed condition terms (CHEBI, UniProt, EFO diet/temperature, PECO for plants)"
        }
      end
    end

    def condition_term_issue(term)
      case condition_term_family(term)
      when :chemical
        if @term_rules[:chemical_forbidden_exact].include?(term)
          "#{term} is a CHEBI term that MUST NOT be used"
        elsif (branch = @term_rules[:chemical_forbidden_branches].find { |root| @resolver.descendant_of?(term, root) })
          "#{term} is under #{branch}, which MUST NOT be used"
        end
      when :protein
        accession = term.split(':', 2).last.to_s
        "#{term}: not a UniProt accession" unless accession.match?(@term_rules[:uniprot_accession_pattern])
      when :diet, :temperature, :plant
        nil
      when :efo_other
        "#{term}: EFO terms must be diet (#{@term_rules[:diet_root]} or a descendant) or temperature (#{@term_rules[:temperature_term]})"
      else
        "#{term}: not a CHEBI, UniProt, EFO diet/temperature or PECO term"
      end
    end

    # :chemical, :protein, :diet, :temperature, :plant, :efo_other or :other.
    def condition_term_family(term)
      @term_family_cache[term] ||= begin
        prefix, local = term.to_s.split(':', 2)
        if prefix == @term_rules[:chemical_prefix] && local.to_s.match?(/\A\d+\z/)
          :chemical
        elsif @term_rules[:protein_prefixes].include?(prefix) && local.present?
          :protein
        elsif term == @term_rules[:temperature_term]
          :temperature
        elsif prefix == @term_rules[:efo_prefix]
          diet = term == @term_rules[:diet_root] || @resolver.descendant_of?(term, @term_rules[:diet_root])
          diet ? :diet : :efo_other
        elsif Rules.ontology_term_matches_prefixes?(term, Rules.organism_plant_experimental_condition_prefixes)
          :plant
        else
          :other
        end
      end
    end

    # schema.md perturbation_types: the set of types present in the observation, derived from its
    # condition terms (CHEBI -> chemical, EFO diet -> diet, UniProt -> protein, EFO:0001702 ->
    # temperature). "genetic" comes from genetic_perturbation_id (perturb extension check) and
    # PECO terms from validate_plant_condition_terms; both are allowed here, not required.
    def validate_perturbation_type_derivation(errors, valid_checks, id_values)
      check_field = "#{CHECK_PREFIX}.perturbation_type_derivation"
      rows = condition_rows(@rules[:perturbation_types_field])
      issues = if rows
                 rows.filter_map { |row| perturbation_type_issue(row[@rules[:id_field]].to_s, row[@rules[:perturbation_types_field]].to_s) }.uniq
               else
                 dataset_perturbation_type_issues(id_values)
               end

      if issues.any?
        sample = issues.first(3).join('; ')
        more = issues.size > 3 ? " (and #{issues.size - 3} more)" : ''
        record_failure(errors, valid_checks, check_field:, message: "#{@rules[:perturbation_types_field]} must match the condition terms of each observation: #{sample}#{more}")
      else
        valid_checks << {
          field: check_field,
          status: 'passed',
          message: "#{@rules[:perturbation_types_field]} matches the experimental condition terms"
        }
      end
    end

    TYPE_BY_FAMILY = { chemical: 'chemical', diet: 'diet', protein: 'protein', temperature: 'temperature' }.freeze
    GENETIC_TYPE = 'genetic'

    def required_types(terms)
      terms.filter_map { |term| TYPE_BY_FAMILY[condition_term_family(term)] }.uniq
    end

    def perturbation_type_issue(id_value, types_value)
      types = split_multi(types_value)
      if id_value.blank? || id_value == @na_value
        # No condition: "no perturbations", or "genetic" alone when the cell is genetically perturbed.
        return nil if types == [@no_perturbations] || (types - [GENETIC_TYPE]).empty?

        return "#{@rules[:id_field]}=\"#{@na_value}\" with #{types_value.inspect} (expected \"#{@no_perturbations}\")"
      end

      terms = split_multi(id_value)
      required = required_types(terms)
      if types.include?(@no_perturbations)
        return "#{id_value} with #{types_value.inspect}" if required.any? || terms.any? { |term| condition_term_family(term) == :plant }

        return nil
      end

      allowed_extra = [GENETIC_TYPE]
      allowed_extra += Rules.organism_plant_perturbation_types if terms.any? { |term| condition_term_family(term) == :plant }
      missing = required - types
      extra = types - required - allowed_extra
      return nil if missing.empty? && extra.empty?

      parts = []
      parts << "missing #{missing.join(', ')}" if missing.any?
      parts << "unexpected #{extra.join(', ')}" if extra.any?
      "#{id_value} with #{types_value.inspect} (#{parts.join('; ')})"
    end

    # Older extracts (no per-cell pairing): every required type must appear in some value.
    def dataset_perturbation_type_issues(id_values)
      present = values_for_obs(@rules[:perturbation_types_field]).flat_map { |value| split_multi(value) }.uniq
      required = required_types(id_values.reject { |value| value == @na_value }.flat_map { |value| split_multi(value) })
      missing = required - present
      missing.empty? ? [] : ["no observation lists #{missing.join(', ')}"]
    end

    def validate_label_values(errors, valid_checks, label_present:)
      return unless label_present

      check_field = "#{CHECK_PREFIX}.label_values"
      mismatches = []
      rows = condition_rows(@rules[:label_field])
      if rows
        rows.each do |row|
          id_value = row[@rules[:id_field]]
          label_value = row[@rules[:label_field]]
          next unless id_value == @na_value && label_value != @na_value

          mismatches << "id=#{id_value} label=#{label_value.inspect}"
        end
      else
        # No per-cell pairing (older extract): only the dataset-level consequence is checkable.
        id_values = values_for_obs(@rules[:id_field])
        label_values = values_for_obs(@rules[:label_field])
        if id_values.include?(@na_value) && !label_values.include?(@na_value)
          mismatches << "id=#{@na_value} but no #{@rules[:label_field]} value is #{@na_value.inspect}"
        end
      end
      mismatches.uniq!

      if mismatches.any?
        sample = mismatches.first(3).join('; ')
        message = "#{@rules[:label_field]} MUST be \"#{@na_value}\" when #{@rules[:id_field]} is \"#{@na_value}\" (found: #{sample})"
        record_failure(errors, valid_checks, check_field:, message:)
      else
        valid_checks << {
          field: check_field,
          status: 'passed',
          message: "#{@rules[:label_field]} matches \"#{@na_value}\" where required"
        }
      end
    end

    # scFAIR Appendix B: PECO (plant experimental conditions) is Viridiplantae-only. A PECO term
    # must be a descendant of the PECO root and its observation must carry a matching
    # perturbation type (chemical, diet, temperature or environmental), never "no perturbations".
    def validate_plant_condition_terms(errors, valid_checks, id_values, perturb_present:)
      check_field = "#{CHECK_PREFIX}.plant_condition_terms"
      prefixes = Rules.organism_plant_experimental_condition_prefixes
      plant_term = ->(term) { Rules.ontology_term_matches_prefixes?(term, prefixes) }
      peco_terms = id_values.flat_map { |value| split_multi(value).select(&plant_term) }.uniq

      if peco_terms.empty?
        valid_checks << skip_check(check_field, "No #{prefixes.join('/')} terms in #{@rules[:id_field]}")
        return
      end

      organism = TissueOntologyValidation.organism_from(@field_values, @format)
      issues = []

      unless Rules.plant_organism?(organism)
        issues << "#{prefixes.join('/')} terms are only allowed for Viridiplantae (#{Rules.organism_plant_clade}) " \
                  "and its descendants; organism is #{organism.presence || 'not set'} (found: #{peco_terms.first(3).join(', ')})"
      end

      root = Rules.organism_plant_experimental_condition_root
      if root
        resolver = OntologyLineageResolver.new
        outside = peco_terms.select { |term| resolver.exists?(term) && !resolver.descendant_of?(term, root) }
        issues << "#{outside.first(3).join(', ')}: must be under #{root}" if outside.any?
      end

      if perturb_present
        plant_types = Rules.organism_plant_perturbation_types
        lacks_plant_type = lambda do |value|
          types = split_multi(value.to_s)
          types.empty? || types.include?(@no_perturbations) || !types.intersect?(plant_types)
        end
        rows = condition_rows(@rules[:perturbation_types_field])
        bad = if rows
                # Per cell: the perturbation_types of each cell carrying a PECO term.
                rows.select { |row| split_multi(row[@rules[:id_field]].to_s).any?(&plant_term) }
                    .map { |row| row[@rules[:perturbation_types_field]].to_s }
                    .select(&lacks_plant_type).uniq
              else
                # No per-cell pairing (older extract): fail only when no value could match.
                values = values_for_obs(@rules[:perturbation_types_field])
                values.all?(&lacks_plant_type) ? values.uniq : []
              end
        if bad.any?
          issues << "#{@rules[:perturbation_types_field]} MUST include one of #{plant_types.join(', ')} (never " \
                    "\"#{@no_perturbations}\") when #{@rules[:id_field]} contains a #{prefixes.join('/')} term " \
                    "(found: #{bad.first(3).map(&:inspect).join(', ')})"
        end
      end

      if issues.any?
        record_failure(errors, valid_checks, check_field:, message: issues.join('; '))
      else
        valid_checks << {
          field: check_field,
          status: 'passed',
          message: "#{prefixes.join('/')} experimental condition terms are valid for this plant dataset"
        }
      end
    end

    def validate_perturbation_type_values(errors, valid_checks)
      check_field = "#{CHECK_PREFIX}.perturbation_type_values"
      values = values_for_obs(@rules[:perturbation_types_field])
      allowed = @perturbation_types + [@no_perturbations]
      invalid = []

      values.each do |value|
        if value == @no_perturbations
          next
        end

        types = split_multi(value)
        if types != types.sort.uniq || types.any? { |entry| !@perturbation_types.include?(entry) }
          invalid << value
        end
      end

      if invalid.any?
        sample = invalid.first(3).join('; ')
        message = "#{@rules[:perturbation_types_field]} must be \"#{@no_perturbations}\" or a sorted unique set of: #{@perturbation_types.join(', ')} (invalid: #{sample})"
        record_failure(errors, valid_checks, check_field:, message:)
      else
        valid_checks << {
          field: check_field,
          status: 'passed',
          message: "#{@rules[:perturbation_types_field]} values are valid"
        }
      end
    end

    # Per-cell (condition id, label, perturbation_types) tuples, or nil when the extract has
    # no combinations or the group lacks the needed column.
    def condition_rows(other_field)
      ObsCombinations.rows_with(@field_values, 'experimental_condition', @rules[:id_field], other_field)
    end

    def column_names_for(layer)
      raw = @field_values[Rules.metadata_column_list_key(layer)] ||
            @field_values[Rules.metadata_column_list_key(layer).to_sym]
      Array(raw).map(&:to_s).reject(&:blank?)
    end

    def values_for_obs(field_name)
      path = obs_path(field_name)
      Array(@field_values[path] || @field_values[path.to_sym]).map(&:to_s).map(&:strip).reject(&:blank?)
    end

    def obs_path(field_name)
      Rules.field_path(@format, :obs, field_name)
    end

    def split_multi(value)
      value.split(@delimiter).map(&:strip).reject(&:blank?)
    end

    def skip_check(field, message)
      { field: field, status: 'skipped', message: message }
    end

    def record_failure(errors, valid_checks, check_field:, message:)
      errors << { field: check_field, message: message }
      valid_checks << { field: check_field, status: 'failed', message: message }
    end
  end
end
