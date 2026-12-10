# frozen_string_literal: true

module Scfair
  # uns['spatial'] layout per assay family (schema_spatial.md uns): is_single for every spatial
  # assay; Visium spot-based: one library with images and scalefactors when is_single is true, none
  # otherwise; bead-based: no library; other spatial assays: coordinate_unit and one library per
  # obs['spatial_library_id'] value, each with optional images, scalefactors and segmentation (its
  # content from the extractor summary, schema_spatial.md "Cell segmentation").
  class SpatialStructureValidator
    SEGMENTATION_FIELD = 'extension.spatial.segmentation'

    def initialize(field_values:, format:, resolver: nil)
      @field_values = field_values || {}
      @format = format.to_s
      @resolver = resolver || OntologyLineageResolver.new
      @rules = Rules.spatial_extension_rules
      @parser = SpatialStructureParser.new(field_values: @field_values, format: @format)
      @structure = @parser.parse
      @spatial_prefix = SpatialAssayHelper.spatial_prefix(@format)
    end

    def call
      errors = []
      @warnings = []
      valid_checks = []

      family = SpatialAssayHelper.dataset_spatial_family(@field_values, @format, resolver: @resolver)
      spatial_assay = family.present?

      unless spatial_assay || @structure[:present]
        return {
          errors: errors,
          valid_checks: [{
            field: 'extension.spatial.structure',
            status: 'skipped',
            message: 'No spatial metadata present'
          }],
          structure: @structure
        }
      end

      unless spatial_assay && @structure[:present]
        return {
          errors: errors,
          valid_checks: [{
            field: 'extension.spatial.structure',
            status: 'skipped',
            message: 'Spatial metadata presence validated under cross-field CF-9'
          }],
          structure: @structure
        }
      end

      if spatial_assay && @structure[:is_single].nil?
        errors << {
          field: 'extension.spatial.is_single',
          message: "Missing or invalid #{@spatial_prefix}#{root_scalar_key} (must be boolean)"
        }
      end

      validate_root_keys(errors, family)
      case family
      when SpatialAssayHelper::VISIUM_SPOT_BASED
        validate_visium_library_structure(errors, true)
      when SpatialAssayHelper::OTHER_SPATIAL
        validate_other_spatial_structure(errors)
      end

      status = errors.empty? ? 'passed' : 'failed'
      message = errors.empty? ? 'Spatial uns structure checks passed' : 'Spatial uns structure checks failed'
      valid_checks << { field: 'extension.spatial.structure', status: status, message: message }

      { errors: errors, warnings: @warnings, valid_checks: valid_checks, structure: @structure }
    end

    private

    def root_scalar_key
      @rules[:root_scalar_key]
    end

    def coordinate_unit_key
      @rules[:coordinate_unit_key]
    end

    def validate_root_keys(errors, family)
      visium = family == SpatialAssayHelper::VISIUM_SPOT_BASED
      other = family == SpatialAssayHelper::OTHER_SPATIAL
      allowed_top_level = [root_scalar_key]
      allowed_top_level << coordinate_unit_key if other
      allowed_top_level.concat(@structure[:library_ids]) if other || (visium && @structure[:is_single])

      unexpected = @structure[:top_level_keys] - allowed_top_level
      unexpected.each do |key|
        message = if key == coordinate_unit_key
                    "#{@spatial_prefix}#{key} must not be present for Visium spot-based or bead-based assays (other spatial assays only)"
                  else
                    "Unexpected key #{@spatial_prefix}#{key} at spatial root (#{allowed_root_keys_text(family)})"
                  end
        errors << { field: 'extension.spatial.structure', message: message }
      end

      return unless visium && @structure[:is_single] == false

      @structure[:library_ids].each do |library_id|
        errors << {
          field: 'extension.spatial.library',
          message: "Library metadata #{@spatial_prefix}#{library_id} must not be present when #{root_scalar_key} is false"
        }
      end
    end

    def allowed_root_keys_text(family)
      case family
      when SpatialAssayHelper::OTHER_SPATIAL
        "only #{root_scalar_key}, #{coordinate_unit_key} and library identifiers are allowed"
      when SpatialAssayHelper::VISIUM_SPOT_BASED
        "only #{root_scalar_key} and, when #{root_scalar_key} is true, one library identifier are allowed"
      else
        "only #{root_scalar_key} is allowed for bead-based assays"
      end
    end

    # Other spatial assays: coordinate_unit, is_single true exactly when there is one library, one
    # library per obs['spatial_library_id'] value (values without a library: SpatialObsValidator).
    def validate_other_spatial_structure(errors)
      unit = Array(@field_values["#{@spatial_prefix}#{coordinate_unit_key}"]).first.to_s.strip
      allowed_units = @rules[:coordinate_unit_values]
      if unit.blank?
        errors << {
          field: 'extension.spatial.coordinate_unit',
          message: "Missing #{@spatial_prefix}#{coordinate_unit_key} (required for other spatial assays: #{allowed_units.join(' or ')})"
        }
      elsif !allowed_units.include?(unit)
        errors << {
          field: 'extension.spatial.coordinate_unit',
          message: "#{@spatial_prefix}#{coordinate_unit_key} must be #{allowed_units.join(' or ')}, got #{unit.inspect}"
        }
      end

      library_ids = @structure[:library_ids]
      if library_ids.empty?
        errors << {
          field: 'extension.spatial.library',
          message: "Missing library metadata under #{@spatial_prefix} (other spatial assays need one library identifier per obs spatial_library_id value)"
        }
        return
      end

      single = library_ids.size == 1
      unless @structure[:is_single].nil? || @structure[:is_single] == single
        errors << {
          field: 'extension.spatial.is_single',
          message: "#{@spatial_prefix}#{root_scalar_key} must be #{single ? 'True' : 'False'} for other spatial assays " \
                   "with #{library_ids.size} library identifier#{'s' unless single} (True only for exactly one)"
        }
      end

      observed = observed_library_ids
      unless observed.nil?
        (library_ids - observed).each do |library_id|
          errors << {
            field: 'extension.spatial.library',
            message: "Library #{@spatial_prefix}#{library_id} is not a value of obs spatial_library_id (one library per value, and no other)"
          }
        end
      end

      library_ids.each { |library_id| validate_other_library_node(errors, library_id, unit) }
    end

    # Distinct obs spatial_library_id values, or nil when the column is absent.
    def observed_library_ids
      column = Rules.spatial_extension_rules.dig(:obs, :library_column)
      path = Rules.field_path(@format, :obs, column)
      values = Array(@field_values[path]).map { |value| value.to_s.strip }.reject(&:blank?).uniq
      values.presence
    end

    def validate_other_library_node(errors, library_id, unit)
      children = @parser.child_keys(@structure, library_id)
      allowed = @rules.dig(:library, :other_spatial_allowed_keys)
      (children - allowed).each do |child|
        errors << {
          field: 'extension.spatial.library',
          message: "Unexpected key #{@spatial_prefix}#{library_id}/#{child} (allowed for other spatial assays: #{allowed.join(', ')})"
        }
      end

      images = @parser.child_keys(@structure, library_id, 'images')
      image_keys = @rules.dig(:images, :allowed_keys)
      if children.include?('images') && (images & image_keys).empty?
        errors << {
          field: 'extension.spatial.images',
          message: "#{@spatial_prefix}#{library_id}/images must contain #{image_keys.join(' and/or ')}"
        }
      end
      (images - image_keys).each do |child|
        errors << {
          field: 'extension.spatial.images',
          message: "Unexpected key #{@spatial_prefix}#{library_id}/images/#{child} (allowed: #{image_keys.join(', ')})"
        }
      end

      scalefactors = @parser.child_keys(@structure, library_id, 'scalefactors')
      scalefactor_keys = @rules.dig(:scalefactors, :other_spatial_allowed_keys)
      (scalefactors - scalefactor_keys).each do |child|
        errors << {
          field: 'extension.spatial.scalefactors',
          message: "Unexpected key #{@spatial_prefix}#{library_id}/scalefactors/#{child} (allowed for other spatial assays: #{scalefactor_keys.join(', ')})"
        }
      end

      if images.include?('hires') && !scalefactors.include?('tissue_hires_scalef')
        errors << {
          field: 'extension.spatial.scalefactors.tissue_hires_scalef',
          message: "Missing #{@spatial_prefix}#{library_id}/scalefactors/tissue_hires_scalef (required when images/hires is present)"
        }
      elsif !images.include?('hires') && scalefactors.include?('tissue_hires_scalef')
        errors << {
          field: 'extension.spatial.scalefactors.tissue_hires_scalef',
          message: "#{@spatial_prefix}#{library_id}/scalefactors/tissue_hires_scalef must not be present without images/hires"
        }
      end

      if (unit == 'pixel' || images.include?('fullres')) && !scalefactors.include?('microns_per_pixel')
        errors << {
          field: 'extension.spatial.scalefactors.microns_per_pixel',
          message: "Missing #{@spatial_prefix}#{library_id}/scalefactors/microns_per_pixel " \
                   "(required when #{coordinate_unit_key} is \"pixel\" or images/fullres is present)"
        }
      end

      validate_scalefactor_values(errors, library_id, 'scalefactors', scalefactors)
      validate_segmentation(errors, library_id) if children.include?('segmentation')
    end

    def segmentation_rules
      @rules[:segmentation]
    end

    def segmentation_error(errors, message)
      errors << { field: SEGMENTATION_FIELD, message: message }
    end

    # uns['spatial'][library_id]['segmentation'] (schema_spatial.md "Cell segmentation"), from the extractor
    # summary (extensions.spatial.segmentation); "not verified" when the extract has none.
    def validate_segmentation(errors, library_id)
      path = "#{@spatial_prefix}#{library_id}/segmentation"
      summary = (@field_values[FieldValuesFromExtract::SEGMENTATION_KEY] || {})[library_id]
      unless summary.is_a?(Hash)
        @warnings << { field: SEGMENTATION_FIELD,
                       message: "Not verified: the content of #{path} was not extracted; re-run the check to verify it" }
        return
      end
      return segmentation_error(errors, "#{path} must be a dict of compartments (#{segmentation_rules[:compartments].join(', ')})") unless summary['is_group']

      compartments = summary['compartments'].is_a?(Hash) ? summary['compartments'] : {}
      if compartments.empty?
        segmentation_error(errors, "#{path} must contain at least one compartment (#{segmentation_rules[:compartments].join(', ')})")
      end
      compartments.each { |name, compartment| validate_compartment(errors, "#{path}/#{name}", name, compartment) }
    end

    def validate_compartment(errors, path, name, compartment)
      rules = segmentation_rules
      unless rules[:compartments].include?(name)
        segmentation_error(errors, "Unexpected compartment #{path}: each key of segmentation MUST be one of #{rules[:compartments].join(', ')}")
      end
      return segmentation_error(errors, "#{path} must be a dict") unless compartment.is_a?(Hash) && compartment['is_group']

      keys = Array(compartment['keys'])
      geometry = compartment['geometry_type']
      multi = geometry == 'MultiPolygon'
      required = rules[:required_keys] + (multi ? [rules[:multipolygon_key]] : [])
      (required - keys).each { |key| segmentation_error(errors, "Missing #{path}/#{key}") }
      if keys.include?('geometry_type') && !rules[:geometry_types].include?(geometry)
        segmentation_error(errors, "#{path}/geometry_type must be #{rules[:geometry_types].map(&:inspect).join(' or ')}, got #{geometry.inspect}")
      end
      if geometry == 'Polygon' && keys.include?(rules[:multipolygon_key])
        segmentation_error(errors, "#{path}/#{rules[:multipolygon_key]} must not be present when geometry_type is \"Polygon\"")
      end

      validate_segment_ids(errors, path, compartment['segment_id'])
      n_vertices = validate_coords(errors, path, compartment['coords'])
      validate_offsets(errors, path, compartment, multi, n_vertices)
      validate_rings(errors, path, compartment['rings'])
      validate_segmentation_metadata(errors, path, compartment['metadata']) if keys.include?('metadata')
    end

    def validate_segment_ids(errors, path, ids)
      return unless ids.is_a?(Hash)

      unless ids['ndim'].to_i == 1 && ids['is_string']
        return segmentation_error(errors, "#{path}/segment_id must be a 1-D array of str (got #{ids['ndim']}-D #{ids['dtype']})")
      end
      if ids['n_duplicated'].to_i.positive?
        segmentation_error(errors, "#{path}/segment_id values must be unique: #{ids['n_duplicated']} repeated " \
                                   "(e.g. #{Array(ids['duplicated_examples']).join(', ')})")
      end
      segmentation_error(errors, "#{path}/segment_id must not contain \"na\"") if ids['n_na'].to_i.positive?
    end

    # Number of vertices, or nil when coords is not an (n_vertices, 2) array.
    def validate_coords(errors, path, coords)
      return nil unless coords.is_a?(Hash)

      shape = Array(coords['shape'])
      unless shape.size == 2 && shape[1].to_i == 2
        segmentation_error(errors, "#{path}/coords must have shape (n_vertices, 2) with interleaved x and y, got #{shape.inspect}")
        return nil
      end
      unless segmentation_rules[:coords_dtypes].include?(coords['dtype'].to_s)
        segmentation_error(errors, "#{path}/coords must be #{segmentation_rules[:coords_dtypes].join(' or ')}, got #{coords['dtype']}")
      end
      if coords['n_nonfinite'].to_i.positive?
        segmentation_error(errors, "#{path}/coords values must be finite: #{coords['n_nonfinite']} are NaN or infinite")
      end
      shape[0].to_i
    end

    # Half-open ranges: start at 0, non-decreasing, end at the length of the array they index;
    # geometry_offsets has one entry per segment_id, plus one.
    def validate_offsets(errors, path, compartment, multi, n_vertices)
      rings = compartment['ring_offsets']
      polygons = compartment[segmentation_rules[:multipolygon_key]]
      n_rings = rings.is_a?(Hash) ? rings['length'].to_i - 1 : nil
      n_polygons = polygons.is_a?(Hash) ? polygons['length'].to_i - 1 : nil
      check_offsets(errors, path, 'ring_offsets', rings, n_vertices, 'n_vertices')
      check_offsets(errors, path, segmentation_rules[:multipolygon_key], polygons, n_rings, 'n_rings') if multi
      geometry = compartment['geometry_offsets']
      check_offsets(errors, path, 'geometry_offsets', geometry, multi ? n_polygons : n_rings, multi ? 'n_polygons' : 'n_rings')
      ids = compartment['segment_id']
      return unless geometry.is_a?(Hash) && ids.is_a?(Hash) && ids['length']

      n_segments = geometry['length'].to_i - 1
      return if n_segments == ids['length'].to_i

      segmentation_error(errors, "#{path}/geometry_offsets must have one entry per segment_id plus one " \
                                 "(#{ids['length']} segment_id values, #{geometry['length']} offsets)")
    end

    def check_offsets(errors, path, key, offsets, expected_end, end_label)
      return unless offsets.is_a?(Hash)

      name = "#{path}/#{key}"
      unless offsets['ndim'].to_i == 1 && segmentation_rules[:offsets_dtypes].include?(offsets['dtype'].to_s)
        return segmentation_error(errors, "#{name} must be a 1-D #{segmentation_rules[:offsets_dtypes].join(' or ')} array, " \
                                          "got #{offsets['ndim']}-D #{offsets['dtype']}")
      end
      return segmentation_error(errors, "#{name} must not be empty (it starts with 0)") if offsets['length'].to_i.zero?

      segmentation_error(errors, "#{name} must start with 0, got #{offsets['first']}") unless offsets['first'].to_i.zero?
      segmentation_error(errors, "#{name} must be non-decreasing (half-open ranges)") unless offsets['non_decreasing']
      return if expected_end.nil? || offsets['last'].to_i == expected_end

      segmentation_error(errors, "#{name} must end with #{end_label} (#{expected_end}), got #{offsets['last']}")
    end

    def validate_rings(errors, path, rings)
      return unless rings.is_a?(Hash)

      minimum = segmentation_rules[:min_ring_vertices]
      if rings['n_short'].to_i.positive?
        segmentation_error(errors, "#{path}: each ring must have at least #{minimum} vertices; #{rings['n_short']} rings have fewer " \
                                   "(segments e.g. #{Array(rings['short_examples']).join(', ')})")
      end
      if rings['n_open'].to_i.positive?
        segmentation_error(errors, "#{path}: each ring must be closed (its last vertex equals its first); #{rings['n_open']} rings are not " \
                                   "(segments e.g. #{Array(rings['open_examples']).join(', ')})")
      end
      return unless rings['n_exterior_not_largest'].to_i.positive?

      segmentation_error(errors, "#{path}: the exterior ring of a polygon must come first, followed by its holes; in " \
                                 "#{rings['n_exterior_not_largest']} polygons a later ring is at least as large as the first " \
                                 "(segments e.g. #{Array(rings['exterior_examples']).join(', ')})")
    end

    def validate_segmentation_metadata(errors, path, metadata)
      name = "#{path}/metadata"
      return segmentation_error(errors, "#{name} must be a dict") unless metadata.is_a?(Hash) && metadata['is_group']

      keys = Array(metadata['keys'])
      values = metadata['values'].is_a?(Hash) ? metadata['values'] : {}
      (segmentation_rules[:metadata_required_keys] - keys).each { |key| segmentation_error(errors, "Missing #{name}/#{key}") }
      (segmentation_rules[:metadata_required_keys] + segmentation_rules[:metadata_optional_keys]).each do |key|
        next unless keys.include?(key)

        segmentation_error(errors, "#{name}/#{key} must be a str") if values[key].nil?
      end
      return unless metadata['parameters_json'] == false

      segmentation_error(errors, "#{name}/parameters must be a JSON-encoded string")
    end

    def validate_visium_library_structure(errors, visium)
      return unless visium && @structure[:is_single]

      library_ids = @structure[:library_ids]
      if library_ids.empty?
        errors << {
          field: 'extension.spatial.library',
          message: "Missing Visium library metadata under #{@spatial_prefix} (expected exactly one library identifier)"
        }
        return
      end

      if library_ids.size > 1
        errors << {
          field: 'extension.spatial.library',
          message: "Multiple Visium library identifiers found under #{@spatial_prefix}: #{library_ids.join(', ')} (expected exactly one)"
        }
      end

      library_ids.each do |library_id|
        validate_library_node(errors, library_id)
      end
    end

    def validate_library_node(errors, library_id)
      library_rules = @rules[:library]
      library_children = @parser.child_keys(@structure, library_id)

      missing_library_children = library_rules[:required_when_visium_is_single] - library_children
      missing_library_children.each do |child|
        errors << {
          field: "extension.spatial.library.#{child}",
          message: "Missing #{@spatial_prefix}#{library_id}/#{child}"
        }
      end

      unexpected_library_children = library_children - library_rules[:allowed_keys]
      unexpected_library_children.each do |child|
        errors << {
          field: 'extension.spatial.library',
          message: "Unexpected key #{@spatial_prefix}#{library_id}/#{child} (allowed: #{library_rules[:allowed_keys].join(', ')})"
        }
      end

      validate_nested_section(errors, library_id, 'images', @rules[:images])
      validate_nested_section(errors, library_id, 'scalefactors', @rules[:scalefactors])
    end

    def validate_nested_section(errors, library_id, section_name, section_rules)
      section_children = @parser.child_keys(@structure, library_id, section_name)
      return if section_children.empty? && section_rules[:required_when_visium_is_single].empty?

      missing = section_rules[:required_when_visium_is_single] - section_children
      missing.each do |child|
        errors << {
          field: "extension.spatial.#{section_name}.#{child}",
          message: "Missing #{@spatial_prefix}#{library_id}/#{section_name}/#{child}"
        }
      end

      unexpected = section_children - section_rules[:allowed_keys]
      unexpected.each do |child|
        errors << {
          field: "extension.spatial.#{section_name}",
          message: "Unexpected key #{@spatial_prefix}#{library_id}/#{section_name}/#{child} (allowed: #{section_rules[:allowed_keys].join(', ')})"
        }
      end

      validate_scalefactor_values(errors, library_id, section_name, section_children)
    end

    def validate_scalefactor_values(errors, library_id, section_name, section_children)
      return unless section_name == 'scalefactors'

      section_children.each do |child|
        key = "#{@spatial_prefix}#{library_id}/#{section_name}/#{child}"
        raw = Array(@field_values[key]).first
        next if raw.blank? || raw == '__array__'

        value = Float(raw)
        if child == 'microns_per_pixel' && !value.positive?
          errors << {
            field: 'extension.spatial.scalefactors.microns_per_pixel',
            message: "#{key} must be greater than 0, got #{raw.inspect}"
          }
        end
      rescue ArgumentError, TypeError
        errors << {
          field: "extension.spatial.scalefactors.#{child}",
          message: "#{key} must be a float, got #{raw.inspect}"
        }
      end
    end
  end
end
