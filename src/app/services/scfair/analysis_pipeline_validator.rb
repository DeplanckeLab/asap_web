# frozen_string_literal: true

require 'json'
require 'time'
require 'uri'

module Scfair
  # Validates the analysis_pipeline JSON string (schema.md uns analysis_pipeline: "The JSON MUST follow the
  # standard defined in schema_analysis_json.md"). MUST rules give errors. The SHOULD / RECOMMENDED rules
  # that a program can check give warnings (maintainer decision, 2026-12-10): a Docker image or conda
  # environment for a step whose command is not null; unique step_label values; Semantic Versioning of a
  # non-null pipeline_version; the parameter type vocabulary; the RECOMMENDED fields (software_version,
  # parameters[*].type, inputs/outputs[*].location) and the conditional ones (docker_repo when a Docker
  # image was used, docker_image_url and docker_image_name when docker_repo is not null,
  # docker_image_digest when docker_image_name is not null, parameters / inputs / outputs when command is
  # not null, inputs/outputs[*].format when the type is "file"); the location of a "metadata_key" input or
  # output SHOULD be a Python-style accessor string such as obsm['X_pca'] (maintainer decision 12). A
  # RECOMMENDED field counts as missing when it is absent or null, except where the schema gives null a
  # meaning that meets the recommendation (software_version: "null if not applicable or unknown";
  # parameters: "null if not applicable").
  # Not checked: EDAM formats (free text is accepted), random_seed ("if the method involves any stochastic
  # component" cannot be decided), the most specific step_category, and the order of parameters within the
  # command.
  #
  # Vocabularies: rules.yaml analysis_json_rules; accepted schema_version values: schema.published_versions.
  # Returns { errors: [message, ...], warnings: [message, ...] }.
  class AnalysisPipelineValidator
    ISSUE_LIMIT = 10
    # Paths listed per RECOMMENDED-field warning before "and N more".
    PATH_EXAMPLES = 3
    # A Python-style accessor of an AnnData (or MuData) object, without an object name (as the schema examples:
    # "adata.obsm['X_pca']" gets the warning): an optional mod['rna']. prefix and raw. , a slot, then ['key']
    # subscripts, e.g. X, obs['leiden'], obsm['X_pca'], uns['neighbors']['params'], raw.X, mod['atac'].obsm['X_lsi'].
    ACCESSOR_KEY = %q{\[(?:'[^']*'|"[^"]*")\]}
    PYTHON_ACCESSOR = /\A(?:mod#{ACCESSOR_KEY}\.)?(?:raw\.)?(?:X|obs|var|obsm|obsp|varm|varp|uns|layers|obs_names|var_names)(?:#{ACCESSOR_KEY})*\z/
    # https://semver.org/ (2.0.0), the suggested regular expression.
    SEMVER = /\A(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?(?:\+([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?\z/
    BOM = "﻿"
    # schema_analysis_json.md Dates: "YYYY-MM-DDTHH:MM:SSZ (UTC preferred) or with an explicit timezone offset".
    ISO8601_DATE_TIME = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})\z/
    RESERVED_PREFIX = '__'

    # field => [allowed JSON types, required]
    TOP_LEVEL_FIELDS = {
      'schema_version' => [%i[string], true],
      'pipeline_name' => [%i[string], true],
      'pipeline_version' => [%i[string null], true],
      'pipeline_description' => [%i[string], false],
      'pipeline_url' => [%i[string], false],
      'creation_date' => [%i[string], false],
      'steps' => [%i[array], true]
    }.freeze
    STEP_FIELDS = {
      'step_label' => [%i[string], true],
      'step_description' => [%i[string], false],
      'step_category' => [%i[string], true],
      'method' => [%i[string], true],
      'command' => [%i[string null], true],
      'software_version' => [%i[string null], false],
      'programming_language' => [%i[string null], false],
      'programming_language_version' => [%i[string null], false],
      'docker_repo' => [%i[string null], false],
      'docker_image_url' => [%i[string null], false],
      'docker_image_name' => [%i[string null], false],
      'docker_image_digest' => [%i[string null], false],
      'conda_env_url' => [%i[string null], false],
      'conda_env_file' => [%i[string null], false],
      'parameters' => [%i[array null], false],
      'inputs' => [%i[array null], false],
      'outputs' => [%i[array null], false],
      'resources' => [%i[object null], false],
      'execution_timestamp' => [%i[string null], false],
      'execution_duration_seconds' => [%i[number null], false],
      'random_seed' => [%i[integer null], false]
    }.freeze
    PARAMETER_FIELDS = {
      'name' => [%i[string], true],
      'value' => [%i[string number boolean array null], true],
      'type' => [%i[string null], false],
      'description' => [%i[string null], false]
    }.freeze
    IO_FIELDS = {
      'label' => [%i[string], true],
      'type' => [%i[string], true],
      'format' => [%i[string null], false],
      'location' => [%i[string null], false],
      'description' => [%i[string null], false],
      'checksum' => [%i[string null], false]
    }.freeze
    RESOURCE_FIELDS = {
      'cpu' => [%i[integer null], false],
      'memory_gb' => [%i[number null], false],
      'gpu' => [%i[integer null], false],
      'gpu_model' => [%i[string null], false]
    }.freeze
    URL_FIELDS = %w[pipeline_url docker_image_url conda_env_url].freeze
    DATE_FIELDS = %w[creation_date execution_timestamp].freeze
    DOCKER_FIELDS = %w[docker_repo docker_image_url docker_image_name docker_image_digest].freeze
    CONDA_FIELDS = %w[conda_env_url conda_env_file].freeze

    def initialize(raw, rules: Rules.analysis_json_rules, accepted_versions: Rules.schema_hash[:published_versions])
      @raw = raw.to_s
      @rules = rules
      @accepted_versions = Array(accepted_versions).map(&:to_s)
    end

    def call
      @errors = []
      @warnings = []
      # recommendation message => paths that do not follow it (one warning per recommendation)
      @recommendations = Hash.new { |hash, key| hash[key] = [] }
      document = parse
      validate_document(document) if document
      flush_recommendations
      { errors: capped(@errors), warnings: capped(@warnings) }
    end

    def self.semantic_version?(value)
      value.is_a?(String) && value.match?(SEMVER)
    end

    private

    def parse
      unless @raw.valid_encoding?
        @errors << 'analysis_pipeline MUST be UTF-8 encoded'
        return nil
      end
      if @raw.start_with?(BOM)
        @errors << 'analysis_pipeline MUST be UTF-8 without BOM'
        return nil
      end

      document = JSON.parse(@raw)
      return document if document.is_a?(Hash)

      @errors << "analysis_pipeline MUST be a JSON object (found #{json_type(document)})"
      nil
    rescue JSON::ParserError => e
      @errors << "analysis_pipeline MUST be valid JSON (#{e.message.to_s[0, 120]})"
      nil
    end

    def validate_document(document)
      check_fields(document, TOP_LEVEL_FIELDS, 'analysis_pipeline')
      check_schema_version(document['schema_version'])
      check_pipeline_version(document['pipeline_version'])
      steps = document['steps']
      return unless steps.is_a?(Array)

      steps.each_with_index do |step, index|
        path = "steps[#{index}]"
        unless step.is_a?(Hash)
          @errors << "#{path} MUST be an object (found #{json_type(step)})"
          next
        end
        validate_step(step, path)
      end

      step_objects = steps.each_with_index.select { |step, _index| step.is_a?(Hash) }
      check_chronological_order(step_objects)
      check_unique_labels(step_objects)
      check_environments(step_objects)
      step_objects.each { |step, index| check_step_recommendations(step, "steps[#{index}]") }
    end

    # "pipeline_version ... SHOULD follow Semantic Versioning. SHOULD be null if not versioned."
    def check_pipeline_version(version)
      return unless version.is_a?(String)
      return if self.class.semantic_version?(version)

      @warnings << "analysis_pipeline pipeline_version SHOULD follow Semantic Versioning, e.g. \"5.0.0\" " \
                   "(found #{version.inspect}); it SHOULD be null if the pipeline is not versioned"
    end

    # RECOMMENDED fields of a step and of its parameters, inputs and outputs (see the class comment).
    def check_step_recommendations(step, path)
      recommend(path, 'software_version is RECOMMENDED (null if not applicable or unknown)') unless step.key?('software_version')

      command = step['command'].is_a?(String)
      if command
        docker_image = %w[docker_image_url docker_image_name docker_image_digest].any? { |key| filled?(step[key]) }
        recommend(path, 'docker_repo is RECOMMENDED when command is not null and a Docker image was used') if docker_image && !filled?(step['docker_repo'])
        recommend(path, 'parameters is RECOMMENDED when command is not null (null if not applicable)') unless step.key?('parameters')
        %w[inputs outputs].each do |key|
          recommend(path, "#{key} is RECOMMENDED when command is not null") if step[key].nil?
        end
      end
      if filled?(step['docker_repo'])
        %w[docker_image_url docker_image_name].each do |key|
          recommend(path, "#{key} is RECOMMENDED when docker_repo is not null") unless filled?(step[key])
        end
      end
      if filled?(step['docker_image_name']) && !filled?(step['docker_image_digest'])
        recommend(path, 'docker_image_digest is RECOMMENDED when docker_image_name is not null')
      end

      check_parameter_recommendations(step['parameters'], "#{path}.parameters")
      %w[inputs outputs].each { |key| check_io_recommendations(step[key], "#{path}.#{key}") }
    end

    # parameters[*].type: RECOMMENDED; "SHOULD be one of: "string", "integer", "float", "boolean", "array"".
    def check_parameter_recommendations(parameters, path)
      return unless parameters.is_a?(Array)

      allowed = @rules[:parameter_type_values]
      parameters.each_with_index do |parameter, index|
        next unless parameter.is_a?(Hash)

        type = parameter['type']
        item = "#{path}[#{index}]"
        if !filled?(type)
          recommend(item, 'parameter type is RECOMMENDED')
        elsif type.is_a?(String) && allowed.any? && !allowed.include?(type)
          recommend("#{item} (#{type.inspect})", "parameter type SHOULD be one of #{allowed.map(&:inspect).join(', ')}", where: 'other values in')
        end
      end
    end

    # inputs/outputs[*].location: RECOMMENDED; [*].format: RECOMMENDED if [*].type is "file" (EDAM terms are
    # preferred, but free text is accepted, so the value itself is not checked).
    def check_io_recommendations(items, path)
      return unless items.is_a?(Array)

      items.each_with_index do |item, index|
        next unless item.is_a?(Hash)

        item_path = "#{path}[#{index}]"
        recommend(item_path, 'input/output location is RECOMMENDED') unless filled?(item['location'])
        recommend(item_path, 'input/output format is RECOMMENDED when type is "file"') if item['type'] == 'file' && !filled?(item['format'])
        check_accessor(item, item_path)
      end
    end

    # schema_analysis_json.md location: "For "metadata_key" type inputs, this SHOULD be the Python-style accessor
    # string" (e.g. obsm['X_pca'], uns['neighbors']).
    def check_accessor(item, item_path)
      location = item['location']
      return unless item['type'] == 'metadata_key' && location.is_a?(String) && filled?(location)
      return if location.strip.match?(PYTHON_ACCESSOR)

      recommend("#{item_path} (#{location.inspect})",
                %q{metadata_key location SHOULD be a Python-style accessor string such as "obsm['X_pca']"}, where: 'other values in')
    end

    def recommend(path, message, where: 'missing in')
      @recommendations[[message, where]] << path
    end

    # One warning per recommendation, listing the first paths that do not follow it.
    def flush_recommendations
      @recommendations.each do |(message, where), paths|
        paths = paths.uniq
        more = paths.size > PATH_EXAMPLES ? " and #{paths.size - PATH_EXAMPLES} more" : ''
        @warnings << "#{message}: #{where} #{paths.first(PATH_EXAMPLES).join(', ')}#{more}"
      end
    end

    # A value that is present: not null and, for a string, not blank.
    def filled?(value)
      return false if value.nil?
      return !value.strip.empty? if value.is_a?(String)

      true
    end

    def check_schema_version(version)
      return unless version.is_a?(String)
      return if @accepted_versions.include?(version)

      @errors << "analysis_pipeline schema_version #{version.inspect} MUST match the core schema version " \
                 "(#{@accepted_versions.map(&:inspect).join(', ')})"
    end

    def validate_step(step, path)
      check_fields(step, STEP_FIELDS, path)

      category = step['step_category']
      if category.is_a?(String) && !@rules[:step_categories].include?(category)
        @errors << "#{path}.step_category #{category.inspect} is not an allowed category (or \"Other\")"
      end

      repo = step['docker_repo']
      if repo.is_a?(String) && !@rules[:docker_repo_values].include?(repo)
        @errors << "#{path}.docker_repo MUST be one of #{@rules[:docker_repo_values].join(', ')} (found #{repo.inspect})"
      end

      validate_object_list(step['parameters'], "#{path}.parameters", PARAMETER_FIELDS)
      %w[inputs outputs].each do |key|
        validate_object_list(step[key], "#{path}.#{key}", IO_FIELDS) do |item, item_path|
          type = item['type']
          next unless type.is_a?(String) && !@rules[:io_type_values].include?(type)

          @errors << "#{item_path}.type MUST be one of #{@rules[:io_type_values].join(', ')} (found #{type.inspect})"
        end
      end
      check_fields(step['resources'], RESOURCE_FIELDS, "#{path}.resources") if step['resources'].is_a?(Hash)
    end

    def validate_object_list(list, path, fields)
      return unless list.is_a?(Array)

      list.each_with_index do |item, index|
        item_path = "#{path}[#{index}]"
        unless item.is_a?(Hash)
          @errors << "#{item_path} MUST be an object (found #{json_type(item)})"
          next
        end
        check_fields(item, fields, item_path)
        yield(item, item_path) if block_given?
      end
    end

    # Required keys, JSON types, URL and date formats, and the reserved "__" prefix of custom keys.
    def check_fields(object, fields, path)
      fields.each do |key, (types, required)|
        unless object.key?(key)
          @errors << "#{path} is missing required field #{key}" if required
          next
        end

        value = object[key]
        unless types.any? { |type| json_type?(value, type) }
          @errors << "#{path}.#{key} MUST be #{types.join(' or ')} (found #{json_type(value)})"
          next
        end
        next unless value.is_a?(String)

        @errors << "#{path}.#{key} MUST be a valid URL (found #{value.inspect})" if URL_FIELDS.include?(key) && !valid_url?(value)
        if DATE_FIELDS.include?(key) && !iso8601?(value)
          @errors << "#{path}.#{key} MUST be an ISO 8601 date-time such as 2024-01-15T10:30:00Z (found #{value.inspect})"
        end
      end

      reserved = object.keys.map(&:to_s).select { |key| key.start_with?(RESERVED_PREFIX) }
      @errors << "#{path} custom field names MUST NOT start with \"__\": #{reserved.join(', ')}" if reserved.any?
    end

    # "steps MUST be listed in the chronological order they were applied to the data": checked on the
    # execution_timestamp (start time) of the steps that carry one.
    def check_chronological_order(step_objects)
      previous = nil
      step_objects.each do |step, index|
        time = parse_time(step['execution_timestamp'])
        next unless time

        if previous && time < previous[:time]
          @errors << "steps MUST be in chronological order: steps[#{index}] (#{label(step)}) started at " \
                     "#{step['execution_timestamp']}, before steps[#{previous[:index]}] (#{previous[:label]})"
        end
        previous = { time: time, index: index, label: label(step) } if previous.nil? || time >= previous[:time]
      end
    end

    def check_unique_labels(step_objects)
      labels = step_objects.map { |step, _index| step['step_label'] }.select { |value| value.is_a?(String) }
      duplicates = labels.tally.select { |_value, count| count > 1 }.keys
      return if duplicates.empty?

      @warnings << "step_label SHOULD be unique within steps (repeated: #{duplicates.first(3).map(&:inspect).join(', ')})"
    end

    # "If command is a non-null string, a Docker image or a conda environment (conda_env_url or
    # conda_env_file) SHOULD be provided".
    def check_environments(step_objects)
      missing = step_objects.select do |step, _index|
        step['command'].is_a?(String) &&
          (DOCKER_FIELDS + CONDA_FIELDS).none? { |key| step[key].is_a?(String) && !step[key].strip.empty? }
      end
      return if missing.empty?

      names = missing.first(3).map { |step, index| "steps[#{index}] (#{label(step)})" }
      more = missing.size > 3 ? " and #{missing.size - 3} more" : ''
      @warnings << "A Docker image or conda environment SHOULD be provided for steps whose command is not null: #{names.join(', ')}#{more}"
    end

    def json_type?(value, type)
      case type
      when :string then value.is_a?(String)
      when :number then value.is_a?(Numeric)
      when :integer then value.is_a?(Integer) || (value.is_a?(Float) && value.finite? && value == value.floor)
      when :boolean then value == true || value == false
      when :array then value.is_a?(Array)
      when :object then value.is_a?(Hash)
      when :null then value.nil?
      else false
      end
    end

    def json_type(value)
      case value
      when nil then 'null'
      when String then 'string'
      when Integer, Float then 'number'
      when true, false then 'boolean'
      when Array then 'array'
      when Hash then 'object'
      else value.class.name.downcase
      end
    end

    def valid_url?(value)
      uri = URI.parse(value.strip)
      uri.scheme.present? && uri.host.present?
    rescue URI::InvalidURIError
      false
    end

    def iso8601?(value)
      value.match?(ISO8601_DATE_TIME) && !parse_time(value).nil?
    end

    def parse_time(value)
      return nil unless value.is_a?(String) && value.match?(ISO8601_DATE_TIME)

      Time.iso8601(value)
    rescue ArgumentError
      nil
    end

    def label(step)
      step['step_label'].is_a?(String) ? step['step_label'].inspect : 'no step_label'
    end

    def capped(messages)
      unique = messages.uniq
      return unique if unique.size <= ISSUE_LIMIT

      unique.first(ISSUE_LIMIT) + ["#{unique.size - ISSUE_LIMIT} more analysis_pipeline issues"]
    end
  end
end
