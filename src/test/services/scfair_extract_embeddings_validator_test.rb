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
end
