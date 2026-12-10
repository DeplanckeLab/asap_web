# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require_relative 'spatial_test_helpers'

class ScfairSpatialAssetsValidatorTest < TestBaseWithoutFixtures
  include SpatialTestHelpers

  test 'passes for valid visium hires image and obsm spatial embedding' do
    result = Scfair::SpatialAssetsValidator.new(
      field_values: visium_spatial_field_values(format: 'h5ad'),
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    assets = result[:valid_checks].find { |check| check[:field] == 'extension.spatial.assets' }
    assert_equal 'passed', assets[:status]
  end

  test 'requires obsm spatial when is_single is true' do
    fields = visium_spatial_field_values(format: 'h5ad')
    fields.delete('obsm/spatial')
    fields.delete('obsm/spatial#shape')
    fields.delete('obsm/spatial#dtype')
    fields.delete('obsm/spatial#has_inf')
    fields.delete('obsm/spatial#has_nan')

    result = Scfair::SpatialAssetsValidator.new(field_values: fields, format: 'h5ad').call

    assert result[:errors].any? { |entry| entry[:field] == 'extension.spatial.obsm' }
  end

  test 'rejects hires image with wrong max dimension for cytassist 11mm' do
    fields = visium_spatial_field_values(format: 'h5ad', assay: 'EFO:0022860', hires_dim: 2000)

    result = Scfair::SpatialAssetsValidator.new(field_values: fields, format: 'h5ad').call

    assert result[:errors].any? { |entry| entry[:field] == 'extension.spatial.images.hires' }
  end

  test 'rejects hires image with invalid dtype' do
    fields = visium_spatial_field_values(format: 'h5ad')
    fields['uns/spatial/sample_library/images/hires#dtype'] = ['float32']

    result = Scfair::SpatialAssetsValidator.new(field_values: fields, format: 'h5ad').call

    assert result[:errors].any? { |entry| entry[:message].include?('dtype must be uint8') }
  end

  test 'rejects obsm spatial embedding with nan values' do
    fields = visium_spatial_field_values(format: 'h5ad')
    fields['obsm/spatial#has_nan'] = ['true']

    result = Scfair::SpatialAssetsValidator.new(field_values: fields, format: 'h5ad').call

    assert result[:errors].any? { |entry| entry[:message].include?('NaN') }
  end

  test 'validates loom spatial assets using col_attrs spatial path' do
    result = Scfair::SpatialAssetsValidator.new(
      field_values: visium_spatial_field_values(format: 'loom'),
      format: 'loom'
    ).call

    assert_empty result[:errors]
  end

  def validate_assets(field_values)
    Scfair::SpatialAssetsValidator.new(field_values: field_values, format: 'h5ad', resolver: spatial_lineage_resolver).call
  end

  def without_obsm(fields)
    fields.reject { |key, _| key.start_with?('obsm/spatial') }
  end

  test 'requires obsm spatial for other spatial assays whatever is_single' do
    result = validate_assets(without_obsm(other_spatial_field_values(libraries: %w[lib1 lib2])))

    assert result[:errors].any? { |entry| entry[:field] == 'extension.spatial.obsm' }
  end

  test 'obsm spatial is optional for Visium spot-based and bead-based assays when is_single is false' do
    visium = without_obsm(visium_spatial_field_values(format: 'h5ad', is_single: 'false'))
    bead = { 'obs/assay_ontology_term_id' => ['EFO:0920002'], 'uns/spatial/is_single' => ['false'] }
    bead_single = bead.merge('uns/spatial/is_single' => ['true'])

    assert_empty validate_assets(visium)[:errors]
    assert_empty validate_assets(bead)[:errors]
    assert validate_assets(bead_single)[:errors].any? { |entry| entry[:field] == 'extension.spatial.obsm' }
  end

  test 'rejects obsm spatial for a non-spatial assay' do
    fields = other_spatial_field_values(assay: 'EFO:0009899').slice('obs/assay_ontology_term_id', 'obsm/spatial', 'obsm/spatial#shape', 'obsm/spatial#dtype')

    result = validate_assets(fields)
    assert result[:errors].any? { |entry| entry[:message].include?('must not be present unless the assay is a spatial assay') }
    assert_equal 1, Scfair::SpatialAssetsValidator.non_spatial_errors(field_values: fields, format: 'h5ad').size
  end

  test 'Visium HD hires is not held to the Visium spot size; over 6000 px is a warning' do
    image = lambda do |dim|
      other_spatial_field_values(assay: 'EFO:0920058').merge(
        'uns/spatial/lib1/images/hires' => ['__array__'],
        'uns/spatial/lib1/images/hires#shape' => ["#{dim},#{dim - 100},3"],
        'uns/spatial/lib1/images/hires#dtype' => ['uint8']
      )
    end

    small = validate_assets(image.call(3000))
    large = validate_assets(image.call(7000))

    assert_empty small[:errors]
    assert_empty small[:warnings]
    assert_empty large[:errors]
    assert large[:warnings].any? { |entry| entry[:message].include?('should not exceed 6000 pixels') }
  end

  test 'checks other spatial assay image arrays like Visium ones' do
    fields = other_spatial_field_values.merge(
      'uns/spatial/lib1/images/fullres' => ['__array__'],
      'uns/spatial/lib1/images/fullres#shape' => ['5000,5000'],
      'uns/spatial/lib1/images/fullres#dtype' => ['uint16']
    )

    errors = validate_assets(fields)[:errors].map { |entry| entry[:message] }
    assert errors.any? { |message| message.include?('dtype must be uint8') }
    assert errors.any? { |message| message.include?('must be 3-dimensional') }
  end
end
