# frozen_string_literal: true

require 'test_helper'
require_relative 'spatial_test_helpers'

class ScfairExtractStructureValidatorTest < ActiveSupport::TestCase
  include SpatialTestHelpers

  test 'warns with explicit obs column missing from column-order attribute' do
    extract = {
      'file_inventory' => {
        'structure' => { 'groups_present' => %w[obs var X] },
        'matrix' => { 'n_obs' => 10, 'n_vars' => 100 },
        'obs' => {
          'column_names' => %w[CellID organism],
          'declared_column_names' => %w[organism]
        }
      }
    }

    result = Scfair::ExtractStructureValidator.new(extract: extract, format: 'h5ad').call

    warnings = result[:warnings].select { |entry| entry[:field] == 'obs' }
    assert_equal 1, warnings.size
    assert_match(/The obs column CellID is stored in the file but not listed in the obs column-order attribute/, warnings.first[:message])
    refute_match(/e\.g\./, warnings.first[:message])
  end

  test 'warns with all obs columns missing from column-order attribute' do
    extract = {
      'file_inventory' => {
        'structure' => { 'groups_present' => %w[obs var X] },
        'matrix' => { 'n_obs' => 10, 'n_vars' => 100 },
        'obs' => {
          'column_names' => %w[CellID organism assay],
          'declared_column_names' => %w[organism]
        }
      }
    }

    result = Scfair::ExtractStructureValidator.new(extract: extract, format: 'h5ad').call

    warnings = result[:warnings].select { |entry| entry[:field] == 'obs' }
    assert_equal 1, warnings.size
    assert_match(/The obs columns CellID, assay are stored in the file/, warnings.first[:message])
  end

  test 'passes column-order check for underscore-prefixed obs metadata columns' do
    extract = {
      'file_inventory' => {
        'structure' => { 'groups_present' => %w[obs var X] },
        'matrix' => { 'n_obs' => 10, 'n_vars' => 100 },
        'obs' => {
          'column_names' => %w[organism _scvi_batch _scvi_labels],
          'declared_column_names' => %w[organism _scvi_batch _scvi_labels]
        }
      }
    }

    result = Scfair::ExtractStructureValidator.new(extract: extract, format: 'h5ad').call

    refute result[:errors].any? { |entry| entry[:field] == 'obs' }
    refute result[:warnings].any? { |entry| entry[:field] == 'obs' }
  end

  test 'passes column-order check for obs columns with slash in the name' do
    extract = {
      'file_inventory' => {
        'structure' => { 'groups_present' => %w[obs var X] },
        'matrix' => { 'n_obs' => 10, 'n_vars' => 100 },
        'obs' => {
          'column_names' => %w[organism T/NK_cycling T/NK_cycling_abundance],
          'declared_column_names' => %w[organism T/NK_cycling T/NK_cycling_abundance]
        }
      }
    }

    result = Scfair::ExtractStructureValidator.new(extract: extract, format: 'h5ad').call

    refute result[:errors].any? { |entry| entry[:field] == 'obs' }
    refute result[:warnings].any? { |entry| entry[:field] == 'obs' }
  end

  test 'errors when column-order lists obs columns not stored in the file' do
    extract = {
      'file_inventory' => {
        'structure' => { 'groups_present' => %w[obs var X] },
        'matrix' => { 'n_obs' => 10, 'n_vars' => 100 },
        'obs' => {
          'column_names' => %w[organism],
          'declared_column_names' => %w[CellID organism]
        }
      }
    }

    result = Scfair::ExtractStructureValidator.new(extract: extract, format: 'h5ad').call

    assert_equal 1, result[:errors].size
    assert_match(/The obs column-order attribute lists CellID, which is not stored in the file/, result[:errors].first[:message])
  end

  test 'standalone loom validation omits missing anndata_mapping warning' do
    result = Scfair::ExtractStructureValidator.new(
      extract: loom_extract(anndata_mapping_present: false),
      format: 'loom',
      project_compliance: false
    ).call

    refute result[:warnings].any? { |w| w[:field] == '/attrs/anndata_mapping' }
  end

  test 'project loom validation warns when anndata_mapping is missing' do
    result = Scfair::ExtractStructureValidator.new(
      extract: loom_extract(anndata_mapping_present: false),
      format: 'loom',
      project_compliance: true
    ).call

    warning = result[:warnings].find { |w| w[:field] == '/attrs/anndata_mapping' }
    assert warning
    assert_match(/Missing anndata_mapping manifest/, warning[:message])
    assert_match(/before validation, download, and H5AD export/, warning[:message])
    refute_match(/recommended for deterministic Loom->H5AD conversion/, warning[:message])
  end

  private

  def loom_extract(anndata_mapping_present:)
    {
      'file_inventory' => {
        'structure' => {
          'groups_present' => %w[matrix col_attrs row_attrs attrs],
          'anndata_mapping_present' => anndata_mapping_present
        },
        'matrix' => { 'n_obs' => 10, 'n_vars' => 100 },
        'obs' => { 'column_names' => %w[CellID] }
      }
    }
  end
  # schema_spatial.md "File formats": AnnData-Zarr stores (S8).
  def zarr_extract(container)
    {
      'container' => { 'type' => 'zarr', 'packaging' => 'directory', 'zarr_format' => 2, 'consolidated' => true,
                       'root_encoding_type' => 'anndata', 'spatialdata' => false }.merge(container),
      'file_inventory' => {
        'structure' => { 'groups_present' => %w[obs var X] },
        'matrix' => { 'n_obs' => 10, 'n_vars' => 100 },
        'obs' => { 'column_names' => %w[assay_ontology_term_id] }
      },
      'obs' => { 'index' => { 'n' => 10, 'n_missing' => 0, 'n_duplicated' => 0, 'n_duplicated_values' => 0,
                              'duplicated_examples' => [] } }
    }
  end

  def validate_zarr(container: {}, assays: %w[EFO:0920126])
    field_values = { 'obs/assay_ontology_term_id' => assays }
    Scfair::ExtractStructureValidator.new(extract: zarr_extract(container), format: 'h5ad', field_values: field_values,
                                          resolver: spatial_lineage_resolver).call
  end

  def file_format_errors(result)
    result[:errors].select { |entry| entry[:check_id] == 'h5ad.file_format' }
  end

  test 'a valid AnnData-Zarr store of a spatial dataset passes the file format checks' do
    result = validate_zarr
    assert_empty result[:errors]
    assert_empty result[:warnings]
    passed = result[:valid_checks].select { |entry| entry[:check_id] == 'h5ad.file_format' }
    assert_equal %w[file_format.container file_format.zarr.consolidated file_format.zarr.root].sort,
                 passed.map { |entry| entry[:field] }.sort
    assert passed.all? { |entry| entry[:status] == 'passed' }
  end

  test 'a SpatialData store is rejected in place of an AnnData-Zarr store' do
    errors = file_format_errors(validate_zarr(container: { 'root_encoding_type' => nil, 'spatialdata' => true }))
    assert_equal ['file_format.zarr.root'], errors.map { |entry| entry[:field] }
    assert_match(/SpatialData store MUST NOT be submitted in place of an AnnData-Zarr store/, errors.first[:message])
  end

  test 'a Zarr store not written by AnnData is rejected' do
    errors = file_format_errors(validate_zarr(container: { 'root_encoding_type' => nil }))
    assert_match(/encoding-type "anndata".*found: none/, errors.first[:message])
  end

  test 'a compressed .zarr.zip archive is rejected' do
    zip = { 'n_entries' => 40, 'n_compressed_entries' => 12, 'root_is_store' => true }
    errors = file_format_errors(validate_zarr(container: { 'packaging' => 'zip', 'zip' => zip }))
    assert_equal ['file_format.zarr.zip'], errors.map { |entry| entry[:field] }
    assert_match(/MUST be uncompressed \(ZIP_STORED\): 12 of 40 entries are compressed/, errors.first[:message])
  end

  test 'a .zarr.zip archive must hold the store at its root' do
    zip = { 'n_entries' => 40, 'n_compressed_entries' => 0, 'root_is_store' => false }
    errors = file_format_errors(validate_zarr(container: { 'packaging' => 'zip', 'zip' => zip }))
    assert_match(/root of the Zarr store at its root/, errors.first[:message])
  end

  test 'missing consolidated metadata is a warning' do
    result = validate_zarr(container: { 'consolidated' => false })
    assert_empty result[:errors]
    assert_equal ['file_format.zarr.consolidated'], result[:warnings].map { |entry| entry[:field] }
  end

  test 'only a spatial dataset may be an AnnData-Zarr store' do
    errors = file_format_errors(validate_zarr(assays: %w[EFO:0009899]))
    assert_equal ['file_format.container'], errors.map { |entry| entry[:field] }
    assert_match(/Only a spatial dataset MAY be submitted as an AnnData-Zarr store.*EFO:0009899/, errors.first[:message])
  end

  test 'an .h5ad file gets no file format entries' do
    extract = zarr_extract({}).merge('container' => { 'type' => 'h5ad' })
    result = Scfair::ExtractStructureValidator.new(extract: extract, format: 'h5ad', field_values: {}).call
    assert_empty(result[:valid_checks].select { |entry| entry[:check_id] == 'h5ad.file_format' })
  end

  test 'a .h5mu file needs the global obs and the modalities, not a root X' do
    extract = zarr_extract({}).merge('container' => { 'type' => 'h5mu', 'root_encoding_type' => 'MuData' })
    extract['file_inventory']['structure'] = { 'groups_present' => %w[mod obs obsm uns] }
    result = Scfair::ExtractStructureValidator.new(extract: extract, format: 'h5ad', field_values: {}).call
    assert_empty result[:errors]

    extract['file_inventory']['structure'] = { 'groups_present' => %w[obs uns] }
    result = Scfair::ExtractStructureValidator.new(extract: extract, format: 'h5ad', field_values: {}).call
    assert_equal ['Missing mod group'], result[:errors].map { |entry| entry[:message] }
  end

  def indexed_extract(index:, matrix: {}, mismatches: nil)
    {
      'file_inventory' => {
        'structure' => { 'groups_present' => %w[obs var X] },
        'matrix' => { 'n_obs' => 6, 'n_vars' => 4, 'obs_index_length' => 6, 'var_index_length' => 4 }.merge(matrix),
        'obs' => { 'column_names' => %w[donor_id], **(mismatches ? { 'length_mismatches' => mismatches } : {}) }
      },
      'obs' => { 'index' => index }
    }
  end

  test 'the obs index must be unique and without blank names' do
    index = { 'n' => 6, 'n_missing' => 1, 'n_duplicated' => 2, 'n_duplicated_values' => 1, 'duplicated_examples' => %w[c1] }
    result = Scfair::ExtractStructureValidator.new(extract: indexed_extract(index: index), format: 'h5ad').call
    messages = result[:errors].select { |entry| entry[:field] == 'obs.index' }.map { |entry| entry[:message] }

    assert_includes messages, 'The obs index MUST be unique: 2 observations reuse the name of an earlier observation (1 names repeated, e.g. "c1")'
    assert_includes messages, 'The obs index has 1 blank observation names'
    assert(result[:errors].all? { |entry| entry[:field] != 'obs.index' || entry[:check_id] == 'h5ad.structure' })
  end

  test 'a unique obs index passes; an extract without the index summary is not verified' do
    index = { 'n' => 6, 'n_missing' => 0, 'n_duplicated' => 0, 'n_duplicated_values' => 0, 'duplicated_examples' => [] }
    result = Scfair::ExtractStructureValidator.new(extract: indexed_extract(index: index), format: 'h5ad').call
    assert(result[:valid_checks].any? { |entry| entry[:field] == 'obs.index' && entry[:status] == 'passed' })

    stale = indexed_extract(index: nil).tap { |doc| doc.delete('obs') }
    warning = Scfair::ExtractStructureValidator.new(extract: stale, format: 'h5ad').call[:warnings]
                                              .find { |entry| entry[:field] == 'obs.index' }
    assert_match(/Not verified: the extract predates the obs index check/, warning[:message])
  end

  test 'X must have the dimensions of the obs and var indexes, before its declared shape is trusted' do
    index = { 'n' => 6, 'n_missing' => 0, 'n_duplicated' => 0, 'n_duplicated_values' => 0, 'duplicated_examples' => [] }
    doc = indexed_extract(index: index, matrix: { 'n_obs' => 20_000_000 }, mismatches: { 'donor_id' => 5 })
    result = Scfair::ExtractStructureValidator.new(extract: doc, format: 'h5ad').call
    shape = result[:errors].find { |entry| entry[:field] == 'X' }

    assert_match(/X declares 20000000 rows and 4 columns, but the obs index has 6 observations/, shape[:message])
    refute(result[:valid_checks].any? { |entry| entry[:message].to_s.start_with?('Matrix shape OK') })
    column = result[:errors].find { |entry| entry[:field] == 'obs/donor_id' }
    assert_equal 'obs/donor_id has 5 values for 6 observations: an obs column MUST have one value per observation (the column was not read)',
                 column[:message]
  end

  # schema.md "AnnData": written by AnnData 0.8.0 or greater; an older layout is read and checked, with a warning.
  test 'a file written by anndata < 0.8 gets a warning, not an error' do
    base = { 'file_inventory' => { 'structure' => { 'groups_present' => %w[obs var X] }, 'matrix' => { 'n_obs' => 1, 'n_vars' => 1 } } }
    layout = 'obs keeps its categories in obs/__categories, the layout of anndata 0.7'
    legacy = Scfair::ExtractStructureValidator.new(
      extract: base.merge('container' => { 'type' => 'h5ad', 'legacy_anndata_layout' => layout }), format: 'h5ad'
    ).call

    assert(legacy[:errors].none? { |entry| entry[:field] == 'file_format.anndata_version' })
    warning = legacy[:warnings].find { |entry| entry[:field] == 'file_format.anndata_version' }
    assert_match(/written by anndata < 0\.8 \(#{Regexp.escape(layout)}\)/, warning[:message])
    assert_match(/rewrite it with anndata >= 0\.8/, warning[:message])
    assert_match(/not part of the AnnData on-disk specification/, warning[:message])
    assert_equal 'warning', legacy[:valid_checks].find { |entry| entry[:field] == 'file_format.anndata_version' }[:status]

    current = Scfair::ExtractStructureValidator.new(extract: base.merge('container' => { 'type' => 'h5ad' }), format: 'h5ad').call
    assert(current[:valid_checks].none? { |entry| entry[:field] == 'file_format.anndata_version' })
    zarr = Scfair::ExtractStructureValidator.new(extract: base.merge('container' => { 'type' => 'zarr' }), format: 'h5ad').call
    assert(zarr[:valid_checks].none? { |entry| entry[:field] == 'file_format.anndata_version' })
  end
end
