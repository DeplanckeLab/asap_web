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

  test 'handles a missing extract' do
    meta = Scfair::FacetMetadataBuilder.call(nil)
    assert_nil meta['n_obs']
    assert_equal({}, meta['facets'])
  end
end
