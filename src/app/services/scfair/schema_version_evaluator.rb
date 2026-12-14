# frozen_string_literal: true

module Scfair
  # uns/attrs schema_version. schema.md: "This MUST be a valid schema version e.g. the current one
  # "7.1.0+scfair1.0"": any published scFAIR version passes (rules.yaml schema.published_versions);
  # an unknown or malformed value (e.g. the CELLxGENE "7.1.0") is a warning, not an error: the version
  # label alone does not make the content non-compliant, the other checks judge that.
  class SchemaVersionEvaluator
    def self.call(file_version:, expected_identifier:, format:, accepted_identifiers: nil)
      new(
        file_version: file_version,
        expected_identifier: expected_identifier,
        format: format,
        accepted_identifiers: accepted_identifiers
      ).call
    end

    def initialize(file_version:, expected_identifier:, format:, accepted_identifiers: nil)
      @file_version = file_version.to_s.strip
      @expected_identifier = expected_identifier.to_s.strip
      @format = format.to_s
      @field = Rules.field_path(@format, :uns, 'schema_version')
      accepted = accepted_identifiers.nil? ? Rules.schema_hash[:published_versions] : accepted_identifiers
      @accepted_identifiers = (Array(accepted).map { |value| value.to_s.strip } | [@expected_identifier]).reject(&:empty?)
    end

    def call
      return empty_result if @file_version.blank?
      return empty_result if @accepted_identifiers.empty?

      if @accepted_identifiers.include?(@file_version)
        message = if @file_version == @expected_identifier
                    "schema_version is the current scFAIR schema version (#{@expected_identifier})"
                  else
                    "schema_version #{@file_version.inspect} is a published scFAIR schema version (current: #{@expected_identifier})"
                  end
        return {
          errors: [],
          warnings: [],
          valid_checks: [{ field: @field, status: 'passed', message: message }]
        }
      end

      message = "schema_version #{@file_version.inspect} is not a published scFAIR schema version " \
                "(accepted: #{@accepted_identifiers.map(&:inspect).join(', ')})"
      {
        errors: [],
        warnings: [{ field: @field, message: message }],
        valid_checks: [{ field: @field, status: 'warning', message: message }]
      }
    end

    private

    def empty_result
      { errors: [], warnings: [], valid_checks: [] }
    end
  end
end
