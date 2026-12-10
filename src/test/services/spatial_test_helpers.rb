# frozen_string_literal: true

module SpatialTestHelpers
  # EFO is_a ancestors of spatial assays (OLS, 2026-12-10), plus made-up descendants (EFO:NEW_*)
  # that only the lineage can classify.
  SPATIAL_LINEAGE = {
    'EFO:0022857' => %w[EFO:0010961 EFO:0008994],
    'EFO:0920058' => %w[EFO:0010961 EFO:0008994],
    'EFO:NEW_HD_CHILD' => %w[EFO:0920058 EFO:0010961 EFO:0008994],
    'EFO:NEW_VISIUM' => %w[EFO:0010961 EFO:0008994],
    'EFO:0920002' => %w[EFO:0920001 EFO:0008994],
    'EFO:NEW_BEAD' => %w[EFO:0920001 EFO:0008994],
    'EFO:0920126' => %w[EFO:0920105],
    'EFO:NEW_IMAGING' => %w[EFO:0920105],
    'EFO:0008992' => %w[EFO:0009918],
    'EFO:NEW_FISH' => %w[EFO:0009918],
    'EFO:0920125' => %w[EFO:0008994],
    'EFO:NEW_ST' => %w[EFO:0008994],
    'EFO:0009899' => %w[EFO:0008995]
  }.freeze

  # Stubbed OntologyLineageResolver: descendant_of? from SPATIAL_LINEAGE, strict by default like the real
  # resolver (a term is its own descendant only with include_self: true).
  def spatial_lineage_resolver(lineage = SPATIAL_LINEAGE)
    resolver = Object.new
    resolver.define_singleton_method(:descendant_of?) do |term, root, include_self: false|
      (include_self && term == root) || Array(lineage[term]).include?(root)
    end
    resolver
  end

  def with_spatial_lineage(&block)
    Scfair::OntologyLineageResolver.stub(:new, spatial_lineage_resolver, &block)
  end

  # A valid other-spatial-assay dataset (Xenium by default): coordinate_unit, one library per
  # obs spatial_library_id value, obsm spatial.
  def other_spatial_field_values(assay: 'EFO:0920126', libraries: %w[lib1], is_single: nil, n_obs: '100')
    fields = {
      'obs/assay_ontology_term_id' => [assay],
      'uns/spatial/is_single' => [(is_single.nil? ? libraries.size == 1 : is_single).to_s],
      'uns/spatial/coordinate_unit' => ['micrometer'],
      'obs/spatial_library_id' => libraries,
      'obsm/spatial' => ['__array__'],
      'obsm/spatial#shape' => ["#{n_obs},2"],
      'obsm/spatial#dtype' => ['float64'],
      'obsm/spatial#has_inf' => ['false'],
      'obsm/spatial#has_nan' => ['false'],
      'matrix/n_obs' => [n_obs]
    }
    libraries.each { |library_id| fields["uns/spatial/#{library_id}"] = ['__group__'] }
    fields
  end

  def visium_spatial_field_values(format:, library_id: 'sample_library', is_single: 'true', include_obs: true,
                                  assay: 'EFO:0022857', hires_dim: 2000, n_obs: '100')
    prefix = format == 'h5ad' ? 'uns/spatial' : '/attrs/spatial'
    obs_prefix = format == 'h5ad' ? 'obs' : '/col_attrs'
    obsm_prefix = format == 'h5ad' ? 'obsm/spatial' : '/col_attrs/spatial'
    assay_key = format == 'h5ad' ? 'obs/assay_ontology_term_id' : '/col_attrs/assay_ontology_term_id'

    fields = {
      assay_key => [assay],
      "#{prefix}/is_single" => [is_single],
      "#{prefix}/#{library_id}/images/hires" => ['__array__'],
      "#{prefix}/#{library_id}/images/hires#shape" => ["#{hires_dim},#{hires_dim},3"],
      "#{prefix}/#{library_id}/images/hires#dtype" => ['uint8'],
      "#{prefix}/#{library_id}/scalefactors/spot_diameter_fullres" => ['1.5'],
      "#{prefix}/#{library_id}/scalefactors/tissue_hires_scalef" => ['0.1'],
      obsm_prefix => ['__array__'],
      "#{obsm_prefix}#shape" => ["#{n_obs},2"],
      "#{obsm_prefix}#dtype" => ['float64'],
      "#{obsm_prefix}#has_inf" => ['false'],
      "#{obsm_prefix}#has_nan" => ['false'],
      'matrix/n_obs' => [n_obs]
    }

    if include_obs && is_single == 'true'
      fields["#{obs_prefix}/array_row"] = ['1']
      fields["#{obs_prefix}/array_col"] = ['2']
      fields["#{obs_prefix}/in_tissue"] = ['1']
      # Stored dtype recorded by the extractor for .h5ad and AnnData-Zarr (integer columns required there).
      if format == 'h5ad'
        fields["#{obs_prefix}/array_row#dtype"] = ['int64']
        fields["#{obs_prefix}/array_col#dtype"] = ['int64']
        fields["#{obs_prefix}/in_tissue#dtype"] = ['int64']
      end
    end

    fields
  end
end
