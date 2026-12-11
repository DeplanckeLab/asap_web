# frozen_string_literal: true

require_relative '../services/test_base_without_fixtures'
require_relative '../services/compliance_fragments_test_helpers'

# A stored standalone check is reused for a request only when both ran with the same fragments file URL, or
# both without a fragments file.
class StandaloneComplianceCheckFragmentsTest < TestBaseWithoutFixtures
  include ComplianceFragmentsTestHelpers

  def record!(source_url:, fragments: nil, validated_at: Time.current)
    StandaloneComplianceCheckRecorder.record_completed!(
      task_id: SecureRandom.uuid,
      result: fake_validation_result.merge(validated_at: validated_at.iso8601),
      filename: 'atac.h5ad',
      schema_id: 'scfair_7_1_0',
      source_url: source_url,
      fragments: fragments
    )
  end

  test 'the recorder stores the fragments file input with completed and failed checks' do
    completed = record!(source_url: 'https://example.com/a.h5ad',
                        fragments: { url: 'https://example.com/f.tsv.bgz', filename: 'f.tsv.bgz' })
    assert_equal({ 'url' => 'https://example.com/f.tsv.bgz', 'filename' => 'f.tsv.bgz' },
                 completed.result_json[StandaloneComplianceCheck::FRAGMENTS_INPUT_KEY])
    assert_equal 'https://example.com/f.tsv.bgz', completed.fragments_url

    failed = StandaloneComplianceCheckRecorder.record_failed!(
      task_id: SecureRandom.uuid, error_message: 'Fragments file: Remote file is too large',
      source_url: 'https://example.com/a.h5ad', fragments: { url: 'https://example.com/f.tsv.bgz', filename: 'f.tsv.bgz' }
    )
    assert_equal 'https://example.com/f.tsv.bgz', failed.fragments_url

    without = record!(source_url: 'https://example.com/b.h5ad')
    refute without.result_json.key?(StandaloneComplianceCheck::FRAGMENTS_INPUT_KEY)
    assert_nil without.fragments_url
  end

  test 'latest_matching keys on the fragments file URL as well as the source URL' do
    url = "https://example.com/#{SecureRandom.hex(4)}/atac.h5ad"
    fragments_a = 'https://example.com/a.tsv.bgz'
    plain = record!(source_url: url, validated_at: 3.minutes.ago)
    with_a = record!(source_url: url, fragments: { url: fragments_a, filename: 'a.tsv.bgz' }, validated_at: 2.minutes.ago)
    uploaded = record!(source_url: url, fragments: { filename: 'up.tsv.bgz' }, validated_at: 1.minute.ago)

    assert_equal plain, StandaloneComplianceCheck.latest_matching(source_url: url).first
    assert_equal with_a, StandaloneComplianceCheck.latest_matching(source_url: url, fragments_url: fragments_a).first
    assert_nil StandaloneComplianceCheck.latest_matching(source_url: url, fragments_url: 'https://example.com/b.tsv.bgz').first
    # A check that had a fragments file (even uploaded, without URL) is not the result of a request without one.
    refute_includes StandaloneComplianceCheck.latest_matching(source_url: url).to_a, uploaded
  end
end
