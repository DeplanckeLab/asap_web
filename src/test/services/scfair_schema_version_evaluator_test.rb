# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

# schema.md schema_version: "This MUST be a valid schema version e.g. the current one": any published
# scFAIR version passes, anything else is a warning.
class ScfairSchemaVersionEvaluatorTest < TestBaseWithoutFixtures
  EXPECTED = '7.1.0+scfair1.0'

  test 'passes when file version is the current identifier' do
    result = Scfair::SchemaVersionEvaluator.call(
      file_version: EXPECTED,
      expected_identifier: EXPECTED,
      format: 'h5ad'
    )

    assert_empty result[:errors]
    assert_empty result[:warnings]
    assert_equal 1, result[:valid_checks].size
    assert_equal 'passed', result[:valid_checks].first[:status]
    assert_match(/schema_version is the current scFAIR schema version \(7\.1\.0\+scfair1\.0\)/, result[:valid_checks].first[:message])
  end

  test 'published versions come from rules.yaml schema.published_versions' do
    assert_includes Scfair::Rules.schema_hash[:published_versions], EXPECTED
  end

  test 'passes an earlier published version' do
    result = Scfair::SchemaVersionEvaluator.call(
      file_version: '7.1.0+scfair0.9',
      expected_identifier: EXPECTED,
      format: 'h5ad',
      accepted_identifiers: ['7.1.0+scfair0.9', EXPECTED]
    )

    assert_empty result[:errors]
    assert_equal 'passed', result[:valid_checks].first[:status]
    assert_match(/is a published scFAIR schema version \(current: 7\.1\.0\+scfair1\.0\)/, result[:valid_checks].first[:message])
  end

  test 'warns when file version is the CELLxGENE numeric schema version' do
    result = Scfair::SchemaVersionEvaluator.call(
      file_version: '7.1.0',
      expected_identifier: EXPECTED,
      format: 'h5ad'
    )

    assert_empty result[:errors]
    assert_equal 1, result[:warnings].size
    assert_equal 'uns/schema_version', result[:warnings].first[:field]
    assert_equal 'warning', result[:valid_checks].first[:status]
    assert_match(/schema_version "7\.1\.0" is not a published scFAIR schema version/, result[:warnings].first[:message])
  end

  test 'passes the earlier published version 7.1.0_scfair (required by schema.md Feb-Jun 2026)' do
    result = Scfair::SchemaVersionEvaluator.call(
      file_version: '7.1.0_scfair',
      expected_identifier: EXPECTED,
      format: 'loom'
    )

    assert_empty result[:errors]
    assert_equal 'passed', result[:valid_checks].first[:status]
  end

  test 'warns on an unpublished scFAIR-like version' do
    result = Scfair::SchemaVersionEvaluator.call(
      file_version: '7.1.0+scfair2.0',
      expected_identifier: EXPECTED,
      format: 'loom'
    )

    assert_empty result[:errors]
    assert_equal 1, result[:warnings].size
    assert_equal '/attrs/schema_version', result[:warnings].first[:field]
    assert_match(/schema_version "7\.1\.0\+scfair2\.0" is not a published scFAIR schema version/, result[:warnings].first[:message])
  end

  test 'warns when major version is lower' do
    result = Scfair::SchemaVersionEvaluator.call(
      file_version: '5.2.0',
      expected_identifier: EXPECTED,
      format: 'h5ad'
    )

    assert_empty result[:errors]
    assert_equal 1, result[:warnings].size
    assert_equal 'warning', result[:valid_checks].first[:status]
  end

  test 'returns nothing when schema_version is missing' do
    result = Scfair::SchemaVersionEvaluator.call(
      file_version: nil,
      expected_identifier: EXPECTED,
      format: 'h5ad'
    )

    assert_empty result[:errors]
    assert_empty result[:warnings]
    assert_empty result[:valid_checks]
  end
end
