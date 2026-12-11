# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'

ENV['ASAP_RUN_CONTAINER'] ||= 'asap_run_test'

# Values read from an uploaded file are echoed in the report (messages such as "found #{value.inspect}", the values
# listed with checks): a huge uns string must come back cut, while validators still see it whole.
class ScfairEchoCapTest < TestBaseWithoutFixtures
  EXTRACT = Rails.root.join('test/fixtures/files/scfair/minimal_extract_h5ad.json')

  test 'a long quoted value is cut inside the message, and a long message at its limit' do
    message = "uns/citation MUST be a DOI URL (found \"#{'x' * 100_000}\")"
    capped = Scfair::EchoCap.message(message)
    assert_operator capped.length, :<, 300
    assert capped.start_with?("uns/citation MUST be a DOI URL (found \"#{'x' * 200}...\" (100000 characters))")

    long = "#{'word ' * 1_000}end"
    assert_equal "#{long[0, 2_000]}... (message cut at 2000 characters)", Scfair::EchoCap.message(long)
    assert_equal 'short "value"', Scfair::EchoCap.message('short "value"')
    assert_equal [{ field: 'f', message: 'ok' }, { 'message' => "\"#{'y' * 200}...\" (300 characters)" }],
                 Scfair::EchoCap.issues([{ field: 'f', message: 'ok' }, { 'message' => "\"#{'y' * 300}\"" }])
  end

  test 'a file-check report quotes a huge uns value cut, in its messages and its stored values' do
    extract = JSON.parse(File.read(EXTRACT))
    extract['uns']['citation'] = { 'type' => 'string', 'value' => "https://example.com/#{'c' * 200_000}" }
    extract['file_inventory']['uns']['top_level_keys'] << 'citation'
    extract['file_inventory']['uns']['entries']['citation'] = { 'kind' => 'scalar', 'size' => 1, 'utf8' => true }
    extract['uns']['title'] = { 'type' => 'string', 'value' => 'T' * 300_000 }
    service = Object.new
    service.define_singleton_method(:extract) { extract }

    result = ScfairMinimalExtractService.stub(:new, service) do
      Scfair::ComplianceValidationCore.call(file_path: '/tmp/upload/input_file.h5ad', schema_id: 'scfair_7_1_0', logger: nil)
    end

    messages = (result[:errors] + result[:warnings] + result[:valid_checks]).map { |issue| issue[:message].to_s }
    citation = messages.find { |m| m.include?('https://example.com/ccc') }
    assert citation, 'The citation check quotes the value'
    assert_operator citation.length, :<, 2_100
    assert_operator messages.map(&:length).max, :<=, 2_100
    title = Array(result[:field_values]['uns/title']).first
    assert_equal "#{'T' * 2_000}... (300000 characters)", title
  end
end
