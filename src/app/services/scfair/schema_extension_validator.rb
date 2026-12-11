# frozen_string_literal: true

module Scfair
  class SchemaExtensionValidator
    # dataset_path: the validated file, whose obs index the fragments barcodes must cover; lookup: the Ensembl
    # reference lookup (sequence lists); fragments_runner: Scfair::FragmentsCheckRunner (stubbed in tests).
    # fragments_path: the fragments file given to a single-file check (optional there; a project reads its own
    # from fragment_assets_dir).
    def initialize(field_values:, format:, project_compliance: false, fragment_assets_dir: nil, dataset_path: nil,
                   lookup: nil, fragments_runner: nil, fragments_path: nil)
      @field_values = field_values || {}
      @format = format
      @project_compliance = project_compliance
      @fragment_assets_dir = fragment_assets_dir
      @dataset_path = dataset_path
      @lookup = lookup
      @fragments_runner = fragments_runner
      @fragments_path = fragments_path.to_s.presence
      @resolver = OntologyLineageResolver.new
    end

    def call
      errors = []
      warnings = []
      valid_checks = []

      spatial_result = validate_spatial_extension
      errors.concat(spatial_result[:errors])
      warnings.concat(spatial_result[:warnings])
      valid_checks.concat(spatial_result[:valid_checks])

      if perturb_enabled?
        perturb_result = PerturbExtensionValidator.new(
          field_values: @field_values,
          format: @format,
          lookup: @lookup
        ).call
        errors.concat(perturb_result[:errors])
        warnings.concat(Array(perturb_result[:warnings]))
        valid_checks.concat(perturb_result[:valid_checks])
      else
        valid_checks << { field: 'extension.perturb', status: 'skipped', message: 'No perturb extension detected' }
      end

      atac_result = validate_atac_extension
      errors.concat(atac_result[:errors])
      warnings.concat(atac_result[:warnings])
      valid_checks.concat(atac_result[:valid_checks])

      analysis_json_result = validate_analysis_json
      errors.concat(analysis_json_result[:errors])
      warnings.concat(analysis_json_result[:warnings])
      valid_checks.concat(analysis_json_result[:valid_checks])

      { errors: errors, warnings: warnings, valid_checks: valid_checks }
    end

    private

    # schema_atac.md "scATAC-seq assets": assays all paired or all unpaired (so scATAC-seq mixed with any other
    # assay fails), is_primary_data all True, exactly one fragments file (ASAP stores one, under a fixed name).
    def validate_atac_extension
      result = { errors: [], warnings: [], valid_checks: [] }
      unless atac_enabled?
        result[:valid_checks] << { field: 'extension.atac', status: 'skipped', message: 'No ATAC extension detected' }
        if standalone_fragments_given?
          result[:valid_checks] << { field: 'extension.atac.fragments', status: 'skipped',
                                     message: Rules.atac_message(:fragments_not_atac_file_check) }
        end
        return result
      end

      validate_atac_assays(result)
      validate_atac_primary_data(result)
      validate_atac_fragments(result)

      failed = result[:errors].any?
      result[:valid_checks] << {
        field: 'extension.atac',
        status: failed ? 'failed' : 'passed',
        message: failed ? 'ATAC schema checks failed' : 'ATAC schema checks passed'
      }
      result
    end

    def validate_atac_assays(result)
      field = 'extension.atac.assays'
      classes = AssayProjectTypeHelper.atac_assay_classes(assay_ontology_terms, resolver: @resolver)
      if classes.values.all?(&:empty?)
        result[:valid_checks] << { field: field, status: 'skipped', message: 'assay_ontology_term_id values not available' }
        return
      end

      message = if classes[:other].any?
                  Rules.atac_message(:assays_mixed_other, terms: classes[:other].join(', '))
                elsif classes[:paired].any? && classes[:unpaired].any?
                  Rules.atac_message(:assays_mixed_pairing, paired: classes[:paired].join(', '),
                                                            unpaired: classes[:unpaired].join(', '))
                end
      if message
        record_atac_failure(result, field, message)
      else
        kind = classes[:paired].any? ? 'paired' : 'unpaired'
        result[:valid_checks] << {
          field: field, status: 'passed',
          message: Rules.atac_message(:assays_passed, kind: kind, terms: (classes[:paired] + classes[:unpaired]).join(', '))
        }
      end
    end

    def validate_atac_primary_data(result)
      field = 'extension.atac.is_primary_data'
      values = Array(@field_values[Rules.field_path(@format, :obs, 'is_primary_data')]).map { |v| v.to_s.strip }.reject(&:blank?)
      if values.empty?
        result[:valid_checks] << { field: field, status: 'skipped', message: 'is_primary_data values not available' }
        return
      end

      not_true = values.reject { |value| SpatialAssayHelper.truthy?(value) }.uniq
      if not_true.any?
        record_atac_failure(result, field, Rules.atac_message(:is_primary_data_failed, values: not_true.first(3).join(', ')))
      else
        result[:valid_checks] << { field: field, status: 'passed', message: Rules.atac_message(:is_primary_data_passed) }
      end
    end

    # The fragments file is REQUIRED: an error when a project has none. A single-file check takes it as an
    # optional input; without it, its absence is a warning. Its content is checked (FragmentsFileValidator); its
    # tabix index SHOULD be submitted (a warning in a project; a single-file check takes no index).
    def validate_atac_fragments(result)
      field = 'extension.atac.fragments'
      unless fragments_file_present?
        if @project_compliance
          record_atac_failure(result, field, Rules.atac_message(:fragments_missing_project))
        else
          message = Rules.atac_message(:fragments_missing_file_check)
          result[:warnings] << { field: field, message: message }
          result[:valid_checks] << { field: field, status: 'warning', message: message }
        end
        return
      end

      unless @project_compliance
        result[:valid_checks] << { field: field, status: 'passed', message: Rules.atac_message(:fragments_passed_file_check) }
        validate_atac_fragments_content(result, @fragments_path)
        result[:valid_checks] << { field: 'extension.atac.tabix', status: 'skipped',
                                   message: Rules.atac_message(:tabix_not_checked_file_check) }
        return
      end

      result[:valid_checks] << { field: field, status: 'passed', message: Rules.atac_message(:fragments_passed) }
      validate_atac_fragments_content(
        result,
        File.join(@fragment_assets_dir.to_s, DnaAccessibilityFinalizeService.default_filename_for('dna_accessibility'))
      )
      return if fragment_asset_present?('dna_accessibility_tbi')

      message = Rules.atac_message(:tabix_missing)
      result[:warnings] << { field: 'extension.atac.tabix', message: message }
      result[:valid_checks] << { field: 'extension.atac.tabix', status: 'warning', message: message }
    end

    def validate_atac_fragments_content(result, fragments_path)
      content = FragmentsFileValidator.new(
        fragments_path: fragments_path,
        dataset_path: @dataset_path,
        field_values: @field_values,
        format: @format,
        lookup: @lookup,
        runner: @fragments_runner
      ).call
      result[:errors].concat(content[:errors])
      result[:warnings].concat(content[:warnings])
      result[:valid_checks].concat(content[:valid_checks])
    end

    def record_atac_failure(result, field, message)
      result[:errors] << { field: field, message: message }
      result[:valid_checks] << { field: field, status: 'failed', message: message }
    end

    def fragments_file_present?
      return standalone_fragments_given? unless @project_compliance

      fragment_asset_present?('dna_accessibility')
    end

    # A single-file check given a fragments file (its content check reports a file it cannot read).
    def standalone_fragments_given?
      !@project_compliance && @fragments_path.present?
    end

    # Fragments files uploaded to a project.
    def fragment_asset_present?(upload_type_name)
      return false unless @project_compliance

      DnaAccessibilityFinalizeService.download_assets(@fragment_assets_dir)
                                     .any? { |asset| asset[:upload_type_name] == upload_type_name && asset[:present] }
    end

    def key(path)
      return path if @format == 'h5ad'

      "/#{path}"
    end

    def present?(k)
      SpatialAssayHelper.present_values?(@field_values[k])
    end

    def spatial_enabled?
      SpatialAssayHelper.spatial_enabled?(@field_values, @format, resolver: @resolver)
    end

    def validate_spatial_extension
      unless spatial_enabled?
        # Not a spatial dataset: obsm['spatial'] and the spatial obs columns MUST NOT be present.
        errors = SpatialAssetsValidator.non_spatial_errors(field_values: @field_values, format: @format) +
                 SpatialObsValidator.non_spatial_errors(field_values: @field_values, format: @format)
        check = if errors.any?
                  { field: 'extension.spatial', status: 'failed', message: 'Spatial schema checks failed' }
                else
                  { field: 'extension.spatial', status: 'skipped', message: 'No spatial extension detected' }
                end
        return { errors: errors, warnings: [], valid_checks: [check] }
      end

      errors = []
      warnings = []
      valid_checks = []

      structure_result = SpatialStructureValidator.new(
        field_values: @field_values,
        format: @format,
        resolver: @resolver
      ).call
      errors.concat(structure_result[:errors])
      warnings.concat(Array(structure_result[:warnings]))
      valid_checks.concat(structure_result[:valid_checks])

      assets_result = SpatialAssetsValidator.new(
        field_values: @field_values,
        format: @format,
        resolver: @resolver,
        structure: structure_result[:structure]
      ).call
      errors.concat(assets_result[:errors])
      warnings.concat(Array(assets_result[:warnings]))
      valid_checks.concat(assets_result[:valid_checks])

      obs_result = SpatialObsValidator.new(
        field_values: @field_values,
        format: @format,
        resolver: @resolver,
        structure: structure_result[:structure]
      ).call
      errors.concat(obs_result[:errors])
      warnings.concat(Array(obs_result[:warnings]))
      valid_checks.concat(obs_result[:valid_checks])

      spatial_failed = errors.any?
      valid_checks << {
        field: 'extension.spatial',
        status: spatial_failed ? 'failed' : 'passed',
        message: spatial_failed ? 'Spatial schema checks failed' : 'Spatial schema checks passed'
      }

      { errors: errors, warnings: warnings, valid_checks: valid_checks }
    end

    def perturb_enabled?
      PerturbAssayHelper.perturb_enabled?(@field_values, @format)
    end

    # True when the atac schema applies: any assay_ontology_term_id is sc/snATAC-seq EFO:0920117 or a descendant
    # (e.g. scATAC-seq EFO:0010891, sciATAC-seq EFO:0920119), also when mixed with other assays (decision D3: such a
    # dataset is then invalid); or, with no assay terms, when ASAP ATAC attributes are present. The fragments
    # file is then required.
    def self.atac_enabled?(field_values:, format: 'loom')
      new(field_values: field_values || {}, format: format).send(:atac_enabled?)
    end

    def atac_enabled?
      return true if atac_like_assay_terms.any?

      assay_ontology_terms.empty? && atac_attrs_present?
    end

    def assay_ontology_terms
      SpatialAssayHelper.assay_terms(@field_values, @format)
    end

    def atac_like_assay_terms
      assay_ontology_terms.select { |term| atac_like_assay?(term) }
    end

    def atac_like_assay?(term)
      AssayProjectTypeHelper.atac_like_term?(term, resolver: @resolver)
    end

    def atac_attrs_present?
      present?(key('uns/atac')) || present?(key('attrs/atac'))
    end

    def analysis_json_enabled?
      analysis_json_path.present?
    end

    def analysis_json_path
      [key('uns/analysis_pipeline'), key('attrs/analysis_pipeline')].find { |path| present?(path) }
    end

    # schema.md analysis_pipeline is OPTIONAL: an absent key is skipped, not a warning. When present, the
    # JSON MUST follow schema_analysis_json.md (AnalysisPipelineValidator: MUST rules are errors, the
    # SHOULD rules it checks are warnings).
    def validate_analysis_json
      field = Rules.analysis_json_rules[:check_field]
      unless analysis_json_enabled?
        return {
          errors: [],
          warnings: [],
          valid_checks: [{ field: field, status: 'skipped', message: analysis_json_missing_message }]
        }
      end

      result = AnalysisPipelineValidator.new(Array(@field_values[analysis_json_path]).first.to_s).call
      errors = result[:errors].map { |message| { field: field, message: message } }
      warnings = result[:warnings].map { |message| { field: field, message: message } }
      status, message = if errors.any?
                          ['failed', 'analysis_pipeline does not follow schema_analysis_json.md']
                        elsif warnings.any?
                          ['warning', 'analysis_pipeline follows schema_analysis_json.md, with recommendations not met']
                        else
                          ['passed', 'analysis_pipeline follows schema_analysis_json.md']
                        end
      { errors: errors, warnings: warnings, valid_checks: [{ field: field, status: status, message: message }] }
    end

    def analysis_json_missing_message
      code = @project_compliance ? 'missing_project' : 'missing_file_check'
      Rules.check_message(
        'extension.analysis_json',
        code,
        format: @format,
        default: 'analysis_pipeline not present (optional)'
      )
    end
  end
end
