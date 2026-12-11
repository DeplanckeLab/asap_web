# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairExtractEmbeddingsValidatorTest < TestBaseWithoutFixtures
  test 'does not warn when no embeddings are present' do
    result = Scfair::ExtractEmbeddingsValidator.new(
      extract: {
        'file_inventory' => { 'matrix' => { 'n_obs' => 100 } },
        'obsm' => nil,
        'col_embeddings' => nil
      },
      format: 'loom'
    ).call

    assert_empty result[:warnings]
    skipped = result[:valid_checks].find { |entry| entry[:field] == 'loom.embeddings' }
    assert_equal 'skipped', skipped[:status]
    assert_includes skipped[:message], 'optional'
  end

  test 'passes when embeddings are present' do
    result = Scfair::ExtractEmbeddingsValidator.new(
      extract: {
        'file_inventory' => { 'matrix' => { 'n_obs' => 2 } },
        'col_embeddings' => {
          '/col_attrs/spatial' => { 'shape' => [2, 2], 'has_inf' => false }
        }
      },
      format: 'loom'
    ).call

    assert_empty result[:warnings]
    passed = result[:valid_checks].find { |entry| entry[:field] == 'loom.embeddings' }
    assert_equal 'passed', passed[:status]
  end

  # schema.md obsm: "The value for each str key MUST be a numpy.ndarray of shape (n_obs, m) ... and m >= 2".
  test 'rejects one-column obsm arrays whatever the key' do
    result = Scfair::ExtractEmbeddingsValidator.new(
      extract: {
        'file_inventory' => { 'matrix' => { 'n_obs' => 7348 } },
        'obsm' => {
          'X_umap' => { 'shape' => [7348, 2], 'has_inf' => false },
          'cluster_memberships' => { 'shape' => [7348, 1], 'has_inf' => false },
          'spatial' => { 'shape' => [7348, 1], 'has_inf' => false }
        }
      },
      format: 'h5ad'
    ).call

    assert_equal [
      { field: 'obsm/cluster_memberships', message: 'obsm array must be 2D with at least 2 columns' },
      { field: 'obsm/spatial', message: 'obsm array must be 2D with at least 2 columns' }
    ], result[:errors]
  end

  test 'accepts two-column non-X_ obsm arrays' do
    result = Scfair::ExtractEmbeddingsValidator.new(
      extract: {
        'file_inventory' => { 'matrix' => { 'n_obs' => 10 } },
        'obsm' => { 'cluster_memberships' => { 'shape' => [10, 2], 'has_inf' => false } }
      },
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
  end

  test 'still requires at least two columns for X_ embeddings' do
    result = Scfair::ExtractEmbeddingsValidator.new(
      extract: {
        'file_inventory' => { 'matrix' => { 'n_obs' => 10 } },
        'obsm' => {
          'X_umap' => { 'shape' => [10, 1], 'has_inf' => false }
        }
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:field] == 'obsm/X_umap' }
    assert_includes result[:errors].first[:message], 'X_* embedding'
    assert_includes result[:errors].first[:message], '2 columns'
  end

  def h5ad_embeddings(obsm, **sections)
    extract = { 'file_inventory' => { 'matrix' => { 'n_obs' => 4 } }, 'obsm' => obsm }
    sections.each { |name, value| extract[name.to_s] = value }
    Scfair::ExtractEmbeddingsValidator.new(extract: extract, format: 'h5ad').call
  end

  def array(dtype: 'float64', **flags)
    { 'type' => 'array', 'shape' => [4, 2], 'dtype' => dtype, 'dtype_kind' => dtype == 'str' ? 'U' : dtype[0],
      'has_inf' => false, 'has_nan' => false, 'all_nan' => false }.merge(flags.transform_keys(&:to_s))
  end

  # Release review B6, on the obsm of repro/standards_reviewer/edge.h5ad.
  test 'X_ keys, dtype kind, all-NaN arrays and non-array obsm values are rejected' do
    result = h5ad_embeddings({
                               'X_allnan' => array(has_nan: true, all_nan: true),
                               'X_sparse' => { 'type' => 'csr_matrix', 'shape' => [4, 2] },
                               'X_spatial' => array,
                               'X_str' => array(dtype: 'str'),
                               'X_1bad' => array,
                               'X_umap' => array(has_nan: true)
                             }, obsp: {}, varm: {}, varp: {})
    messages = result[:errors].to_h { |entry| [entry[:field], entry[:message]] }

    assert_equal "obsm['X_allnan'] MUST NOT contain only NaN values", messages['obsm/X_allnan']
    assert_equal "obsm['X_sparse'] MUST be a numpy.ndarray, found csr_matrix", messages['obsm/X_sparse']
    assert_match(/X_spatial: the \{suffix\} of an X_\{suffix\} embedding MUST NOT be "spatial"/, messages['obsm/X_spatial'])
    assert_match(/MUST have a numpy dtype kind of "f", "i" or "u", found str/, messages['obsm/X_str'])
    assert_match(/X_1bad: the \{suffix\} of an X_\{suffix\} embedding MUST start with a letter/, messages['obsm/X_1bad'])
    refute messages.key?('obsm/X_umap')
    assert(result[:errors].all? { |entry| entry[:field].start_with?('obsm/') })
    assert_empty result[:warnings]
  end

  test 'obsp, varm and varp values must not be empty; older extracts are not verified' do
    result = h5ad_embeddings({}, obsp: { 'empty' => { 'type' => 'csr_matrix', 'shape' => [4, 4], 'size' => 0 },
                                         'distances' => { 'type' => 'csr_matrix', 'shape' => [4, 4], 'size' => 6 } },
                                 varm: { 'PCs' => { 'type' => 'array', 'shape' => [0, 0], 'size' => 0 } }, varp: nil)
    assert_equal %w[obsp/empty varm/PCs], result[:errors].map { |entry| entry[:field] }.sort
    assert_match(/obsp\['empty'\] is empty \(size 0, shape 4 x 4\): the size of a value in obsp MUST NOT be zero/,
                 result[:errors].find { |entry| entry[:field] == 'obsp/empty' }[:message])

    stale = h5ad_embeddings({ 'X_umap' => { 'shape' => [4, 2], 'dtype' => 'float32', 'has_inf' => false, 'has_nan' => true } })
    assert_empty stale[:errors]
    assert_equal ['obsm/X_umap', 'obsp'], stale[:warnings].map { |entry| entry[:field] }.sort
  end
end
