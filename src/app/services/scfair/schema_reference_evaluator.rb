# frozen_string_literal: true

module Scfair
  # uns/attrs schema_reference. schema.md: "This MUST be a valid schema URL e.g. the current one": any
  # published scFAIR schema URL passes (rules.yaml schema.published_references); an unknown or malformed
  # value (e.g. the CELLxGENE schema URL) is a warning, not an error, like schema_version: the URL alone
  # does not make the content non-compliant, the other checks judge that.
  class SchemaReferenceEvaluator
    def self.call(file_reference:, reference_url:, format:, accepted_urls: nil)
      new(file_reference: file_reference, reference_url: reference_url, format: format, accepted_urls: accepted_urls).call
    end

    def initialize(file_reference:, reference_url:, format:, accepted_urls: nil)
      @file_reference = file_reference.to_s.strip
      @reference_url = reference_url.to_s.strip
      @format = format.to_s
      @field = Rules.field_path(@format, :uns, 'schema_reference')
      accepted = accepted_urls.nil? ? Rules.schema_hash[:published_references] : accepted_urls
      @accepted_urls = (Array(accepted).map { |url| normalize_url(url) } | [normalize_url(@reference_url)]).reject(&:empty?)
    end

    def call
      return empty_result if @file_reference.blank?
      return empty_result if @accepted_urls.empty?

      if @accepted_urls.include?(normalize_url(@file_reference))
        message = if normalize_url(@file_reference) == normalize_url(@reference_url)
                    "schema_reference is the current scFAIR schema URL (#{@reference_url})"
                  else
                    "schema_reference #{@file_reference.inspect} is a published scFAIR schema URL (current: #{@reference_url})"
                  end
        return {
          errors: [],
          warnings: [],
          valid_checks: [{ field: @field, status: 'passed', message: message }]
        }
      end

      message = "schema_reference #{@file_reference.inspect} is not a published scFAIR schema URL " \
                "(current: #{@reference_url.inspect})"
      {
        errors: [],
        warnings: [{ field: @field, message: message }],
        valid_checks: [{ field: @field, status: 'warning', message: message }]
      }
    end

    private

    def normalize_url(url)
      url.to_s.strip.chomp('/')
    end

    def empty_result
      { errors: [], warnings: [], valid_checks: [] }
    end
  end
end
