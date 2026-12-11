# frozen_string_literal: true

module Scfair
  # Checks that an obs label column matches the names of the ontology terms in its paired *_ontology_term_id
  # column. An ID that is not in ASAP's ontology tables at all (ontology not loaded, or a term newer than the
  # loaded release) leaves its label not verified: a warning (maintainer decision 8). Whether the ID itself is a
  # valid term is reported by the ontology checks.
  class LabelIdPairValidator
    def initialize(field_values:, format:, id_field:, label_field:, check_field:, allowed_special_values: [])
      @field_values = field_values || {}
      @format = format.to_s
      @id_field = id_field.to_s
      @label_field = label_field.to_s
      @check_field = check_field.to_s
      @allowed_special_values = Array(allowed_special_values).map(&:to_s).freeze
      @unverified_ids = []
    end

    def call
      id_path = path_for(@id_field)
      label_path = path_for(@label_field)
      id_present = @field_values.key?(id_path)

      unless id_present
        return result(
          status: 'skipped',
          message: Rules.label_pair_skip_message(@id_field, format: @format),
          errors: []
        )
      end

      pairs_key = "#{id_path}#label_pairs"
      pair_entries = Array(@field_values[pairs_key]).map(&:to_s).map(&:strip).reject(&:blank?)
      return validate_extracted_pairs(pair_entries) if pair_entries.any?

      unless @field_values.key?(label_path)
        message = Rules.label_pair_missing_label_message(@id_field, @label_field, format: @format)
        return result(status: 'failed', message: message, errors: [{ field: @check_field, message: message }])
      end

      id_values = split_values(@field_values[id_path])
      labels = split_values(@field_values[label_path])
      if labels.empty?
        message = Rules.label_pair_missing_label_message(@id_field, @label_field, format: @format)
        return result(status: 'failed', message: message, errors: [{ field: @check_field, message: message }])
      end

      if labels.size != id_values.size
        message = Rules.label_pair_count_mismatch_message(@id_field, @label_field, format: @format)
        return result(status: 'failed', message: message, errors: [{ field: @check_field, message: message }])
      end

      id_values.each_with_index do |identifier, idx|
        pair_error = validate_label_for_identifier(identifier, labels[idx].to_s)
        return pair_error if pair_error
      end

      pass_or_not_verified
    end

    private

    def path_for(field_name)
      Rules.field_path(@format, layer_for(field_name), field_name)
    end

    def layer_for(field_name)
      field_name == 'organism_ontology_term_id' ? :uns : :obs
    end

    def split_values(raw)
      Array(raw).flat_map { |v| v.to_s.split(' || ') }.map(&:strip).reject(&:blank?)
    end

    def validate_extracted_pairs(pair_entries)
      pair_entries.each do |entry|
        pairs = Rules.label_pair_token_pairs(entry)
        if pairs.nil?
          message = Rules.label_pair_count_mismatch_message(@id_field, @label_field, format: @format)
          return result(status: 'failed', message: message, errors: [{ field: @check_field, message: message }])
        end

        pairs.each do |id_val, label_val|
          next if id_val.blank?

          pair_error = validate_label_for_identifier(id_val, label_val.to_s)
          return pair_error if pair_error
        end
      end

      pass_or_not_verified
    end

    # Passed, or a warning when some labels could not be compared (IDs not in ASAP's ontology tables).
    def pass_or_not_verified
      if @unverified_ids.empty?
        return result(
          status: 'passed',
          message: Rules.label_pair_pass_message(@id_field, @label_field, format: @format),
          errors: []
        )
      end

      ids = @unverified_ids.uniq
      shown = ids.first(3).join(', ')
      shown += " and #{ids.size - 3} more" if ids.size > 3
      result(
        status: 'warning',
        message: Rules.label_pair_message(:warning_not_verified, **label_pair_paths, ids: shown),
        errors: []
      )
    end

    def label_pair_paths
      { id_path: path_for(@id_field), label_path: path_for(@label_field) }
    end

    def validate_label_for_identifier(identifier, label)
      if special_value?(identifier)
        return nil if label == identifier

        message = Rules.label_pair_special_mismatch_message(identifier, label)
        return result(status: 'failed', message: message, errors: [{ field: @check_field, message: message }])
      end

      term = CellOntologyTerm.active_original_by_identifier(identifier)
      # strip: Cellosaurus names loaded before the load_ontologies fix carry a leading space.
      return nil if term && term.name.to_s.strip == label

      if term.nil?
        successor = CellOntologyTerm.active_original_or_successor(identifier)
        if successor
          message = "ID/label mismatch for obsolete #{identifier}: replace with #{successor.identifier} ('#{successor.name.to_s.strip}'), got '#{label}'"
          return result(status: 'failed', message: message, errors: [{ field: @check_field, message: message }])
        end

        # Not in ASAP's ontology tables at all: the label cannot be compared.
        unless CellOntologyTerm.original.exists?(identifier: identifier.to_s)
          @unverified_ids << identifier.to_s
          return nil
        end
      end

      expected = term&.name.to_s.strip.presence || 'n/a'
      message = Rules.label_pair_mismatch_message(identifier, expected, label)
      result(status: 'failed', message: message, errors: [{ field: @check_field, message: message }])
    end

    # The tissue of primary cell culture cells may be "unknown" (labelled "unknown"); whether
    # "unknown" is allowed for the cells carrying it is checked by the format and semantic checks.
    def special_value?(value)
      @allowed_special_values.include?(value.to_s) ||
        (TissueOntologyValidation.field?(@id_field) && TissueOntologyValidation.primary_cell_culture_special_values.include?(value.to_s))
    end

    def result(status:, message:, errors:)
      {
        errors: errors,
        check: {
          field: @check_field,
          status: status,
          message: message
        }
      }
    end
  end
end
