# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairFacetMetadataBuilderTest < TestBaseWithoutFixtures
  test 'builds uncapped facets with cell counts sorted by n_cells' do
    cell_types = (1..350).map { |i| { 'id' => format('CL:%07d', i), 'label' => "type #{i}", 'n_cells' => i } }
    extract = {
      'format' => 'h5ad',
      'file_inventory' => { 'matrix' => { 'n_obs' => 61_425, 'n_vars' => 20 } },
      'paired_fields' => {
        'obs' => {
          'cell_type_ontology_term_id' => { 'label_field' => 'cell_type', 'pairs' => cell_types },
          'tissue_ontology_term_id' => {
            'label_field' => 'tissue',
            'pairs' => [{ 'id' => 'UBERON:0002048', 'label' => 'lung', 'n_cells' => 61_425 }]
          }
        },
        'uns' => {
          'organism_ontology_term_id' => {
            'label_field' => 'organism',
            'pairs' => [{ 'id' => 'NCBITaxon:9606', 'label' => 'Homo sapiens' }]
          }
        }
      }
    }

    meta = Scfair::FacetMetadataBuilder.call(extract)

    assert_equal 1, meta['version']
    assert_equal 'h5ad', meta['format']
    assert_equal 61_425, meta['n_obs']
    assert_equal 20, meta['n_vars']
    assert_equal 350, meta.dig('facets', 'cell_type').size
    assert_equal({ 'id' => 'CL:0000350', 'label' => 'type 350', 'n_cells' => 350 }, meta.dig('facets', 'cell_type').first)
    assert_equal [{ 'id' => 'UBERON:0002048', 'label' => 'lung', 'n_cells' => 61_425 }], meta.dig('facets', 'tissue')
    assert_equal [{ 'id' => 'NCBITaxon:9606', 'label' => 'Homo sapiens', 'n_cells' => 61_425 }], meta.dig('facets', 'organism')
  end

  test 'adds suspension_type from obs value_counts with a nil id' do
    extract = {
      'file_inventory' => { 'matrix' => { 'n_obs' => 100 } },
      'obs' => {
        'columns' => {
          'suspension_type' => {
            'distinct_values' => %w[cell nucleus],
            'value_counts' => [{ 'value' => 'nucleus', 'n_cells' => 30 }, { 'value' => 'cell', 'n_cells' => 70 }]
          }
        }
      }
    }

    meta = Scfair::FacetMetadataBuilder.call(extract)

    assert_equal [{ 'id' => nil, 'label' => 'cell', 'n_cells' => 70 },
                  { 'id' => nil, 'label' => 'nucleus', 'n_cells' => 30 }],
                 meta.dig('facets', 'suspension_type')
  end

  test 'falls back to distinct_values for suspension_type in older extracts' do
    single = { 'file_inventory' => { 'matrix' => { 'n_obs' => 100 } },
               'obs' => { 'columns' => { 'suspension_type' => { 'distinct_values' => ['cell'] } } } }
    multi = { 'file_inventory' => { 'matrix' => { 'n_obs' => 100 } },
              'obs' => { 'columns' => { 'suspension_type' => { 'distinct_values' => %w[cell nucleus] } } } }

    assert_equal [{ 'id' => nil, 'label' => 'cell', 'n_cells' => 100 }],
                 Scfair::FacetMetadataBuilder.call(single).dig('facets', 'suspension_type')
    assert_equal [{ 'id' => nil, 'label' => 'cell', 'n_cells' => nil },
                  { 'id' => nil, 'label' => 'nucleus', 'n_cells' => nil }],
                 Scfair::FacetMetadataBuilder.call(multi).dig('facets', 'suspension_type')
  end

  test 'reads organism from obs when uns has none, and prefers uns when both exist' do
    obs_pairs = {
      'organism_ontology_term_id' => {
        'label_field' => 'organism',
        'pairs' => [{ 'id' => 'NCBITaxon:10090', 'label' => 'Mus musculus', 'n_cells' => 40 },
                    { 'id' => 'NCBITaxon:9606', 'label' => 'Homo sapiens', 'n_cells' => 60 }]
      }
    }
    uns_pairs = {
      'organism_ontology_term_id' => {
        'label_field' => 'organism',
        'pairs' => [{ 'id' => 'NCBITaxon:9606', 'label' => 'Homo sapiens' }]
      }
    }
    base = { 'file_inventory' => { 'matrix' => { 'n_obs' => 100 } } }

    legacy = Scfair::FacetMetadataBuilder.call(base.merge('facet_pairs' => { 'obs' => obs_pairs }))
    assert_equal %w[NCBITaxon:9606 NCBITaxon:10090], legacy.dig('facets', 'organism').map { |e| e['id'] }

    both = Scfair::FacetMetadataBuilder.call(base.merge('facet_pairs' => { 'obs' => obs_pairs }, 'paired_fields' => { 'uns' => uns_pairs }))
    assert_equal [{ 'id' => 'NCBITaxon:9606', 'label' => 'Homo sapiens', 'n_cells' => 100 }],
                 both.dig('facets', 'organism')
  end

  test 'merges ID-only facet_pairs with labelled paired_fields' do
    extract = {
      'file_inventory' => { 'matrix' => { 'n_obs' => 10 } },
      'paired_fields' => {
        'obs' => {
          'cell_type_ontology_term_id' => {
            'label_field' => 'cell_type',
            'pairs' => [{ 'id' => 'CL:0000236', 'label' => 'B cell', 'n_cells' => 6 }]
          }
        }
      },
      'facet_pairs' => {
        'obs' => {
          'cell_type_ontology_term_id' => {
            'label_field' => 'cell_type',
            'pairs' => [{ 'id' => 'CL:0000084', 'label' => nil, 'n_cells' => 4 }]
          },
          'tissue_ontology_term_id' => {
            'label_field' => 'tissue',
            'pairs' => [{ 'id' => 'UBERON:0002048', 'label' => nil, 'n_cells' => 10 }]
          }
        },
        'uns' => {
          'organism_ontology_term_id' => {
            'label_field' => 'organism',
            'pairs' => [{ 'id' => 'NCBITaxon:9606', 'label' => nil }]
          }
        }
      }
    }

    meta = Scfair::FacetMetadataBuilder.call(extract)

    assert_equal [{ 'id' => 'CL:0000236', 'label' => 'B cell', 'n_cells' => 6 },
                  { 'id' => 'CL:0000084', 'label' => nil, 'n_cells' => 4 }], meta.dig('facets', 'cell_type')
    assert_equal [{ 'id' => 'UBERON:0002048', 'label' => nil, 'n_cells' => 10 }], meta.dig('facets', 'tissue')
    assert_equal [{ 'id' => 'NCBITaxon:9606', 'label' => nil, 'n_cells' => 10 }], meta.dig('facets', 'organism')
  end

  test 'handles a missing extract' do
    meta = Scfair::FacetMetadataBuilder.call(nil)
    assert_nil meta['n_obs']
    assert_equal({}, meta['facets'])
  end

  test 'counts cells for every plain categorical field and the optional pairs' do
    extract = {
      'file_inventory' => { 'matrix' => { 'n_obs' => 3 } },
      'obs' => {
        'columns' => {
          'tissue_type' => { 'distinct_values' => %w[tissue organoid],
                             'value_counts' => [{ 'value' => 'tissue', 'n_cells' => 2 }, { 'value' => 'organoid', 'n_cells' => 1 }] },
          'donor_id' => { 'distinct_values' => %w[d1 d2],
                          'value_counts' => [{ 'value' => 'd2', 'n_cells' => 1 }, { 'value' => 'd1', 'n_cells' => 2 }] },
          'is_primary_data' => { 'distinct_values' => ['True'], 'value_counts' => [{ 'value' => 'True', 'n_cells' => 3 }] },
          'array_row' => { 'distinct_values' => %w[1 2 3] }
        }
      },
      'facet_pairs' => {
        'obs' => {
          'experimental_condition_ontology_term_id' => {
            'label_field' => 'experimental_condition',
            'pairs' => [{ 'id' => 'CHEBI:16412', 'label' => 'lipopolysaccharide', 'n_cells' => 2 },
                        { 'id' => 'na', 'label' => 'na', 'n_cells' => 1 }]
          }
        }
      }
    }

    facets = Scfair::FacetMetadataBuilder.call(extract)['facets']

    assert_equal [{ 'id' => nil, 'label' => 'tissue', 'n_cells' => 2 }, { 'id' => nil, 'label' => 'organoid', 'n_cells' => 1 }],
                 facets['tissue_type']
    assert_equal [{ 'id' => nil, 'label' => 'd1', 'n_cells' => 2 }, { 'id' => nil, 'label' => 'd2', 'n_cells' => 1 }],
                 facets['donor_id']
    assert_equal [{ 'id' => nil, 'label' => 'True', 'n_cells' => 3 }], facets['is_primary_data']
    assert_equal [{ 'id' => 'CHEBI:16412', 'label' => 'lipopolysaccharide', 'n_cells' => 2 },
                  { 'id' => 'na', 'label' => 'na', 'n_cells' => 1 }],
                 facets['experimental_condition']
    refute facets.key?('array_row')
  end
end
