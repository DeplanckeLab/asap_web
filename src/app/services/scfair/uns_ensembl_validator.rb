# frozen_string_literal: true

module Scfair
  # Validates uns Ensembl metadata: ensembl_release (required: a positive release number, stored as an int or as
  # its digits in a str such as "115", or the genebuild date "YYYY_MM" of a species only on the new Ensembl
  # platform, a str), ensembl_database (enum,
  # optional since scFAIR removed it from schema.md; checked only when present), and ensembl_assembly
  # (required non-empty string; the GCA/GCF assembly accession with its version when ensembl_release is
  # a genebuild date).
  #
  # Each attribute is reported once under uns.ensembl using stable check ids
  # (uns.ensembl.release, uns.ensembl.database, uns.ensembl.assembly).
  class UnsEnsemblValidator
    CHECK_PREFIX = 'uns.ensembl'
    # schema.md ensembl_release: "the genebuild date of the annotation as a str in the format "YYYY_MM""
    GENEBUILD_DATE = /\A\d{4}_(0[1-9]|1[0-2])\z/
    # schema.md ensembl_assembly: "the GCA or GCF assembly accession, with its version" (e.g. GCA_000001405.29)
    ASSEMBLY_ACCESSION = /\AGC[AF]_\d{9}\.\d+\z/
    VALUE_CHECK_SUFFIXES = {
      'ensembl_release' => 'release',
      'ensembl_database' => 'database',
      'ensembl_assembly' => 'assembly'
    }.freeze

    def self.genebuild_date?(value)
      value.to_s.strip.match?(GENEBUILD_DATE)
    end

    # A numbered Ensembl release written as digits (e.g. "115").
    def self.release_number?(value)
      value.to_s.strip.match?(/\A\d+\z/)
    end

    def self.assembly_accession?(value)
      value.to_s.strip.match?(ASSEMBLY_ACCESSION)
    end

    def initialize(field_values:, format:)
      @field_values = field_values || {}
      @format = format.to_s
      @allowed_databases = Rules.ensembl_database_values
    end

    def call
      errors = []
      valid_checks = []

      validate_release(errors, valid_checks)
      validate_database(errors, valid_checks)
      validate_assembly(errors, valid_checks)

      { errors: errors, valid_checks: valid_checks }
    end

    private

    def validate_release(errors, valid_checks)
      metadata_name = 'ensembl_release'
      field = uns_path(metadata_name)
      value_check = value_check_id(metadata_name)
      raw = first_value(field)

      if raw.blank?
        record_presence_failure(errors, valid_checks, value_check:, metadata_path: field)
        return
      end

      # A value matching "YYYY_MM" can only have been stored as a str.
      if self.class.genebuild_date?(raw)
        record_pass(valid_checks, value_check:, message: "ensembl_release is a genebuild date of the new Ensembl platform (#{raw})")
        return
      end

      # A numbered release is accepted as an int or as its digits in a str ("115"); the value is the same either way.
      unless self.class.release_number?(raw)
        message = 'ensembl_release must be an Ensembl release number (an int, or its digits as a str such as "115"), ' \
                  "or a genebuild date \"YYYY_MM\" for a species only on the new Ensembl platform (found #{raw.inspect})"
        record_value_failure(errors, valid_checks, value_check:, message:)
        return
      end

      release = raw.to_i
      if release <= 0
        message = "ensembl_release must be a positive integer (found #{release})"
        record_value_failure(errors, valid_checks, value_check:, message:)
        return
      end

      record_pass(valid_checks, value_check:, message: "ensembl_release is a valid integer (#{release})")
    end

    def validate_database(errors, valid_checks)
      metadata_name = 'ensembl_database'
      field = uns_path(metadata_name)
      value_check = value_check_id(metadata_name)
      raw = first_value(field)

      if raw.blank?
        valid_checks << check_entry(
          value_check:,
          status: 'skipped',
          message: 'ensembl_database not set (optional; no longer part of the scFAIR schema)'
        )
        return
      end

      unless @allowed_databases.include?(raw)
        message = "ensembl_database must be one of: #{@allowed_databases.join(', ')} (found #{raw.inspect})"
        record_value_failure(errors, valid_checks, value_check:, message:)
        return
      end

      record_pass(valid_checks, value_check:, message: "ensembl_database is valid (#{raw})")
    end

    def validate_assembly(errors, valid_checks)
      metadata_name = 'ensembl_assembly'
      field = uns_path(metadata_name)
      value_check = value_check_id(metadata_name)
      raw = first_value(field)

      if raw.blank?
        record_presence_failure(errors, valid_checks, value_check:, metadata_path: field)
        return
      end

      release = first_value(uns_path('ensembl_release'))
      if self.class.genebuild_date?(release) && !self.class.assembly_accession?(raw)
        message = "ensembl_assembly must be the GCA or GCF assembly accession with its version (e.g. GCA_000001405.29) " \
                  "when ensembl_release is a genebuild date (found #{raw.inspect} with ensembl_release #{release.inspect})"
        record_value_failure(errors, valid_checks, value_check:, message:)
        return
      end

      record_pass(valid_checks, value_check:, message: "ensembl_assembly is present (#{raw})")
    end

    def uns_path(name)
      Rules.field_path(@format, :uns, name)
    end

    def value_check_id(metadata_name)
      "#{CHECK_PREFIX}.#{VALUE_CHECK_SUFFIXES.fetch(metadata_name)}"
    end

    def first_value(field)
      Array(@field_values[field] || @field_values[field.to_sym]).first.to_s.strip
    end

    def record_presence_failure(errors, valid_checks, value_check:, metadata_path:)
      message = Rules.check_message(
        'uns.required_presence',
        'missing',
        format: @format,
        field: metadata_path,
        path: metadata_path
      )
      errors << { field: metadata_path, message: message }
      valid_checks << { field: metadata_path, status: 'failed', code: 'missing', message: message }
    end

    def record_value_failure(errors, valid_checks, value_check:, message:)
      entry = check_entry(value_check:, status: 'failed', message: message)
      errors << { field: value_check, message: message }
      valid_checks << entry
    end

    def record_pass(valid_checks, value_check:, message:)
      valid_checks << check_entry(value_check:, status: 'passed', message: message)
    end

    def check_entry(value_check:, status:, message:, code: nil)
      entry = {
        field: value_check,
        check_id: CHECK_PREFIX,
        status: status.to_s,
        message: message
      }
      entry[:code] = code.to_s if code.present?
      entry
    end
  end
end
