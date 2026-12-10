# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require_relative 'spatial_test_helpers'

class ScfairSpatialStructureValidatorTest < TestBaseWithoutFixtures
  include SpatialTestHelpers

  def validate(field_values)
    Scfair::SpatialStructureValidator.new(field_values: field_values, format: 'h5ad', resolver: spatial_lineage_resolver).call
  end

  def messages(result)
    result[:errors].map { |entry| entry[:message] }
  end
  def visium_spatial_fields(format:, library_id: 'sample_library', is_single: 'true', extra: {})
    prefix = format == 'h5ad' ? 'uns/spatial' : '/attrs/spatial'
    assay_key = format == 'h5ad' ? 'obs/assay_ontology_term_id' : '/col_attrs/assay_ontology_term_id'

    {
      assay_key => ['EFO:0022857'],
      "#{prefix}/is_single" => [is_single],
      "#{prefix}/#{library_id}/images/hires" => ['__array__'],
      "#{prefix}/#{library_id}/scalefactors/spot_diameter_fullres" => ['1.5'],
      "#{prefix}/#{library_id}/scalefactors/tissue_hires_scalef" => ['0.1']
    }.merge(extra)
  end

  test 'passes for complete visium spatial uns structure' do
    result = Scfair::SpatialStructureValidator.new(
      field_values: visium_spatial_fields(format: 'h5ad'),
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    structure = result[:valid_checks].find { |check| check[:field] == 'extension.spatial.structure' }
    assert_equal 'passed', structure[:status]
  end

  test 'requires visium library metadata when is_single is true' do
    result = Scfair::SpatialStructureValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['true']
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:field] == 'extension.spatial.library' }
  end

  test 'rejects library metadata when is_single is false' do
    result = Scfair::SpatialStructureValidator.new(
      field_values: visium_spatial_fields(format: 'h5ad', is_single: 'false'),
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:field] == 'extension.spatial.library' }
  end

  test 'rejects unexpected spatial root keys' do
    result = Scfair::SpatialStructureValidator.new(
      field_values: visium_spatial_fields(format: 'h5ad').merge('uns/spatial/metadata' => ['x']),
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:message].include?('Unexpected key') }
  end

  test 'rejects missing hires image and scalefactors' do
    result = Scfair::SpatialStructureValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['true'],
        'uns/spatial/sample_library/images' => ['__group__']
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:field] == 'extension.spatial.images.hires' }
    assert result[:errors].any? { |entry| entry[:field] == 'extension.spatial.scalefactors.spot_diameter_fullres' }
  end

  test 'skips structure checks when spatial metadata is present for a non-spatial assay' do
    result = Scfair::SpatialStructureValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0009899'],
        'uns/spatial/is_single' => ['true']
      },
      format: 'h5ad'
    ).call

    structure = result[:valid_checks].find { |check| check[:field] == 'extension.spatial.structure' }
    assert_equal 'skipped', structure[:status]
    assert_match(/CF-9/, structure[:message])
    assert_empty result[:errors]
  end

  test 'slide-seq requires is_single but not visium library metadata' do
    result = Scfair::SpatialStructureValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0030062'],
        'uns/spatial/is_single' => ['true']
      },
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
  end

  test 'passes for an other spatial assay with coordinate_unit and an empty library dict' do
    %w[EFO:0920126 EFO:0008992 EFO:0920058 EFO:NEW_HD_CHILD EFO:0920125].each do |assay|
      result = validate(other_spatial_field_values(assay: assay))

      assert_empty result[:errors], assay
    end
  end

  test 'accepts several libraries and an optional segmentation for other spatial assays' do
    fields = other_spatial_field_values(libraries: %w[lib1 lib2]).merge(
      'uns/spatial/lib1/segmentation/cell/segment_id' => ['__array__'],
      'uns/spatial/lib1/segmentation/cell/coords' => ['__array__'],
      'uns/spatial/lib1/segmentation/cell/metadata/method' => ['Cellpose']
    )

    assert_empty validate(fields)[:errors]
  end

  test 'requires coordinate_unit micrometer or pixel for other spatial assays' do
    missing = other_spatial_field_values.except('uns/spatial/coordinate_unit')
    wrong = other_spatial_field_values.merge('uns/spatial/coordinate_unit' => ['mm'])

    assert validate(missing)[:errors].any? { |entry| entry[:field] == 'extension.spatial.coordinate_unit' }
    assert validate(wrong)[:errors].any? { |entry| entry[:message].include?('must be micrometer or pixel') }
  end

  test 'rejects coordinate_unit for Visium spot-based and bead-based assays' do
    visium = visium_spatial_fields(format: 'h5ad', extra: { 'uns/spatial/coordinate_unit' => ['micrometer'] })
    bead = { 'obs/assay_ontology_term_id' => ['EFO:0920002'], 'uns/spatial/is_single' => ['true'], 'uns/spatial/coordinate_unit' => ['pixel'] }

    [visium, bead].each do |fields|
      assert messages(validate(fields)).any? { |message| message.include?('coordinate_unit must not be present') }
    end
  end

  test 'is_single must be True exactly when an other spatial dataset has one library' do
    two_libraries = other_spatial_field_values(libraries: %w[lib1 lib2], is_single: true)
    one_library = other_spatial_field_values(libraries: %w[lib1], is_single: false)

    assert validate(two_libraries)[:errors].any? { |entry| entry[:field] == 'extension.spatial.is_single' }
    assert validate(one_library)[:errors].any? { |entry| entry[:field] == 'extension.spatial.is_single' }
  end

  test 'requires one library per obs spatial_library_id value and no other' do
    no_library = other_spatial_field_values.except('uns/spatial/lib1')
    extra_library = other_spatial_field_values.merge('uns/spatial/lib2' => ['__group__'], 'uns/spatial/is_single' => ['false'])

    assert validate(no_library)[:errors].any? { |entry| entry[:field] == 'extension.spatial.library' }
    assert messages(validate(extra_library)).any? { |message| message.include?('lib2 is not a value of obs spatial_library_id') }
  end

  test 'scalefactors rules for other spatial assays' do
    pixel = other_spatial_field_values.merge('uns/spatial/coordinate_unit' => ['pixel'])
    fullres = other_spatial_field_values.merge('uns/spatial/lib1/images/fullres' => ['__array__'])
    hires = other_spatial_field_values.merge('uns/spatial/lib1/images/hires' => ['__array__'])
    stray_scalef = other_spatial_field_values.merge('uns/spatial/lib1/scalefactors/tissue_hires_scalef' => ['0.1'])
    zero_mpp = pixel.merge('uns/spatial/lib1/scalefactors/microns_per_pixel' => ['0'])
    valid = pixel.merge(
      'uns/spatial/lib1/images/hires' => ['__array__'],
      'uns/spatial/lib1/scalefactors/tissue_hires_scalef' => ['0.05'],
      'uns/spatial/lib1/scalefactors/microns_per_pixel' => ['0.2125'],
      'uns/spatial/lib1/scalefactors/spot_diameter_fullres' => ['8.0']
    )

    assert validate(pixel)[:errors].any? { |entry| entry[:field] == 'extension.spatial.scalefactors.microns_per_pixel' }
    assert validate(fullres)[:errors].any? { |entry| entry[:field] == 'extension.spatial.scalefactors.microns_per_pixel' }
    assert validate(hires)[:errors].any? { |entry| entry[:field] == 'extension.spatial.scalefactors.tissue_hires_scalef' }
    assert messages(validate(stray_scalef)).any? { |message| message.include?('must not be present without images/hires') }
    assert messages(validate(zero_mpp)).any? { |message| message.include?('must be greater than 0') }
    assert_empty validate(valid)[:errors]
  end

  test 'rejects segmentation and microns_per_pixel for Visium spot-based assays' do
    fields = visium_spatial_fields(
      format: 'h5ad',
      extra: {
        'uns/spatial/sample_library/segmentation/cell/segment_id' => ['__array__'],
        'uns/spatial/sample_library/scalefactors/microns_per_pixel' => ['0.5']
      }
    )

    errors = messages(validate(fields))
    assert errors.any? { |message| message.include?('sample_library/segmentation') }
    assert errors.any? { |message| message.include?('scalefactors/microns_per_pixel') }
  end

  test 'bead-based assays carry no library' do
    fields = { 'obs/assay_ontology_term_id' => ['EFO:0920002'], 'uns/spatial/is_single' => ['true'] }

    assert_empty validate(fields)[:errors]
    assert messages(validate(fields.merge('uns/spatial/puck/images/hires' => ['__array__']))).any? { |message| message.include?('Unexpected key uns/spatial/puck') }
  end
end
