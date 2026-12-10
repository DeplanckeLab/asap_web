# frozen_string_literal: true

module Scfair
  # Spatial assays and their families, as defined in the Scope of schema_spatial.md:
  # - spatial assay: is, or is a descendant of, EFO:0008994, EFO:0920105 or EFO:0009918
  # - Visium spot-based: a descendant of EFO:0010961, except EFO:0920058 (Visium HD) and its descendants
  # - bead-based: EFO:0920001 or one of its descendants (Slide-seqV2, Curio Seeker)
  # - other spatial assays: any other spatial assay (Visium HD, Xenium, MERFISH, CosMx, ...)
  # Roots and fast-path term lists come from rules.yaml constants.
  module SpatialAssayHelper
    VISIUM_ROOT = SchemaConstants::VISIUM_ASSAY_ROOT
    VISIUM_SPOT_BASED = :visium_spot_based
    BEAD_BASED = :bead_based
    OTHER_SPATIAL = :other_spatial
    # Precedence when a dataset mixes families (Visium spot-based and bead-based datasets must
    # carry a single assay value, CF-5, so a mix is reported there).
    FAMILIES = [VISIUM_SPOT_BASED, BEAD_BASED, OTHER_SPATIAL].freeze

    module_function

    def assay_terms(field_values, format)
      key = format.to_s == 'h5ad' ? 'obs/assay_ontology_term_id' : '/col_attrs/assay_ontology_term_id'
      Array(field_values[key]).flat_map { |v| v.to_s.split(' || ') }.map(&:strip).reject(&:blank?).uniq
    end

    # Visium spot-based assay (Visium HD excluded).
    def visium_assay?(term, resolver: nil)
      return false if term.blank?

      term = term.to_s
      return true if SchemaConstants::VISIUM_ASSAY_TERMS.include?(term)

      resolver ||= OntologyLineageResolver.new
      return false if visium_excluded?(term, resolver)

      resolver.descendant_of?(term, VISIUM_ROOT)
    end

    def bead_based_assay?(term, resolver: nil)
      return false if term.blank?

      term = term.to_s
      root = Rules.bead_based_assay_root
      return true if term == root || Rules.bead_based_assay_terms.include?(term)

      (resolver || OntologyLineageResolver.new).descendant_of?(term, root)
    end

    def spatial_assay?(term, resolver: nil)
      spatial_family(term, resolver: resolver).present?
    end

    # VISIUM_SPOT_BASED, BEAD_BASED, OTHER_SPATIAL, or nil for a non-spatial assay.
    def spatial_family(term, resolver: nil)
      return nil if term.blank?

      term = term.to_s
      resolver ||= OntologyLineageResolver.new
      return VISIUM_SPOT_BASED if visium_assay?(term, resolver: resolver)
      return BEAD_BASED if bead_based_assay?(term, resolver: resolver)
      return OTHER_SPATIAL if other_spatial_term?(term, resolver)

      nil
    end

    def spatial_families(field_values, format, resolver: nil)
      resolver ||= OntologyLineageResolver.new
      assay_terms(field_values, format).filter_map { |term| spatial_family(term, resolver: resolver) }.uniq
    end

    # The family whose rules apply to the dataset (see FAMILIES), or nil when no assay is spatial.
    def dataset_spatial_family(field_values, format, resolver: nil)
      families = spatial_families(field_values, format, resolver: resolver)
      FAMILIES.find { |family| families.include?(family) }
    end

    def any_spatial_assay?(field_values, format, resolver: nil)
      spatial_families(field_values, format, resolver: resolver).any?
    end

    def any_visium_assay?(field_values, format, resolver: nil)
      spatial_families(field_values, format, resolver: resolver).include?(VISIUM_SPOT_BASED)
    end

    # Visium spot-based or bead-based: the CELLxGENE spatial rules (CF-5, CF-6, no coordinate_unit).
    def visium_or_bead_based_family?(family)
      [VISIUM_SPOT_BASED, BEAD_BASED].include?(family)
    end

    def visium_excluded?(term, resolver)
      Rules.visium_spot_based_excluded_roots.any? do |root|
        term == root || resolver.descendant_of?(term, root)
      end
    end

    def other_spatial_term?(term, resolver)
      roots = Rules.spatial_assay_roots
      return true if roots.include?(term) || Rules.other_spatial_assay_terms.include?(term)

      roots.any? { |root| resolver.descendant_of?(term, root) }
    end

    def spatial_prefix(format)
      format.to_s == 'h5ad' ? 'uns/spatial/' : '/attrs/spatial/'
    end

    def spatial_is_single_key(format)
      "#{spatial_prefix(format)}is_single"
    end

    def falsy?(value)
      %w[false 0 f no].include?(value.to_s.strip.downcase)
    end

    def parse_bool(value)
      return true if truthy?(value)
      return false if falsy?(value)

      nil
    end

    def spatial_is_single?(field_values, format)
      parse_bool(Array(field_values[spatial_is_single_key(format)]).first) == true
    end

    def spatial_metadata_present?(field_values, format)
      fmt = format.to_s
      prefix = spatial_prefix(fmt)
      field_values.keys.any? { |key| key.start_with?(prefix) }
    end

    def spatial_enabled?(field_values, format, resolver: nil)
      spatial_metadata_present?(field_values, format) ||
        any_spatial_assay?(field_values, format, resolver: resolver)
    end

    def visium_obs_fields_required?(field_values, format, resolver: nil)
      any_visium_assay?(field_values, format, resolver: resolver) &&
        spatial_is_single?(field_values, format)
    end

    def visium_obs_field_paths(format)
      if format.to_s == 'h5ad'
        %w[obs/array_row obs/array_col obs/in_tissue]
      else
        %w[/col_attrs/array_row /col_attrs/array_col /col_attrs/in_tissue]
      end
    end

    def truthy?(value)
      %w[true 1 t yes].include?(value.to_s.strip.downcase)
    end

    def present_values?(raw)
      Array(raw).any? { |v| v.to_s.strip != '' }
    end
  end
end
