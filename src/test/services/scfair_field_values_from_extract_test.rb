# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairFieldValuesFromExtractTest < TestBaseWithoutFixtures
  EXTRACT = {
    'format' => 'h5ad',
    'file_inventory' => {
      'matrix' => { 'n_obs' => 100, 'n_vars' => 50 },
      'obs' => { 'column_names' => %w[donor_id assay assay_ontology_term_id] },
      'var' => { 'column_names' => %w[feature_name] },
      'uns' => { 'top_level_keys' => %w[title organism organism_ontology_term_id] }
    },
    'uns' => {
      'title' => { 'type' => 'string', 'value' => 'Example dataset' },
      'organism' => { 'type' => 'string', 'value' => 'Homo sapiens' },
      'organism_ontology_term_id' => { 'type' => 'string', 'value' => 'NCBITaxon:9606' }
    },
    'paired_fields' => {
      'obs' => {
        'assay_ontology_term_id' => {
          'label_field' => 'assay',
          'pairs' => [{ 'id' => 'EFO:0009899', 'label' => '10x 3 prime v3' }]
        }
      },
      'uns' => {
        'organism_ontology_term_id' => {
          'label_field' => 'organism',
          'pairs' => [{ 'id' => 'NCBITaxon:9606', 'label' => 'Homo sapiens' }]
        }
      }
    },
    'obs' => {
      'columns' => {
        'donor_id' => { 'distinct_values' => %w[donor1 donor2] }
      }
    },
    'var' => {
      'index' => { 'per_feature_values' => %w[ENSG1 ENSG2] },
      'columns' => {
        'feature_name' => { 'per_feature_values' => %w[GENE1 GENE2] }
      }
    },
    'obsm' => {
      'X_umap' => {
        'type' => 'array',
        'shape' => [100, 2],
        'dtype' => 'float64',
        'has_inf' => false,
        'has_nan' => false
      }
    },
    'extensions' => {
      'spatial' => {
        'type' => 'nested',
        'scalars' => {
          'is_single' => { 'type' => 'boolean', 'value' => true }
        }
      }
    }
  }.freeze

  test 'maps minimal extract into compliance field_values for h5ad' do
    field_values = Scfair::FieldValuesFromExtract.call(EXTRACT, format: 'h5ad')

    assert_equal ['Example dataset'], field_values['uns/title']
    assert_equal ['donor1', 'donor2'], field_values['obs/donor_id']
    assert_equal ['EFO:0009899 || 10x 3 prime v3'], field_values['obs/assay_ontology_term_id#label_pairs']
    assert_equal ['EFO:0009899'], field_values['obs/assay_ontology_term_id']
    assert_equal ['NCBITaxon:9606'], field_values['uns/organism_ontology_term_id']
    assert_equal %w[ENSG1 ENSG2], field_values['var/_index#series']
    assert_equal ['__array__'], field_values['obsm/X_umap']
    assert_equal ['100,2'], field_values['obsm/X_umap#shape']
    assert_equal ['true'], field_values['uns/spatial/is_single']
    assert_equal %w[donor_id assay assay_ontology_term_id], field_values['metadata/obs/columns']
  end

  # Validators read values as strings; the stored type tells an int 115 from a str "115" (UnsEnsemblValidator).
  test 'passes the stored type of uns scalars through' do
    extract = {
      'uns' => {
        'ensembl_release' => { 'type' => 'integer', 'value' => 115 },
        'title' => { 'type' => 'string', 'value' => 'A title' },
        'untyped' => { 'value' => 'x' }
      }
    }

    h5ad = Scfair::FieldValuesFromExtract.call(extract, format: 'h5ad')
    assert_equal ['115'], h5ad['uns/ensembl_release']
    assert_equal ['integer'], h5ad['uns/ensembl_release#type']
    assert_equal ['string'], h5ad['uns/title#type']
    refute h5ad.key?('uns/untyped#type')

    loom = Scfair::FieldValuesFromExtract.call(extract, format: 'loom')
    assert_equal ['integer'], loom['/attrs/ensembl_release#type']
  end

  test 'does not cap ontology label pairs' do
    pairs = (1..300).map { |i| { 'id' => format('CL:%07d', i), 'label' => "type #{i}", 'n_cells' => 1 } }
    extract = {
      'format' => 'h5ad',
      'paired_fields' => {
        'obs' => { 'cell_type_ontology_term_id' => { 'label_field' => 'cell_type', 'pairs' => pairs } }
      }
    }

    out = Scfair::FieldValuesFromExtract.call(extract, format: 'h5ad')

    assert_equal 300, out['obs/cell_type_ontology_term_id'].size
    assert_equal 300, out['obs/cell_type'].size
    assert_equal 300, out['obs/cell_type_ontology_term_id#label_pairs'].size
  end

  test 'keeps values of small string arrays in nested extensions' do
    extract = {
      'extensions' => {
        'genetic_perturbations' => {
          'type' => 'nested',
          'arrays' => {
            'guide_a/derived_genomic_regions' => {
              'type' => 'array', 'shape' => [1], 'dtype' => 'object',
              'has_inf' => false, 'has_nan' => false,
              'values' => ['1:100-120(+)']
            },
            'guide_a/other' => { 'type' => 'array', 'shape' => [3], 'dtype' => 'int64' }
          }
        }
      }
    }

    out = Scfair::FieldValuesFromExtract.call(extract, format: 'h5ad')

    assert_equal ['1:100-120(+)'], out['uns/genetic_perturbations/guide_a/derived_genomic_regions']
    assert_equal ['__array__'], out['uns/genetic_perturbations/guide_a/other']
  end

  test 'keeps every obs and var value for validators and passes combinations through' do
    extract = {
      'obs' => {
        'columns' => { 'donor_id' => { 'distinct_values' => (1..300).map { |i| "D#{i}" } } },
        'combinations' => {
          'assay_suspension' => { 'columns' => %w[assay_ontology_term_id suspension_type], 'rows' => [['EFO:0009899', 'cell', 3]] }
        }
      },
      'var' => {
        'columns' => { 'feature_biotype' => { 'per_feature_values' => ['gene'] * 600 } },
        'index' => { 'per_feature_values' => (1..600).map { |i| "ENSG#{i}" } }
      }
    }

    out = Scfair::FieldValuesFromExtract.call(extract, format: 'h5ad')

    assert_equal 300, out['obs/donor_id'].size
    assert_equal 600, out['var/feature_biotype#series'].size
    assert_equal 600, out['var/_index'].size
    assert_equal ['EFO:0009899', 'cell', 3], out[Scfair::ObsCombinations::KEY].dig('assay_suspension', 'rows', 0)
  end

  test 'persistable drops combinations and series and caps plain lists' do
    values = {
      'obs/donor_id' => (1..300).map { |i| "D#{i}" },
      'obs/cell_type_ontology_term_id' => (1..300).map { |i| "CL:#{i}" },
      'obs/cell_type' => (1..300).map { |i| "type #{i}" },
      'obs/cell_type_ontology_term_id#label_pairs' => (1..300).map { |i| "CL:#{i} || type #{i}" },
      'var/feature_biotype#series' => ['gene'] * 600,
      'uns/title' => ['A title'],
      Scfair::ObsCombinations::KEY => { 'assay_suspension' => { 'columns' => [], 'rows' => [] } }
    }

    stored = Scfair::FieldValuesFromExtract.persistable(values)

    assert_equal 200, stored['obs/donor_id'].size
    assert_equal 300, stored['obs/cell_type_ontology_term_id'].size
    assert_equal 300, stored['obs/cell_type'].size
    assert_equal 300, stored['obs/cell_type_ontology_term_id#label_pairs'].size
    refute stored.key?('var/feature_biotype#series')
    refute stored.key?(Scfair::ObsCombinations::KEY)
    assert_equal ['A title'], stored['uns/title']
  end

  test 'maps uns entries, obs category counts and raw summary' do
    extract = {
      'file_inventory' => {
        'uns' => {
          'top_level_keys' => %w[batch_condition title],
          'entries' => {
            'batch_condition' => { 'kind' => 'array', 'size' => 2, 'dtype' => 'object', 'values' => %w[donor_id batch] },
            'title' => { 'kind' => 'scalar', 'size' => 1 }
          }
        },
        'obs' => { 'category_counts' => { 'cell_type' => { 'n_categories' => 3, 'categorical' => true } } }
      },
      'uns' => { 'title' => { 'type' => 'string', 'value' => 'A title' } },
      'raw' => { 'present' => false }
    }

    out = Scfair::FieldValuesFromExtract.call(extract, format: 'h5ad')

    assert_equal %w[donor_id batch], out['uns/batch_condition']
    assert_equal ['array'], out['uns/batch_condition#kind']
    assert_equal ['2'], out['uns/batch_condition#size']
    assert_equal ['A title'], out['uns/title']
    assert_equal 3, out[Scfair::FieldValuesFromExtract::OBS_CATEGORY_COUNTS_KEY].dig('cell_type', 'n_categories')
    assert_equal({ 'present' => false }, out[Scfair::FieldValuesFromExtract::RAW_KEY])
    refute Scfair::FieldValuesFromExtract.persistable(out).key?(Scfair::FieldValuesFromExtract::RAW_KEY)
  end

  test 'marks spatial groups and keeps the segment_id summary internal' do
    extract = {
      'obs' => {
        'columns' => { 'spatial_library_id' => { 'distinct_values' => %w[libA libB] } },
        'segment_ids' => { 'libraries' => { 'libB' => { 'n_obs' => 2, 'n_duplicated' => 0, 'n_unknown' => 0 } } }
      },
      'extensions' => {
        'spatial' => {
          'type' => 'nested',
          'scalars' => { 'coordinate_unit' => { 'type' => 'string', 'value' => 'micrometer' } },
          'arrays' => { 'libB/segmentation/cell/segment_id' => { 'type' => 'array', 'shape' => [2], 'dtype' => 'object' } },
          'groups' => %w[libA libB libB/segmentation libB/segmentation/cell]
        },
        'genetic_perturbations' => { 'type' => 'nested', 'groups' => %w[guide_a] }
      }
    }

    out = Scfair::FieldValuesFromExtract.call(extract, format: 'h5ad')

    assert_equal %w[libA libB], out['obs/spatial_library_id']
    assert_equal ['micrometer'], out['uns/spatial/coordinate_unit']
    assert_equal ['__group__'], out['uns/spatial/libA']
    assert_equal ['__group__'], out['uns/spatial/libB/segmentation']
    assert_equal ['__array__'], out['uns/spatial/libB/segmentation/cell/segment_id']
    refute out.key?('uns/genetic_perturbations/guide_a')
    assert_equal 2, out[Scfair::FieldValuesFromExtract::SEGMENT_IDS_KEY].dig('libraries', 'libB', 'n_obs')
    refute Scfair::FieldValuesFromExtract.persistable(out).key?(Scfair::FieldValuesFromExtract::SEGMENT_IDS_KEY)
    assert_equal %w[libA libB], Scfair::SpatialStructureParser.new(field_values: out, format: 'h5ad').parse[:library_ids].sort
  end

  test 'stores the dtype of int-typed obs columns' do
    extract = { 'obs' => { 'columns' => { 'array_row' => { 'distinct_values' => %w[0 1], 'dtype' => 'int64' },
                                          'donor_id' => { 'distinct_values' => %w[d1] } } } }

    out = Scfair::FieldValuesFromExtract.call(extract, format: 'h5ad')

    assert_equal ['int64'], out['obs/array_row#dtype']
    refute out.key?('obs/donor_id#dtype')
  end

  test 'keeps the segmentation summary internal' do
    summary = { 'libB' => { 'is_group' => true, 'compartments' => { 'cell' => { 'is_group' => true, 'keys' => [] } } } }
    extract = { 'extensions' => { 'spatial' => { 'type' => 'nested', 'groups' => %w[libB libB/segmentation], 'segmentation' => summary } } }

    out = Scfair::FieldValuesFromExtract.call(extract, format: 'h5ad')

    assert_equal summary, out[Scfair::FieldValuesFromExtract::SEGMENTATION_KEY]
    refute Scfair::FieldValuesFromExtract.persistable(out).key?(Scfair::FieldValuesFromExtract::SEGMENTATION_KEY)
    assert_equal %w[libB], Scfair::SpatialStructureParser.new(field_values: out, format: 'h5ad').parse[:library_ids]
  end


  test 'the all-zero features of X and raw.X are kept for the feature_is_filtered rules' do
    extract = { 'matrices' => { 'X' => { 'zero_feature_indices' => [1, 3] }, 'raw/X' => { 'zero_feature_indices' => [3] },
                                'layers/counts' => { 'zero_feature_indices' => [0] } } }
    values = Scfair::FieldValuesFromExtract.call(extract, format: 'h5ad')

    assert_equal({ 'X' => [1, 3], 'raw/X' => [3] }, values[Scfair::FieldValuesFromExtract::ZERO_FEATURES_KEY])
    refute Scfair::FieldValuesFromExtract.persistable(values).key?(Scfair::FieldValuesFromExtract::ZERO_FEATURES_KEY)
  end

  test 'the matrix roles are kept, readable or not, so a Loom tells whether it has a raw.X' do
    extract = { 'matrices' => { 'X' => { 'loom_path' => '/layers/X' },
                                'raw/X' => { 'loom_path' => '/layers/absent', 'readable' => false } } }
    values = Scfair::FieldValuesFromExtract.call(extract, format: 'loom')

    assert_equal %w[X raw/X], values[Scfair::FieldValuesFromExtract::MATRIX_ROLES_KEY]
    refute Scfair::FieldValuesFromExtract.persistable(values).key?(Scfair::FieldValuesFromExtract::MATRIX_ROLES_KEY)
    refute Scfair::FieldValuesFromExtract.call({}, format: 'loom').key?(Scfair::FieldValuesFromExtract::MATRIX_ROLES_KEY)
  end
end
