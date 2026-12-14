# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

# schema.md schema_reference: "This MUST be a valid schema URL e.g. the current one": any published
# scFAIR schema URL passes, anything else is an error.
class ScfairSchemaReferenceEvaluatorTest < TestBaseWithoutFixtures
  REFERENCE_URL = 'https://github.com/scFAIR/scFAIR_schema/blob/main/schema/7.1.0/schema.md'
  OLD_REPOSITORY_URL = 'https://github.com/scFAIR/scFAIR/blob/main/schema/7.1.0/schema.md'

  test 'passes when schema_reference is the current schema URL' do
    result = Scfair::SchemaReferenceEvaluator.call(
      file_reference: REFERENCE_URL,
      reference_url: REFERENCE_URL,
      format: 'h5ad'
    )

    assert_empty result[:errors]
    assert_empty result[:warnings]
    assert_equal 'passed', result[:valid_checks].first[:status]
    assert_equal 'uns/schema_reference', result[:valid_checks].first[:field]
  end

  test 'the current URL is the rules.yaml source_url used by the fix form' do
    assert_equal REFERENCE_URL, Scfair::Rules.schema_hash[:source_url]
    assert_equal REFERENCE_URL, Scfair::Rules.fix_form_auto_fill_value('schema_reference')
  end

  test 'passes the published URLs under the former repository name, and a trailing slash' do
    [OLD_REPOSITORY_URL, 'https://github.com/scFAIR/scFAIR/edit/main/schema/7.1.0/schema.md', "#{REFERENCE_URL}/"].each do |url|
      result = Scfair::SchemaReferenceEvaluator.call(file_reference: url, reference_url: REFERENCE_URL, format: 'h5ad')

      assert_empty result[:errors], url
      assert_equal 'passed', result[:valid_checks].first[:status], url
    end
  end

  test 'passes the page at the release tag, with "+" or "%2B"' do
    ['https://github.com/scFAIR/scFAIR_schema/blob/7.1.0+scfair1.0/schema/7.1.0/schema.md',
     'https://github.com/scFAIR/scFAIR_schema/blob/7.1.0%2Bscfair1.0/schema/7.1.0/schema.md'].each do |url|
      result = Scfair::SchemaReferenceEvaluator.call(file_reference: url, reference_url: REFERENCE_URL, format: 'h5ad')

      assert_empty result[:errors], url
      assert_equal 'passed', result[:valid_checks].first[:status], url
    end
    # Another tag is not a published reference of this release.
    other = 'https://github.com/scFAIR/scFAIR_schema/blob/7.1.0+scfair2.0/schema/7.1.0/schema.md'
    refute_empty Scfair::SchemaReferenceEvaluator.call(file_reference: other, reference_url: REFERENCE_URL, format: 'h5ad')[:warnings]
  end

  test 'warns when schema_reference is not a published schema URL' do
    wrong_url = 'https://github.com/scFAIR/scFAIR_schema/edit/main/schema/7.1.0/schema.md'
    result = Scfair::SchemaReferenceEvaluator.call(
      file_reference: wrong_url,
      reference_url: REFERENCE_URL,
      format: 'h5ad'
    )

    assert_empty result[:errors]
    assert_equal 1, result[:warnings].size
    assert_equal 'warning', result[:valid_checks].first[:status]
    assert_match(/is not a published scFAIR schema URL/, result[:warnings].first[:message])
  end

  test 'warns on the CELLxGENE schema URL' do
    cellxgene = 'https://github.com/chanzuckerberg/single-cell-curation/blob/main/schema/7.1.0/schema.md'
    result = Scfair::SchemaReferenceEvaluator.call(file_reference: cellxgene, reference_url: REFERENCE_URL, format: 'h5ad')

    assert_empty result[:errors]
    assert_equal 'warning', result[:valid_checks].first[:status]
  end

  test 'warns on a malformed value' do
    result = Scfair::SchemaReferenceEvaluator.call(file_reference: 'scFAIR 7.1.0', reference_url: REFERENCE_URL, format: 'h5ad')

    assert_empty result[:errors]
    assert_equal 1, result[:warnings].size
  end

  test 'uses loom field path for loom format' do
    result = Scfair::SchemaReferenceEvaluator.call(
      file_reference: REFERENCE_URL,
      reference_url: REFERENCE_URL,
      format: 'loom'
    )

    assert_equal '/attrs/schema_reference', result[:valid_checks].first[:field]
  end

  test 'returns nothing when schema_reference is missing' do
    result = Scfair::SchemaReferenceEvaluator.call(
      file_reference: nil,
      reference_url: REFERENCE_URL,
      format: 'h5ad'
    )

    assert_empty result[:errors]
    assert_empty result[:warnings]
    assert_empty result[:valid_checks]
  end
end
