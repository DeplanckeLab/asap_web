# frozen_string_literal: true

module Scfair
  # uns['spatial'] layout per assay family (schema_spatial.md uns): is_single for every spatial
  # assay; Visium spot-based: one library with images and scalefactors when is_single is true, none
  # otherwise; bead-based: no library; other spatial assays: coordinate_unit and one library per
  # obs['spatial_library_id'] value, each with optional images, scalefactors and segmentation (whose
  # content is not checked).
  class SpatialStructureValidator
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

      { errors: errors, valid_checks: valid_checks, structure: @structure }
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
