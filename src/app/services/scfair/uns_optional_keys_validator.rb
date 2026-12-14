# frozen_string_literal: true

module Scfair
  # Optional uns keys (schema.md uns section): a present key must not be empty, plus the value
  # rules of batch_condition, {column}_colors, default_embedding, X_approximate_distribution and
  # citation, and the UTF-8 encoding of analysis_pipeline (its content: extension.analysis_json). Config: rules.yaml
  # uns_optional_rules.
  class UnsOptionalKeysValidator
    # CSS Color Module Level 4 named colors (https://www.w3.org/TR/css-color-4/#named-colors).
    CSS4_COLOR_NAMES = %w[
      aliceblue antiquewhite aqua aquamarine azure beige bisque black blanchedalmond blue
      blueviolet brown burlywood cadetblue chartreuse chocolate coral cornflowerblue cornsilk
      crimson cyan darkblue darkcyan darkgoldenrod darkgray darkgreen darkgrey darkkhaki
      darkmagenta darkolivegreen darkorange darkorchid darkred darksalmon darkseagreen
      darkslateblue darkslategray darkslategrey darkturquoise darkviolet deeppink deepskyblue
      dimgray dimgrey dodgerblue firebrick floralwhite forestgreen fuchsia gainsboro ghostwhite
      gold goldenrod gray green greenyellow grey honeydew hotpink indianred indigo ivory khaki
      lavender lavenderblush lawngreen lemonchiffon lightblue lightcoral lightcyan
      lightgoldenrodyellow lightgray lightgreen lightgrey lightpink lightsalmon lightseagreen
      lightskyblue lightslategray lightslategrey lightsteelblue lightyellow lime limegreen linen
      magenta maroon mediumaquamarine mediumblue mediumorchid mediumpurple mediumseagreen
      mediumslateblue mediumspringgreen mediumturquoise mediumvioletred midnightblue mintcream
      mistyrose moccasin navajowhite navy oldlace olive olivedrab orange orangered orchid
      palegoldenrod palegreen paleturquoise palevioletred papayawhip peachpuff peru pink plum
      powderblue purple rebeccapurple red rosybrown royalblue saddlebrown salmon sandybrown
      seagreen seashell sienna silver skyblue slateblue slategray slategrey snow springgreen
      steelblue tan teal thistle tomato turquoise violet wheat white whitesmoke yellow
      yellowgreen
    ].to_set.freeze
    EXAMPLE_LIMIT = 3

    def initialize(field_values:, format:)
      @field_values = field_values || {}
      @format = format.to_s
      @rules = Rules.uns_optional_rules
      @prefix = @rules[:check_prefix]
    end

    def call
      @errors = []
      @warnings = []
      @valid_checks = []

      check_non_empty
      check_batch_condition
      check_colors
      check_default_embedding
      check_approximate_distribution
      check_analysis_pipeline
      check_citation

      { errors: @errors, warnings: @warnings, valid_checks: @valid_checks }
    end

    private

    # schema.md: "The size of the data stored as a value for a key in uns MUST NOT be zero."
    def check_non_empty
      field = "#{@prefix}.non_empty"
      sizes = uns_keys.filter_map do |key|
        size = first(uns_path(key) + '#size')
        [key, size.to_i] unless size.nil?
      end
      return skip(field, 'uns entry sizes not available') if sizes.empty?

      empty = sizes.select { |_key, size| size.zero? }.map(&:first)
      if empty.any?
        fail_check(field, "uns keys MUST NOT have an empty value: #{empty.join(', ')}")
      else
        pass(field, "All #{sizes.size} uns keys have a value")
      end
    end

    def check_batch_condition
      key = @rules[:batch_condition_key]
      field = "#{@prefix}.#{key}"
      return skip(field, "#{key} not present") unless uns_key?(key)

      values = uns_values(key)
      obs_columns = column_names('obs')
      return skip(field, 'Observation column list not available') if obs_columns.empty?

      unknown = values - obs_columns
      if values.empty?
        fail_check(field, "#{key} must list obs column names")
      elsif unknown.any?
        fail_check(field, "#{key} values MUST be obs column names (not found in obs: #{unknown.first(5).join(', ')})")
      else
        pass(field, "#{key} refers to obs columns: #{values.join(', ')}")
      end
    end

    def check_colors
      suffix = @rules[:colors_suffix]
      color_keys = uns_keys.select { |key| key.end_with?(suffix) && key.length > suffix.length }
      field = "#{@prefix}.colors"
      return skip(field, "No {column}#{suffix} keys") if color_keys.empty?

      issues = color_keys.flat_map { |key| color_key_issues(key, key.delete_suffix(suffix)) }
      if issues.any?
        fail_check(field, issues.first(5).join('; '))
      else
        pass(field, "#{color_keys.size} {column}#{suffix} key(s) match their obs columns")
      end
    end

    def color_key_issues(key, column)
      issues = []
      obs_columns = column_names('obs')
      if obs_columns.any? && !obs_columns.include?(column)
        return ["#{key}: #{column} is not an obs column"]
      end

      if first(uns_path(key) + '#kind') == 'group'
        return ["#{key}: MUST be a 1-D array of colors"]
      end

      info = category_counts[column]
      if @format == 'h5ad' && info.is_a?(Hash) && info['categorical'] == false
        issues << "#{key}: #{column} MUST be a categorical obs column"
      end

      colors = uns_values(key)
      return issues + ["#{key}: color values not available"] if colors.empty?

      n_categories = info.is_a?(Hash) ? info['n_categories'].to_i : nil
      if n_categories && colors.size < n_categories
        issues << "#{key}: #{colors.size} colors for #{n_categories} categories of #{column} (needs at least one per category)"
      end

      models = colors.map { |color| color_model(color) }
      invalid = colors.zip(models).select { |_color, model| model.nil? }.map(&:first)
      if invalid.any?
        issues << "#{key}: not a CSS4 color name or #rrggbb hex color: #{invalid.first(EXAMPLE_LIMIT).join(', ')}"
      elsif models.uniq.size > 1
        issues << "#{key}: all colors MUST use the same color model (CSS4 names or hex)"
      end
      issues
    end

    def color_model(color)
      return :hex if color.match?(@rules[:hex_color_pattern])
      return :named if CSS4_COLOR_NAMES.include?(color.downcase)

      nil
    end

    def check_default_embedding
      key = @rules[:default_embedding_key]
      field = "#{@prefix}.#{key}"
      return skip(field, "#{key} not present") unless uns_key?(key)
      return skip(field, "#{key} is checked against obsm keys in H5AD files") unless @format == 'h5ad'

      value = uns_values(key).first.to_s
      obsm_keys = @field_values.keys.map(&:to_s).select { |k| k.start_with?('obsm/') && !k.include?('#') }.map { |k| k.delete_prefix('obsm/') }
      if obsm_keys.include?(value)
        pass(field, "#{key} #{value.inspect} is an obsm embedding")
      else
        available = obsm_keys.any? ? obsm_keys.first(5).join(', ') : 'none'
        fail_check(field, "#{key} #{value.inspect} MUST match an obsm key (available: #{available})")
      end
    end

    def check_approximate_distribution
      key = @rules[:approximate_distribution_key]
      field = "#{@prefix}.#{key}"
      return skip(field, "#{key} not present") unless uns_key?(key)

      value = uns_values(key).first.to_s
      allowed = @rules[:approximate_distribution_values]
      if allowed.include?(value)
        pass(field, "#{key} is #{value.inspect}")
      else
        fail_check(field, "#{key} MUST be one of #{allowed.map(&:inspect).join(', ')} (found #{value.inspect})")
      end
    end

    # schema_analysis_json.md: "The document MUST be valid JSON, encoded in UTF-8 without BOM", stored "as a single
    # UTF-8 string" in uns analysis_pipeline. The extractor decodes strings leniently (an invalid byte becomes
    # U+FFFD), so AnalysisPipelineValidator never sees invalid UTF-8; the extract records whether the stored bytes
    # decode as strict UTF-8 ("<path>#utf8"), checked here. The content (JSON following schema_analysis_json.md,
    # BOM included) is validated once, under extension.analysis_json (SchemaExtensionValidator).
    def check_analysis_pipeline
      key = @rules[:analysis_pipeline_key]
      field = "#{@prefix}.#{key}"
      return skip(field, "#{key} not present") unless uns_key?(key)

      case first(uns_path(key) + '#utf8')
      when 'false'
        fail_check(field, "#{key} MUST be a UTF-8 string (schema_analysis_json.md): its stored bytes are not valid UTF-8")
      when 'true'
        pass(field, "#{key} is a UTF-8 string; its content is checked against schema_analysis_json.md under extension.analysis_json")
      else
        skip(field, "#{key} is checked against schema_analysis_json.md under extension.analysis_json")
      end
    end

    def check_citation
      key = @rules[:citation_key]
      field = "#{@prefix}.#{key}"
      return skip(field, "#{key} not present") unless uns_key?(key)

      # schema.md: "This MUST be the DOI URL of the publication associated with the dataset". A value that
      # contains a URL (e.g. the citation text CELLxGENE generates, "Publication: <DOI URL> Dataset Version:
      # <URL> ...") is only a warning: it points to the publication, just not in the required form.
      value = uns_values(key).first.to_s
      message = "#{key} MUST be the DOI URL of the publication, such as https://doi.org/10.xxxx/xxxxx (found #{value.inspect})"
      if value.match?(@rules[:citation_pattern])
        pass(field, "#{key} is a DOI URL")
      elsif value.match?(@rules[:citation_url_pattern])
        warn_check(field, message)
      else
        fail_check(field, message)
      end
    end

    def uns_keys
      Array(@field_values[Rules.metadata_column_list_key('uns')]).map(&:to_s).reject(&:blank?)
    end

    def uns_key?(key)
      uns_keys.include?(key)
    end

    def uns_path(key)
      Rules.field_path(@format, :uns, key)
    end

    def uns_values(key)
      path = uns_path(key)
      Array(@field_values[path] || @field_values[path.to_sym]).map { |value| value.to_s.strip }.reject(&:empty?)
    end

    def column_names(layer)
      raw = @field_values[Rules.metadata_column_list_key(layer)] || @field_values[Rules.metadata_column_list_key(layer).to_sym]
      Array(raw).map(&:to_s).reject(&:blank?)
    end

    def category_counts
      counts = @field_values[FieldValuesFromExtract::OBS_CATEGORY_COUNTS_KEY]
      counts.is_a?(Hash) ? counts : {}
    end

    def first(path)
      Array(@field_values[path] || @field_values[path.to_sym]).first&.to_s
    end

    def pass(field, message)
      @valid_checks << { field: field, status: 'passed', message: message }
    end

    def skip(field, message)
      @valid_checks << { field: field, status: 'skipped', message: message }
    end

    def warn_check(field, message)
      @warnings << { field: field, message: message }
      @valid_checks << { field: field, status: 'warning', message: message }
    end

    def fail_check(field, message)
      @errors << { field: field, message: message }
      @valid_checks << { field: field, status: 'failed', message: message }
    end
  end
end
