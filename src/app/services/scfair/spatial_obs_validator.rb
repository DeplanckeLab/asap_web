# frozen_string_literal: true

module Scfair
  # Spatial obs columns per assay family (schema_spatial.md obs):
  # - array_row, array_col, in_tissue: REQUIRED for a Visium spot-based assay with is_single true,
  #   MUST NOT be present otherwise; array ranges per slide, in_tissue 0 or 1. array_row, array_col and in_tissue
  #   are integer columns in .h5ad and AnnData-Zarr (by the stored dtype); Loom keeps integer-valued floats.
  # - spatial_library_id: REQUIRED for other spatial assays; otherwise MAY be present only when
  #   uns/spatial holds a library. Each value MUST be a library_id of uns/spatial.
  # - segment_id: REQUIRED when a library has a segmentation, MUST NOT be present otherwise; "na" or
  #   a segment_id of the observation's library segmentation, unique within a library except "na"
  #   (read from the extract summary obs.segment_ids; older extracts skip the value checks).
  class SpatialObsValidator
    FIELD = 'extension.spatial.obs'
    EXAMPLES = 3
    INTEGER_DTYPE = /\A(u?int)(8|16|32|64)\z/
    INTEGER_COLUMNS = %w[array_row array_col in_tissue].freeze

    # Errors for a dataset whose assay is not spatial: no spatial obs column may be present.
    def self.non_spatial_errors(field_values:, format:)
      validator = new(field_values: field_values, format: format, structure: { library_ids: [], relative_paths: [] })
      validator.send(:absent_column_errors, validator.send(:spatial_columns), 'the assay is not a spatial assay')
    end

    def initialize(field_values:, format:, resolver: nil, structure: nil)
      @field_values = field_values || {}
      @format = format.to_s
      @resolver = resolver || OntologyLineageResolver.new
      @obs_rules = Rules.spatial_extension_rules[:obs]
      @parser = SpatialStructureParser.new(field_values: @field_values, format: @format)
      @structure = structure || @parser.parse
    end

    def call
      errors = []
      @warnings = []
      family = SpatialAssayHelper.dataset_spatial_family(@field_values, @format, resolver: @resolver)

      if family.nil?
        errors.concat(absent_column_errors(spatial_columns, 'the assay is not a spatial assay'))
        return result(errors, skipped_message: 'No spatial assay detected for observation checks')
      end

      validate_visium_columns(errors, family)
      validate_library_column(errors, family)
      validate_segment_column(errors)
      result(errors)
    end

    private

    def result(errors, skipped_message: nil)
      status = if errors.any?
                 'failed'
               else
                 skipped_message ? 'skipped' : 'passed'
               end
      message = if errors.any?
                  'Spatial observation checks failed'
                else
                  skipped_message || 'Spatial observation checks passed'
                end
      { errors: errors, warnings: @warnings || [], valid_checks: [{ field: FIELD, status: status, message: message }] }
    end

    def visium_columns
      @obs_rules[:visium_columns]
    end

    def library_column
      @obs_rules[:library_column]
    end

    def segment_column
      @obs_rules[:segment_column]
    end

    def spatial_columns
      visium_columns + [library_column, segment_column]
    end

    def obs_path(column)
      Rules.field_path(@format, :obs, column)
    end

    def column_values(column)
      Array(@field_values[obs_path(column)]).map { |value| value.to_s.strip }.reject(&:blank?).uniq
    end

    def column_present?(column)
      SpatialAssayHelper.present_values?(@field_values[obs_path(column)]) ||
        Array(@field_values[Rules.metadata_column_list_key('obs')]).map(&:to_s).include?(column)
    end

    def absent_column_errors(columns, reason)
      columns.select { |column| column_present?(column) }.map do |column|
        { field: FIELD, message: "#{obs_path(column)} must not be present (#{reason})" }
      end
    end

    # array_row, array_col and in_tissue: Visium spot-based with is_single true only.
    def validate_visium_columns(errors, family)
      is_single = @structure[:is_single]
      if family == SpatialAssayHelper::VISIUM_SPOT_BASED && is_single == true
        missing = visium_columns.reject { |column| column_present?(column) }.map { |column| obs_path(column) }
        if missing.any?
          errors << { field: FIELD, message: "Spatial extension missing required observation fields: #{missing.join(', ')}" }
        end
        validate_array_values(errors)
        validate_array_dtypes(errors)
      elsif !(family == SpatialAssayHelper::VISIUM_SPOT_BASED && is_single.nil?)
        errors.concat(absent_column_errors(visium_columns, 'only for Visium spot-based assays with is_single true'))
      end
    end

    def validate_array_values(errors)
      ranges = visium_assays.filter_map { |assay| @obs_rules[:array_ranges][assay] }
      %w[array_row array_col].each do |column|
        bounds = ranges.filter_map { |range| range[column] }
        next if bounds.empty?

        low = bounds.map(&:first).min
        high = bounds.map(&:last).max
        bad = column_values(column).reject { |value| (integer = integer_value(value)) && integer.between?(low, high) }
        next if bad.empty?

        errors << {
          field: FIELD,
          message: "#{obs_path(column)} values must be integers between #{low} and #{high} for #{visium_assays.join(', ')} " \
                   "(found: #{bad.first(EXAMPLES).join(', ')})"
        }
      end

      allowed = @obs_rules[:in_tissue_values]
      bad = column_values('in_tissue').reject { |value| allowed.include?(integer_value(value)) }
      return if bad.empty?

      errors << {
        field: FIELD,
        message: "#{obs_path('in_tissue')} values must be #{allowed.join(' or ')} (found: #{bad.first(EXAMPLES).join(', ')})"
      }
    end

    # Type int (schema_spatial.md array_row, array_col, in_tissue; maintainer decisions 3 and 9): judged by the
    # storage dtype the extractor records for .h5ad and AnnData-Zarr ("obs/<column>#dtype"); a categorical with
    # int categories is not an int column (as CELLxGENE). Loom stores floats: values only.
    def validate_array_dtypes(errors)
      return unless @format == 'h5ad'

      INTEGER_COLUMNS.each do |column|
        next if column_values(column).empty?

        dtype = Array(@field_values["#{obs_path(column)}#dtype"]).first.to_s
        if dtype.blank?
          @warnings << { field: FIELD, message: "Not verified: the stored dtype of #{obs_path(column)} was not extracted; " \
                                                're-run the check to verify that it is an integer column' }
        elsif !dtype.match?(INTEGER_DTYPE)
          errors << { field: FIELD, message: "#{obs_path(column)} must be an integer column (type int), found dtype #{dtype}" }
        end
      end
    end

    def visium_assays
      @visium_assays ||= SpatialAssayHelper.assay_terms(@field_values, @format).select do |term|
        SpatialAssayHelper.visium_assay?(term, resolver: @resolver)
      end
    end

    # Integer value of a distinct value as the extract writes it ("12", or "12.0" from float storage).
    def integer_value(raw)
      number = Float(raw)
      number.finite? && number == number.floor ? number.to_i : nil
    rescue ArgumentError, TypeError
      nil
    end

    def validate_library_column(errors, family)
      library_ids = @structure[:library_ids]
      present = column_present?(library_column)

      if family == SpatialAssayHelper::OTHER_SPATIAL
        unless present
          errors << { field: FIELD, message: "Missing required observation field #{obs_path(library_column)} (required for other spatial assays)" }
          return
        end
      elsif present && library_ids.empty?
        errors << {
          field: FIELD,
          message: "#{obs_path(library_column)} must not be present unless #{SpatialAssayHelper.spatial_prefix(@format)} holds a library " \
                   '(Visium spot-based with is_single true, or other spatial assays)'
        }
        return
      end
      return unless present && library_ids.any?

      unknown = column_values(library_column) - library_ids
      return if unknown.empty?

      errors << {
        field: FIELD,
        message: "#{obs_path(library_column)} values must be library identifiers of #{SpatialAssayHelper.spatial_prefix(@format)} " \
                 "(not found: #{unknown.first(EXAMPLES).join(', ')})"
      }
    end

    def validate_segment_column(errors)
      segmented = @structure[:library_ids].select { |library_id| @parser.child_keys(@structure, library_id).include?('segmentation') }
      present = column_present?(segment_column)

      if segmented.any? && !present
        errors << {
          field: FIELD,
          message: "Missing required observation field #{obs_path(segment_column)} (required when a library has a segmentation: #{segmented.join(', ')})"
        }
      elsif segmented.empty? && present
        errors << {
          field: FIELD,
          message: "#{obs_path(segment_column)} must not be present unless a library under #{SpatialAssayHelper.spatial_prefix(@format)} has a segmentation"
        }
      end
      return unless present && segmented.any?

      validate_segment_values(errors)
    end

    def validate_segment_values(errors)
      summary = @field_values[FieldValuesFromExtract::SEGMENT_IDS_KEY]
      return unless summary.is_a?(Hash)

      (summary['libraries'] || {}).each do |library_id, stats|
        duplicated = stats['n_duplicated'].to_i
        if duplicated.positive?
          errors << {
            field: FIELD,
            message: "#{obs_path(segment_column)}: #{duplicated} value#{'s' if duplicated > 1} shared by several observations of library " \
                     "#{library_id.inspect} (e.g. #{examples(stats['duplicated_examples'])}); values must be unique within a library, except \"na\""
          }
        end

        unknown = stats['n_unknown'].to_i
        next unless unknown.positive?

        errors << {
          field: FIELD,
          message: "#{obs_path(segment_column)}: #{unknown} value#{'s' if unknown > 1} of library #{library_id.inspect} not found in its " \
                   "segmentation segment_id (e.g. #{examples(stats['unknown_examples'])}); use \"na\" for observations without a polygon"
        }
      end
    end

    def examples(values)
      Array(values).map { |value| value.to_s.empty? ? '(blank)' : value.to_s }.join(', ')
    end
  end
end
