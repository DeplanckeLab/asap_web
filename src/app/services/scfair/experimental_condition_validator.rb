# frozen_string_literal: true

module Scfair
  # Validates scFAIR experimental_condition_* and perturbation_types obs fields. CHEBI, EFO and PECO terms are
  # checked against the releases loaded in ASAP (ChEBI from chebi_lite.obo): a term missing from its loaded
  # ontology is an error. What ASAP cannot verify for lack of data (terms of an ontology not loaded in ASAP at all;
  # UniProt accessions and names when rest.uniprot.org cannot be reached) is reported as a "not verified" warning
  # (maintainer decision 8); an error on the same check takes precedence. UniProt accessions are looked up at
  # rest.uniprot.org (UniprotAccessionLookup, round 3).
  class ExperimentalConditionValidator
    CHECK_PREFIX = 'obs.experimental_condition'
    EXAMPLE_LIMIT = 3

    # uniprot: a UniprotAccessionLookup (tests inject one that answers without the network).
    def initialize(field_values:, format:, uniprot: nil)
      @field_values = field_values || {}
      @uniprot = uniprot
      @format = format.to_s
      @rules = Rules.experimental_condition_rules
      @delimiter = @rules[:delimiter]
      @na_value = @rules[:na_value]
      @no_perturbations = @rules[:no_perturbations_value]
      @perturbation_types = Rules.enum_field_values('perturbation_types')
      @term_rules = Rules.experimental_condition_term_rules
      @resolver = OntologyLineageResolver.new
      @term_family_cache = {}
      @unverified_terms = Hash.new { |hash, key| hash[key] = [] }
      @unverified_names = []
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
        validate_genetic_type_source(errors, valid_checks, genetic_present:)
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
    # antibodies), EFO diet (EFO:0002755 or descendant, or EFO:0002756 fasting) or temperature
    # (EFO:0001702), plus PECO for plants (validate_plant_condition_terms). "No other values MUST
    # be present."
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
        message = "#{@rules[:id_field]} uses allowed condition terms (CHEBI, UniProt, EFO diet/temperature, PECO for plants)"
        notes = unverified_term_notes
        if notes.any?
          record_warning(valid_checks, check_field:, message: "#{message}; not verified: #{notes.join('; ')}")
        else
          valid_checks << { field: check_field, status: 'passed', message: message }
        end
      end
    end

    UNVERIFIED_TERM_REASONS = {
      chemical: 'ChEBI not loaded in ASAP, CHEBI terms checked for format and excluded terms only',
      chemical_lineage: 'ChEBI is_a lineage not computed in ASAP (rake extract_ids_from_ontologies), descent from ' \
                        '%<root>s not checked',
      protein: 'UniProt accessions checked for format only (rest.uniprot.org could not be reached)',
      efo: 'EFO not loaded in ASAP, EFO terms other than the diet and temperature terms named by the schema not checked'
    }.freeze

    def unverified_term_notes
      UNVERIFIED_TERM_REASONS.filter_map do |family, reason|
        reason = format(reason, root: @term_rules[:chemical_root]) if family == :chemical_lineage
        terms = @unverified_terms[family].uniq
        next if terms.empty?

        "#{reason}: #{example_list(terms)}"
      end
    end

    def example_list(values)
      shown = values.first(EXAMPLE_LIMIT).join(', ')
      values.size > EXAMPLE_LIMIT ? "#{shown} and #{values.size - EXAMPLE_LIMIT} more" : shown
    end

    def condition_term_issue(term)
      case condition_term_family(term)
      when :chemical
        chemical_term_issue(term)
      when :protein
        accession = protein_accession(term)
        return "#{term}: not a UniProt accession" unless accession.match?(@term_rules[:uniprot_accession_pattern])

        uniprot_term_issue(term, uniprot_entry(accession))
      when :diet, :temperature, :plant
        nil
      when :efo_other
        # Not an active term of the EFO loaded in ASAP: an error. EFO not loaded at all: whether it is a diet term
        # cannot be checked (not verified).
        unless @resolver.exists?(term)
          return missing_term_issue(term) if ontology_loaded?(term)

          @unverified_terms[:efo] << term
          return nil
        end

        diet_terms = @term_rules[:diet_terms].map { |diet_term| ", #{diet_term}" }.join
        "#{term}: EFO terms must be diet (#{@term_rules[:diet_root]} or a descendant#{diet_terms}) or temperature (#{@term_rules[:temperature_term]})"
      else
        "#{term}: not a CHEBI, UniProt, EFO diet/temperature or PECO term"
      end
    end

    # schema.md experimental_condition_ontology_term_id: a chemical perturbation is "one or more descendants of
    # CHEBI:24431 for chemical entity" (strict: CHEBI:24431 is excluded), never one of the excluded terms nor under
    # CHEBI:36342 or CHEBI:50906 ("and its descendants"). With ChEBI loaded in ASAP the term must be an active ChEBI
    # term: an unknown, obsolete or secondary ID is an error (missing_term_issue). Where ChEBI is not loaded (code
    # deployed before the data load), only the format and the excluded terms are checked, the rest is not verified
    # (maintainer decision 8).
    def chemical_term_issue(term)
      return "#{term} is a CHEBI term that MUST NOT be used" if @term_rules[:chemical_forbidden_exact].include?(term)

      unless @resolver.exists?(term)
        return missing_term_issue(term) if ontology_loaded?(term)

        @unverified_terms[:chemical] << term
        return nil
      end

      branch = @term_rules[:chemical_forbidden_branches].find { |root| @resolver.descendant_of?(term, root) }
      return "#{term} is under #{branch}, which MUST NOT be used" if branch

      root = @term_rules[:chemical_root]
      return nil if root.blank?

      case @resolver.descent(term, root)
      when :yes
        nil
      when :no
        root_name = condition_term_name(root)
        "#{term} is not a descendant of #{root}#{root_name ? " (#{root_name})" : ''}"
      else
        @unverified_terms[:chemical_lineage] << term
        nil
      end
    end

    # Names of the condition ontologies in messages (the tag otherwise).
    ONTOLOGY_NAMES = { 'CHEBI' => 'ChEBI' }.freeze

    # A CHEBI, EFO or PECO term whose ontology is loaded in ASAP but that is not one of its active terms (an error,
    # user decision of 11 Dec 2026): obsolete (named with its replacement, as for the other ontologies), a secondary
    # ID (an alt_id of the entry it was merged into, which is how ChEBI retires IDs), or unknown.
    def missing_term_issue(term)
      prefix = Rules.ontology_term_prefix(term).to_s
      name = ONTOLOGY_NAMES.fetch(prefix, prefix)
      ontology = condition_ontology(prefix)
      obsolete = CellOntologyTerm.original.where(identifier: term, obsolete: true)
      obsolete = obsolete.where(cell_ontology_id: ontology.id) if ontology
      if obsolete.exists?
        successor = CellOntologyTerm.successor_identifier(term)
        return "#{term} is an obsolete #{name} term#{successor.present? ? " (replaced by #{successor})" : ''}"
      end

      primary = primary_identifier(term, ontology)
      return "#{term} is a secondary #{name} ID, merged into #{primary} (use #{primary})" if primary

      release = ontology&.latest_version.presence
      article = name.match?(/\A[AEIOU]/i) ? 'an' : 'a'
      "#{term} is not #{article} #{name} term#{release ? " (#{name} release #{release} loaded in ASAP)" : ''}"
    end

    # True when ASAP holds terms of the ontology of term (cell_ontologies tag = its prefix, with terms).
    def ontology_loaded?(term)
      @resolver.ontology_loaded_for?(term)
    end

    # The active cell_ontologies row of prefix (CHEBI, EFO, PECO), or nil.
    def condition_ontology(prefix)
      @condition_ontologies ||= {}
      return @condition_ontologies[prefix] if @condition_ontologies.key?(prefix)

      active = CellOntology.where(obsolete: false)
      @condition_ontologies[prefix] = active.find_by(tag: prefix) || active.where('LOWER(tag) = ?', prefix.downcase).first
    end

    # The entry a secondary ID was merged into. The terms of the dataset missing from that ontology are looked up
    # in one query per ontology on first use.
    def primary_identifier(term, ontology)
      return nil unless ontology

      @primary_by_secondary ||= {}
      @primary_by_secondary[ontology.id] ||= begin
        prefix = Rules.ontology_term_prefix(term)
        missing = values_for_obs(@rules[:id_field]).flat_map { |value| split_multi(value) }.uniq
                                                   .select { |id| Rules.ontology_term_prefix(id) == prefix }
                                                   .reject { |id| @resolver.exists?(id) }
        CellOntologyTerm.primary_identifiers_by_alt_identifier(missing, cell_ontology_id: ontology.id)
      end
      @primary_by_secondary[ontology.id][term]
    end

    # schema.md experimental_condition_ontology_term_id: "uniprot:" + a UniProtKB accession (round 3: verified at
    # rest.uniprot.org). An unknown or inactive accession is an error; a merged one names the entry it now belongs to.
    def uniprot_term_issue(term, entry)
      case entry&.status
      when :active
        nil
      when nil, :unavailable
        @unverified_terms[:protein] << term
        nil
      when :unknown
        "#{term}: no UniProtKB entry has this accession"
      when :secondary
        primary = entry.primary_accessions.join(', ')
        "#{term}: a secondary accession, merged into UniProtKB #{primary} (use #{term.sub(/:.*\z/, ":#{entry.primary_accessions.first}")})"
      when :demerged
        "#{term}: an inactive UniProtKB accession, demerged into #{entry.primary_accessions.join(', ')}"
      when :deleted
        "#{term}: an inactive (deleted) UniProtKB accession#{entry.reason.present? ? " (#{entry.reason})" : ''}"
      else
        "#{term}: an inactive UniProtKB accession"
      end
    end

    def protein_accession(term)
      term.to_s.split(':', 2).last.to_s
    end

    # The UniprotAccessionLookup entry of accession. Every well-formed accession of the dataset is looked up in one
    # batch on first use.
    def uniprot_entry(accession)
      @uniprot_entries ||= begin
        pattern = @term_rules[:uniprot_accession_pattern]
        accessions = values_for_obs(@rules[:id_field]).flat_map { |value| split_multi(value) }
                                                      .select { |term| condition_term_family(term) == :protein }
                                                      .map { |term| protein_accession(term) }
                                                      .select { |acc| acc.match?(pattern) }
        accessions.empty? ? {} : (@uniprot ||= UniprotAccessionLookup.new).lookup(accessions)
      end
      @uniprot_entries[accession] || (@uniprot ||= UniprotAccessionLookup.new).lookup([accession])[accession]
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
          diet = term == @term_rules[:diet_root] || @term_rules[:diet_terms].include?(term) ||
                 @resolver.descendant_of?(term, @term_rules[:diet_root])
          diet ? :diet : :efo_other
        elsif Rules.ontology_term_matches_prefixes?(term, Rules.organism_plant_experimental_condition_prefixes)
          :plant
        else
          :other
        end
      end
    end

    # schema.md perturbation_types: the set of types present in the observation, derived from its
    # condition terms (CHEBI -> chemical, EFO diet or fasting -> diet, UniProt -> protein,
    # EFO:0001702 -> temperature). "genetic" comes from genetic_perturbation_id (required by the
    # perturb extension check, forbidden elsewhere by validate_genetic_type_source) and PECO terms
    # from validate_plant_condition_terms; both are allowed here, not required.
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
    # schema.md experimental_condition: "anti-uniprot:" terms (antibodies) have names prefixed "anti-".
    ANTIBODY_PREFIX = 'anti-'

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
      # The type of an EFO term missing from ASAP cannot be derived: it may be a diet term. The terms check reports
      # it (an error when EFO is loaded, not verified otherwise), so "diet" is not reported a second time here.
      allowed_extra << TYPE_BY_FAMILY[:diet] if terms.any? { |term| efo_term_missing?(term) }
      missing = required - types
      extra = types - required - allowed_extra
      return nil if missing.empty? && extra.empty?

      parts = []
      parts << "missing #{missing.join(', ')}" if missing.any?
      parts << "unexpected #{extra.join(', ')}" if extra.any?
      "#{id_value} with #{types_value.inspect} (#{parts.join('; ')})"
    end

    def efo_term_missing?(term)
      condition_term_family(term) == :efo_other && !@resolver.exists?(term)
    end

    # Older extracts (no per-cell pairing): every required type must appear in some value.
    def dataset_perturbation_type_issues(id_values)
      present = values_for_obs(@rules[:perturbation_types_field]).flat_map { |value| split_multi(value) }.uniq
      required = required_types(id_values.reject { |value| value == @na_value }.flat_map { |value| split_multi(value) })
      missing = required - present
      missing.empty? ? [] : ["no observation lists #{missing.join(', ')}"]
    end

    # schema.md experimental_condition: "na" when the ID is "na"; otherwise one human-readable name
    # per term in the same order, the name of an antibody prefixed with "anti-". Per observation
    # (extract combinations): the "na" pairing, the number of names, the "anti-" prefix of
    # anti-uniprot terms, the UniProtKB entry name (uniProtkbId, e.g. IL4_HUMAN) of uniprot terms
    # (round 3), and the name of each term found in the ASAP ontology database (ChEBI, EFO, PECO). The
    # name of a term missing from its loaded ontology is not compared (the terms checks report the term).
    def validate_label_values(errors, valid_checks, label_present:)
      return unless label_present

      check_field = "#{CHECK_PREFIX}.label_values"
      mismatches = []
      label_issues = []
      rows = condition_rows(@rules[:label_field])
      if rows
        rows.each do |row|
          id_value = row[@rules[:id_field]]
          label_value = row[@rules[:label_field]]
          if id_value == @na_value
            mismatches << "id=#{id_value} label=#{label_value.inspect}" if label_value != @na_value
          elsif id_value.present?
            label_issues.concat(condition_label_issues(id_value, label_value.to_s))
          end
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
      label_issues.uniq!

      if mismatches.any? || label_issues.any?
        messages = []
        if mismatches.any?
          sample = mismatches.first(3).join('; ')
          messages << "#{@rules[:label_field]} MUST be \"#{@na_value}\" when #{@rules[:id_field]} is \"#{@na_value}\" (found: #{sample})"
        end
        if label_issues.any?
          sample = label_issues.first(3).join('; ')
          more = label_issues.size > 3 ? " (and #{label_issues.size - 3} more)" : ''
          messages << "#{@rules[:label_field]} MUST hold the name of each #{@rules[:id_field]} term in the same order: #{sample}#{more}"
        end
        record_failure(errors, valid_checks, check_field:, message: messages.join('; '))
      elsif @unverified_names.any?
        record_warning(valid_checks, check_field:,
                       message: "#{@rules[:label_field]} matches \"#{@na_value}\" where required; names not verified " \
                                "(ontology not loaded in ASAP, or rest.uniprot.org not reachable): " \
                                "#{example_list(@unverified_names.uniq)}")
      else
        valid_checks << {
          field: check_field,
          status: 'passed',
          message: "#{@rules[:label_field]} matches \"#{@na_value}\" where required"
        }
      end
    end

    def condition_label_issues(id_value, label_value)
      terms = split_multi(id_value)
      labels = split_multi(label_value)
      if labels.size != terms.size
        return ["#{id_value.inspect} has #{terms.size} #{'term'.pluralize(terms.size)} but #{label_value.inspect} has #{labels.size} #{'name'.pluralize(labels.size)}"]
      end

      terms.zip(labels).filter_map do |term, label|
        next "#{term}: a name is required, got #{label.inspect}" if label == @na_value

        antibody = term.start_with?(ANTIBODY_PREFIX)
        if antibody && !label.start_with?(ANTIBODY_PREFIX)
          next "#{term}: the antibody name MUST start with \"#{ANTIBODY_PREFIX}\" (got #{label.inspect})"
        end
        next uniprot_label_issue(term, label, antibody) if condition_term_family(term) == :protein

        expected = condition_term_name(term)
        if expected.nil?
          # Ontology loaded: the term is missing (reported by the terms checks) or has no name to compare.
          next if ontology_loaded?(term)

          @unverified_names << term
          next
        end
        next if expected == label

        "#{term}: expected #{expected.inspect}, got #{label.inspect}"
      end
    end

    # Round 3, decision 5: the name of a uniprot term is its UniProtKB entry name (uniProtkbId, e.g. "IL4_HUMAN"),
    # prefixed with "anti-" for an antibody. Not compared when the accession is malformed, unknown or inactive (the
    # terms check reports it); not verified when rest.uniprot.org cannot be reached.
    def uniprot_label_issue(term, label, antibody)
      accession = protein_accession(term)
      return nil unless accession.match?(@term_rules[:uniprot_accession_pattern])

      entry = uniprot_entry(accession)
      if entry.nil? || entry.unavailable?
        @unverified_names << term
        return nil
      end
      return nil unless entry.active?

      expected = "#{antibody ? ANTIBODY_PREFIX : ''}#{entry.entry_name}"
      return nil if label == expected

      "#{term}: expected the UniProtKB entry name #{expected.inspect}, got #{label.inspect}"
    end

    # Name of term in the ASAP ontology database (stripped, as the label pair checks compare it), or nil when the
    # term is not loaded or has no name.
    def condition_term_name(term)
      @term_name_cache ||= {}
      return @term_name_cache[term] if @term_name_cache.key?(term)

      @term_name_cache[term] = CellOntologyTerm.active_original_by_identifier(term)&.name.to_s.strip.presence
    end

    # schema.md perturbation_types: "genetic" is added when genetic_perturbation_id is present and
    # not "na"; it therefore MUST NOT appear on an observation whose genetic_perturbation_id is "na",
    # nor anywhere when the column is absent. (The perturb extension check requires it on the other
    # observations.)
    def validate_genetic_type_source(errors, valid_checks, genetic_present:)
      check_field = "#{CHECK_PREFIX}.genetic_type"
      genetic_field = @rules[:genetic_perturbation_id_field]
      types_field = @rules[:perturbation_types_field]
      has_genetic = ->(value) { split_multi(value.to_s).include?(GENETIC_TYPE) }

      issues = if !genetic_present
                 bad = values_for_obs(types_field).select(&has_genetic)
                 bad.any? ? ["#{genetic_field} is absent but #{types_field} contains \"#{GENETIC_TYPE}\" (found: #{bad.first(3).map(&:inspect).join(', ')})"] : []
               else
                 rows = ObsCombinations.rows_with(@field_values, 'genetic_perturbation', genetic_field, types_field)
                 unless rows
                   valid_checks << skip_check(check_field, "Per-observation #{genetic_field}/#{types_field} pairing not available in the extract")
                   return
                 end

                 bad = rows.select { |row| row[genetic_field].to_s == @na_value && has_genetic.call(row[types_field]) }
                 bad.map { |row| row[types_field].to_s }.uniq.first(3).map do |types|
                   "#{genetic_field}=\"#{@na_value}\" with #{types.inspect}"
                 end
               end

      if issues.any?
        message = "#{types_field} MUST NOT contain \"#{GENETIC_TYPE}\" unless the observation's #{genetic_field} is present and not \"#{@na_value}\": #{issues.join('; ')}"
        record_failure(errors, valid_checks, check_field:, message:)
      else
        valid_checks << {
          field: check_field,
          status: 'passed',
          message: "#{types_field} contains \"#{GENETIC_TYPE}\" only for genetically perturbed observations"
        }
      end
    end

    # scFAIR Appendix B: PECO (plant experimental conditions) is Viridiplantae-only. A PECO term
    # must be a descendant of the PECO root and its observation must carry a matching
    # perturbation type (chemical, diet, temperature or environmental), never "no perturbations".
    # A PECO term missing from the PECO loaded in ASAP is an error (missing_term_issue); with PECO not
    # loaded at all, existence and descent are not verified (maintainer decision 8).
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

      missing = peco_terms.reject { |term| @resolver.exists?(term) }
      unknown, not_loaded = missing.partition { |term| ontology_loaded?(term) }
      if unknown.any?
        more = unknown.size > EXAMPLE_LIMIT ? " (and #{unknown.size - EXAMPLE_LIMIT} more)" : ''
        issues << "#{unknown.first(EXAMPLE_LIMIT).map { |term| missing_term_issue(term) }.join('; ')}#{more}"
      end

      root = Rules.organism_plant_experimental_condition_root
      if root
        outside = (peco_terms - missing).reject { |term| @resolver.descendant_of?(term, root) }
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

      message = "#{prefixes.join('/')} experimental condition terms are valid for this plant dataset"
      if issues.any?
        record_failure(errors, valid_checks, check_field:, message: issues.join('; '))
      elsif not_loaded.any?
        checked = ['existence', (root ? "descent from #{root}" : nil)].compact.join(' and ')
        record_warning(valid_checks, check_field:,
                       message: "#{message}; not verified (#{prefixes.join('/')} not loaded in ASAP, #{checked} " \
                                "not checked): #{example_list(not_loaded)}")
      else
        valid_checks << { field: check_field, status: 'passed', message: message }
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

    # A rule ASAP cannot verify for lack of data (the compliance report promotes it to a warning).
    def record_warning(valid_checks, check_field:, message:)
      valid_checks << { field: check_field, status: 'warning', message: message }
    end
  end
end
