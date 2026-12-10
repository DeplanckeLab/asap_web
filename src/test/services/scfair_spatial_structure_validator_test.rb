# frozen_string_literal: true

require 'minitest/mock'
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
    fields = segmentation_fields(%w[lib1 lib2])

    assert_empty validate(fields)[:errors]
    assert_empty validate(fields)[:warnings]
  end

  # The extractor summary (extensions.spatial.segmentation) of a valid Polygon compartment: two square
  # cells, 10 vertices.
  def compartment_summary(overrides = {})
    {
      'is_group' => true,
      'keys' => %w[coords geometry_offsets geometry_type metadata ring_offsets segment_id],
      'geometry_type' => 'Polygon',
      'segment_id' => { 'ndim' => 1, 'dtype' => 'object', 'is_string' => true, 'length' => 2, 'n_duplicated' => 0,
                        'duplicated_examples' => [], 'n_na' => 0 },
      'coords' => { 'shape' => [10, 2], 'dtype' => 'float32', 'n_nonfinite' => 0 },
      'ring_offsets' => { 'ndim' => 1, 'dtype' => 'int32', 'length' => 3, 'first' => 0, 'last' => 10, 'non_decreasing' => true },
      'geometry_offsets' => { 'ndim' => 1, 'dtype' => 'int32', 'length' => 3, 'first' => 0, 'last' => 2, 'non_decreasing' => true },
      'metadata' => { 'is_group' => true, 'keys' => %w[method software software_version],
                      'values' => { 'method' => 'Cellpose', 'software' => 'cellpose', 'software_version' => '3.1.1' } },
      'rings' => { 'n_rings' => 2, 'n_short' => 0, 'short_examples' => [], 'n_open' => 0, 'open_examples' => [],
                   'n_exterior_not_largest' => 0, 'exterior_examples' => [] }
    }.merge(overrides)
  end

  def segmentation_fields(libraries = %w[lib1], compartments: { 'cell' => compartment_summary }, summary: :default)
    summary = { 'lib1' => { 'is_group' => true, 'compartments' => compartments } } if summary == :default
    fields = other_spatial_field_values(libraries: libraries).merge(
      'uns/spatial/lib1/segmentation/cell/segment_id' => ['__array__'],
      'uns/spatial/lib1/segmentation/cell/coords' => ['__array__'],
      'uns/spatial/lib1/segmentation/cell/metadata/method' => ['Cellpose']
    )
    summary.nil? ? fields : fields.merge(Scfair::FieldValuesFromExtract::SEGMENTATION_KEY => summary)
  end

  # Compartments as a hash, or as braceless 'name' => summary arguments (string keys land in **named).
  def segmentation_errors(compartments = nil, summary: :default, **named)
    compartments = named.transform_keys(&:to_s) if compartments.nil? && named.any?
    fields = compartments ? segmentation_fields(compartments: compartments) : segmentation_fields(summary: summary)
    result = validate(fields)
    assert(result[:errors].all? { |entry| entry[:field] == 'extension.spatial.segmentation' })
    messages(result)
  end

  test 'segmentation: not verified without the extractor summary' do
    result = validate(segmentation_fields(summary: nil))

    assert_empty result[:errors]
    assert_equal ['Not verified: the content of uns/spatial/lib1/segmentation was not extracted; re-run the check to verify it'],
                 result[:warnings].map { |entry| entry[:message] }
  end

  test 'segmentation: compartments and geometry_type' do
    errors = segmentation_errors('organelle' => compartment_summary, 'nucleus' => { 'is_group' => false })
    assert_includes errors, 'Unexpected compartment uns/spatial/lib1/segmentation/organelle: each key of segmentation MUST be one of ' \
                            'cell, nucleus, cytoplasm, membrane'
    assert_includes errors, 'uns/spatial/lib1/segmentation/nucleus must be a dict'

    assert_equal ['uns/spatial/lib1/segmentation must contain at least one compartment (cell, nucleus, cytoplasm, membrane)'],
                 segmentation_errors({})
    assert_equal ['uns/spatial/lib1/segmentation must be a dict of compartments (cell, nucleus, cytoplasm, membrane)'],
                 segmentation_errors(summary: { 'lib1' => { 'is_group' => false } })

    errors = segmentation_errors('cell' => compartment_summary('geometry_type' => 'LineString'))
    assert_equal ['uns/spatial/lib1/segmentation/cell/geometry_type must be "Polygon" or "MultiPolygon", got "LineString"'], errors

    with_polygon_offsets = compartment_summary(
      'keys' => %w[coords geometry_offsets geometry_type metadata polygon_offsets ring_offsets segment_id],
      'polygon_offsets' => { 'ndim' => 1, 'dtype' => 'int64', 'length' => 3, 'first' => 0, 'last' => 2, 'non_decreasing' => true }
    )
    assert_equal ['uns/spatial/lib1/segmentation/cell/polygon_offsets must not be present when geometry_type is "Polygon"'],
                 segmentation_errors('cell' => with_polygon_offsets)
    errors = segmentation_errors('cell' => compartment_summary('geometry_type' => 'MultiPolygon', 'keys' => %w[coords geometry_type ring_offsets]))
    assert_equal ['Missing uns/spatial/lib1/segmentation/cell/segment_id', 'Missing uns/spatial/lib1/segmentation/cell/geometry_offsets',
                  'Missing uns/spatial/lib1/segmentation/cell/metadata', 'Missing uns/spatial/lib1/segmentation/cell/polygon_offsets'].sort,
                 errors.select { |m| m.start_with?('Missing') }.sort
  end

  test 'segmentation: MultiPolygon offsets index polygons' do
    multi = compartment_summary(
      'geometry_type' => 'MultiPolygon',
      'keys' => %w[coords geometry_offsets geometry_type metadata polygon_offsets ring_offsets segment_id],
      'polygon_offsets' => { 'ndim' => 1, 'dtype' => 'int64', 'length' => 3, 'first' => 0, 'last' => 2, 'non_decreasing' => true }
    )
    assert_empty segmentation_errors('cell' => multi)

    multi['polygon_offsets'] = multi['polygon_offsets'].merge('last' => 1)
    assert_equal ['uns/spatial/lib1/segmentation/cell/polygon_offsets must end with n_rings (2), got 1'], segmentation_errors('cell' => multi)
  end

  test 'segmentation: segment_id, coords and offsets' do
    errors = segmentation_errors('cell' => compartment_summary(
      'segment_id' => { 'ndim' => 1, 'dtype' => 'object', 'is_string' => true, 'length' => 3, 'n_duplicated' => 1,
                        'duplicated_examples' => ['c1'], 'n_na' => 1 },
      'coords' => { 'shape' => [10, 2], 'dtype' => 'int64', 'n_nonfinite' => 2 },
      'ring_offsets' => { 'ndim' => 1, 'dtype' => 'float64', 'length' => 3 },
      'geometry_offsets' => { 'ndim' => 1, 'dtype' => 'int64', 'length' => 3, 'first' => 1, 'last' => 3, 'non_decreasing' => false }
    ))
    path = 'uns/spatial/lib1/segmentation/cell'
    assert_equal [
      "#{path}/segment_id values must be unique: 1 repeated (e.g. c1)",
      "#{path}/segment_id must not contain \"na\"",
      "#{path}/coords must be float32 or float64, got int64",
      "#{path}/coords values must be finite: 2 are NaN or infinite",
      "#{path}/ring_offsets must be a 1-D int32 or int64 array, got 1-D float64",
      "#{path}/geometry_offsets must start with 0, got 1",
      "#{path}/geometry_offsets must be non-decreasing (half-open ranges)",
      "#{path}/geometry_offsets must end with n_rings (2), got 3",
      "#{path}/geometry_offsets must have one entry per segment_id plus one (3 segment_id values, 3 offsets)"
    ], errors

    errors = segmentation_errors('cell' => compartment_summary(
      'segment_id' => { 'ndim' => 2, 'dtype' => 'int64', 'is_string' => false },
      'coords' => { 'shape' => [20], 'dtype' => 'float32' },
      'ring_offsets' => { 'ndim' => 1, 'dtype' => 'int32', 'length' => 3, 'first' => 0, 'last' => 9, 'non_decreasing' => true }
    ))
    assert_equal ["#{path}/segment_id must be a 1-D array of str (got 2-D int64)",
                  "#{path}/coords must have shape (n_vertices, 2) with interleaved x and y, got [20]"], errors
  end

  test 'segmentation: closed rings of at least 4 vertices, exterior ring first' do
    errors = segmentation_errors('cell' => compartment_summary(
      'rings' => { 'n_rings' => 2, 'n_short' => 1, 'short_examples' => ['c1'], 'n_open' => 2, 'open_examples' => %w[c1 c2],
                   'n_exterior_not_largest' => 1, 'exterior_examples' => ['c2'] }
    ))
    path = 'uns/spatial/lib1/segmentation/cell'
    assert_equal [
      "#{path}: each ring must have at least 4 vertices; 1 rings have fewer (segments e.g. c1)",
      "#{path}: each ring must be closed (its last vertex equals its first); 2 rings are not (segments e.g. c1, c2)",
      "#{path}: the exterior ring of a polygon must come first, followed by its holes; in 1 polygons a later ring is at least " \
      'as large as the first (segments e.g. c2)'
    ], errors
  end

  test 'segmentation: metadata method, software and software_version are required strings' do
    path = 'uns/spatial/lib1/segmentation/cell/metadata'
    errors = segmentation_errors('cell' => compartment_summary(
      'metadata' => { 'is_group' => true, 'keys' => %w[software parameters reference_image],
                      'values' => { 'software' => 'cellpose', 'parameters' => '{bad', 'reference_image' => nil },
                      'parameters_json' => false }
    ))
    assert_equal ["Missing #{path}/method", "Missing #{path}/software_version", "#{path}/reference_image must be a str",
                  "#{path}/parameters must be a JSON-encoded string"], errors
    assert_equal ["#{path} must be a dict"], segmentation_errors('cell' => compartment_summary('metadata' => { 'is_group' => false }))
  end

  # Maintainer decision 10: a compartment dict and its metadata MAY carry keys beyond those the schema defines.
  test 'segmentation: extra keys in a compartment and in its metadata pass without error or warning' do
    compartment = compartment_summary(
      'keys' => %w[area centroid coords geometry_offsets geometry_type metadata ring_offsets segment_id],
      'metadata' => { 'is_group' => true, 'keys' => %w[gpu method model software software_version],
                      'values' => { 'method' => 'Cellpose', 'software' => 'cellpose', 'software_version' => '3.1.1' } }
    )
    fields = segmentation_fields(compartments: { 'cell' => compartment }).merge(
      'uns/spatial/lib1/segmentation/cell/area' => ['__array__'],
      'uns/spatial/lib1/segmentation/cell/centroid' => ['__array__'],
      'uns/spatial/lib1/segmentation/cell/metadata/model' => ['cyto3'],
      'uns/spatial/lib1/segmentation/cell/metadata/gpu' => ['true'],
      'metadata/obs/columns' => %w[assay_ontology_term_id spatial_library_id segment_id]
    )

    result = validate(fields)
    assert_empty result[:errors]
    assert_empty result[:warnings]

    extension = with_spatial_lineage { Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call }
    assert_empty extension[:errors].select { |entry| entry[:field].start_with?('extension.spatial') }
    assert_empty extension[:warnings].select { |entry| entry[:field].start_with?('extension.spatial') }
    assert_equal 'passed', extension[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }[:status]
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
