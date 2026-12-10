# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require_relative 'spatial_test_helpers'

class ScfairSpatialObsValidatorTest < TestBaseWithoutFixtures
  include SpatialTestHelpers

  def validate(field_values)
    Scfair::SpatialObsValidator.new(field_values: field_values, format: 'h5ad', resolver: spatial_lineage_resolver).call
  end

  def messages(field_values)
    validate(field_values)[:errors].map { |entry| entry[:message] }
  end

  test 'passes for valid Visium spot columns and other spatial library ids' do
    [visium_spatial_field_values(format: 'h5ad'), other_spatial_field_values, other_spatial_field_values(assay: 'EFO:0920058')].each do |fields|
      result = validate(fields)

      assert_empty result[:errors]
      assert_equal 'passed', result[:valid_checks].first[:status]
    end
  end

  test 'checks Visium array ranges per slide and in_tissue values' do
    v1 = visium_spatial_field_values(format: 'h5ad').merge('obs/array_row' => %w[0 78], 'obs/array_col' => %w[127])
    cytassist_11mm = visium_spatial_field_values(format: 'h5ad', assay: 'EFO:0022860', hires_dim: 4000)
                     .merge('obs/array_row' => %w[0 127], 'obs/array_col' => %w[223.0 224])
    in_tissue = visium_spatial_field_values(format: 'h5ad').merge('obs/in_tissue' => %w[0 1 2])

    assert messages(v1).any? { |message| message.include?('obs/array_row values must be integers between 0 and 77') && message.include?('78') }
    refute messages(v1).any? { |message| message.include?('obs/array_col') }
    errors = messages(cytassist_11mm)
    assert errors.any? { |message| message.include?('obs/array_col values must be integers between 0 and 223') && message.include?('224') }
    refute errors.any? { |message| message.include?('obs/array_row') }
    assert messages(in_tissue).any? { |message| message.include?('obs/in_tissue values must be 0 or 1') }
  end

  test 'array_row and array_col are integer columns in .h5ad and AnnData-Zarr, by their stored dtype' do
    floats = visium_spatial_field_values(format: 'h5ad').merge('obs/array_row' => %w[1.0 2.0], 'obs/array_row#dtype' => ['float64'],
                                                             'obs/array_col#dtype' => ['categorical[int64]'])
    assert_equal ['obs/array_row must be an integer column (type int), found dtype float64',
                  'obs/array_col must be an integer column (type int), found dtype categorical[int64]'], messages(floats)

    %w[int32 uint16 int64].each do |dtype|
      assert_empty messages(visium_spatial_field_values(format: 'h5ad').merge('obs/array_row#dtype' => [dtype])), dtype
    end

    unknown = validate(visium_spatial_field_values(format: 'h5ad').except('obs/array_col#dtype'))
    assert_empty unknown[:errors]
    assert_equal ['Not verified: the stored dtype of obs/array_col was not extracted; re-run the check to verify that it is an integer column'],
                 unknown[:warnings].map { |entry| entry[:message] }
  end

  test 'in_tissue is an integer column in .h5ad and AnnData-Zarr; a categorical with int categories is not' do
    { 'categorical[int64]' => 'categorical[int64]', 'float32' => 'float32', 'bool' => 'bool', 'str' => 'str' }.each do |dtype, shown|
      fields = visium_spatial_field_values(format: 'h5ad').merge('obs/in_tissue#dtype' => [dtype])
      assert_equal ["obs/in_tissue must be an integer column (type int), found dtype #{shown}"], messages(fields), dtype
    end

    %w[int8 int64 uint8].each do |dtype|
      assert_empty messages(visium_spatial_field_values(format: 'h5ad').merge('obs/in_tissue#dtype' => [dtype])), dtype
    end

    unknown = validate(visium_spatial_field_values(format: 'h5ad').except('obs/in_tissue#dtype'))
    assert_empty unknown[:errors]
    assert_equal ['Not verified: the stored dtype of obs/in_tissue was not extracted; re-run the check to verify that it is an integer column'],
                 unknown[:warnings].map { |entry| entry[:message] }
  end

  test 'Loom keeps integer-valued floats for array_row, array_col and in_tissue' do
    fields = visium_spatial_field_values(format: 'loom').merge('/col_attrs/array_row' => %w[1.0 2.0], '/col_attrs/in_tissue' => %w[0.0 1.0])
    result = Scfair::SpatialObsValidator.new(field_values: fields, format: 'loom', resolver: spatial_lineage_resolver).call

    assert_empty result[:errors]
    assert_empty result[:warnings]
  end

  test 'Visium spot columns must not be present outside Visium spot-based assays with is_single true' do
    not_single = visium_spatial_field_values(format: 'h5ad', is_single: 'false').merge('obs/in_tissue' => ['1'])
    visium_hd = other_spatial_field_values(assay: 'EFO:0920058').merge('obs/array_row' => ['1'])

    assert messages(not_single).any? { |message| message.include?('obs/in_tissue must not be present') }
    assert messages(visium_hd).any? { |message| message.include?('obs/array_row must not be present') }
  end

  test 'requires spatial_library_id for other spatial assays with values among the libraries' do
    missing = other_spatial_field_values.except('obs/spatial_library_id')
    unknown = other_spatial_field_values.merge('obs/spatial_library_id' => %w[lib1 lib9])

    assert messages(missing).any? { |message| message.include?('Missing required observation field obs/spatial_library_id') }
    assert messages(unknown).any? { |message| message.include?('not found: lib9') }
  end

  test 'spatial_library_id only with a library for Visium spot-based and bead-based assays' do
    visium = visium_spatial_field_values(format: 'h5ad').merge('obs/spatial_library_id' => ['sample_library'])
    visium_wrong = visium.merge('obs/spatial_library_id' => ['other'])
    bead = { 'obs/assay_ontology_term_id' => ['EFO:0920002'], 'uns/spatial/is_single' => ['true'], 'obs/spatial_library_id' => ['puck'] }

    assert_empty validate(visium)[:errors]
    assert messages(visium_wrong).any? { |message| message.include?('not found: other') }
    assert messages(bead).any? { |message| message.include?('obs/spatial_library_id must not be present') }
  end

  test 'segment_id is required with a segmentation and forbidden without one' do
    segmented = other_spatial_field_values.merge('uns/spatial/lib1/segmentation/cell/segment_id' => ['__array__'])
    stray = other_spatial_field_values.merge('metadata/obs/columns' => %w[assay_ontology_term_id spatial_library_id segment_id])

    assert messages(segmented).any? { |message| message.include?('Missing required observation field obs/segment_id') }
    assert messages(stray).any? { |message| message.include?('obs/segment_id must not be present') }
  end

  test 'segment_id values are unique within a library and belong to its segmentation' do
    fields = other_spatial_field_values(libraries: %w[lib1 lib2]).merge(
      'uns/spatial/lib1/segmentation/cell/segment_id' => ['__array__'],
      'metadata/obs/columns' => %w[assay_ontology_term_id spatial_library_id segment_id],
      Scfair::FieldValuesFromExtract::SEGMENT_IDS_KEY => {
        'libraries' => {
          'lib1' => { 'n_obs' => 5, 'n_na' => 1, 'n_duplicated' => 1, 'duplicated_examples' => ['c7'], 'n_unknown' => 0, 'unknown_examples' => [], 'segmentation' => true },
          'lib2' => { 'n_obs' => 2, 'n_na' => 1, 'n_duplicated' => 0, 'duplicated_examples' => [], 'n_unknown' => 1, 'unknown_examples' => ['x1'], 'segmentation' => false }
        }
      }
    )

    errors = messages(fields)
    assert errors.any? { |message| message.include?('shared by several observations of library "lib1" (e.g. c7)') }
    assert errors.any? { |message| message.include?('of library "lib2" not found in its segmentation segment_id (e.g. x1)') }
  end

  test 'non-spatial datasets must not carry spatial obs columns' do
    fields = { 'obs/assay_ontology_term_id' => ['EFO:0009899'], 'obs/in_tissue' => ['1'], 'metadata/obs/columns' => %w[segment_id] }

    errors = Scfair::SpatialObsValidator.non_spatial_errors(field_values: fields, format: 'h5ad').map { |entry| entry[:message] }
    assert_equal ['obs/in_tissue must not be present (the assay is not a spatial assay)',
                  'obs/segment_id must not be present (the assay is not a spatial assay)'], errors
  end
end
