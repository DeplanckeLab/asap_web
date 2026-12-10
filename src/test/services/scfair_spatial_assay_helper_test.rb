# frozen_string_literal: true

require 'minitest/mock'
require_relative 'test_base_without_fixtures'
require_relative 'spatial_test_helpers'

class ScfairSpatialAssayHelperTest < TestBaseWithoutFixtures
  include SpatialTestHelpers

  test 'detects known visium and bead-based assay terms' do
    assert Scfair::SpatialAssayHelper.visium_assay?('EFO:0022857')
    assert Scfair::SpatialAssayHelper.bead_based_assay?('EFO:0030062')
    assert Scfair::SpatialAssayHelper.spatial_assay?('EFO:0030062')
  end

  test 'detects visium descendants via ontology lineage' do
    resolver = spatial_lineage_resolver

    assert Scfair::SpatialAssayHelper.visium_assay?('EFO:NEW_VISIUM', resolver: resolver)
    refute Scfair::SpatialAssayHelper.visium_assay?('EFO:0920058', resolver: resolver)
    refute Scfair::SpatialAssayHelper.visium_assay?('EFO:NEW_HD_CHILD', resolver: resolver)
  end

  test 'assigns the spatial families of the spatial schema scope' do
    resolver = spatial_lineage_resolver
    family = ->(term) { Scfair::SpatialAssayHelper.spatial_family(term, resolver: resolver) }

    assert_equal :visium_spot_based, family.call('EFO:0022857')
    assert_equal :visium_spot_based, family.call('EFO:NEW_VISIUM')
    # Visium HD and its descendants follow the other spatial assay rules.
    assert_equal :other_spatial, family.call('EFO:0920058')
    assert_equal :other_spatial, family.call('EFO:NEW_HD_CHILD')
    # Bead-based: EFO:0920001 itself and its descendants (Slide-seqV2, Curio Seeker).
    assert_equal :bead_based, family.call('EFO:0920001')
    assert_equal :bead_based, family.call('EFO:0030062')
    assert_equal :bead_based, family.call('EFO:0920002')
    assert_equal :bead_based, family.call('EFO:NEW_BEAD')
    # The three roots and their descendants.
    assert_equal :other_spatial, family.call('EFO:0920126')
    assert_equal :other_spatial, family.call('EFO:NEW_IMAGING')
    assert_equal :other_spatial, family.call('EFO:0008992')
    assert_equal :other_spatial, family.call('EFO:NEW_FISH')
    assert_equal :other_spatial, family.call('EFO:NEW_ST')
    assert_equal :other_spatial, family.call('EFO:0920105')
    assert_nil family.call('EFO:0009899')
  end

  test 'dataset family prefers Visium spot-based, then bead-based, then other spatial assays' do
    resolver = spatial_lineage_resolver
    family = lambda do |assays|
      Scfair::SpatialAssayHelper.dataset_spatial_family({ 'obs/assay_ontology_term_id' => assays }, 'h5ad', resolver: resolver)
    end

    assert_equal :other_spatial, family.call(%w[EFO:0920126 EFO:0009899])
    assert_equal :bead_based, family.call(%w[EFO:0920126 EFO:0920002])
    assert_equal :visium_spot_based, family.call(%w[EFO:0920002 EFO:0022857])
    assert_nil family.call(%w[EFO:0009899])
  end

  test 'spatial_is_single reads flattened metadata paths' do
    field_values = { 'uns/spatial/is_single' => ['true'] }

    assert Scfair::SpatialAssayHelper.spatial_is_single?(field_values, 'h5ad')
    assert Scfair::SpatialAssayHelper.spatial_metadata_present?(field_values, 'h5ad')
  end

  test 'visium obs fields required only when is_single is true' do
    field_values = {
      'obs/assay_ontology_term_id' => ['EFO:0022857'],
      'uns/spatial/is_single' => ['true']
    }

    assert Scfair::SpatialAssayHelper.visium_obs_fields_required?(field_values, 'h5ad')
  end
end
