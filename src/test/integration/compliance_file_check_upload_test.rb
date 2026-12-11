# frozen_string_literal: true

require 'test_helper'
require 'tempfile'
require 'minitest/mock'
require_relative '../services/compliance_fragments_test_helpers'

# Dataset uploads of the standalone file check (/compliance/file-check) through /fus/upload_chunk, as
# isolated_compliance_controller.js makes them: refusals answered as JSON. ComplianceFragmentsTestHelpers creates
# the compliance_file_check upload type inside a transaction rolled back in teardown.
class ComplianceFileCheckUploadTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include ComplianceFragmentsTestHelpers

  setup do
    clear_enqueued_jobs
  end

  teardown do
    clear_enqueued_jobs
  end

  def post_chunk!(filename:, data:, chunk_index:, total_chunks:, file_size:, fu_id: nil,
                  upload_type_name: 'compliance_file_check')
    file = Tempfile.new('chunk')
    file.binmode
    file.write(data)
    file.rewind
    params = {
      filename: filename,
      chunk: Rack::Test::UploadedFile.new(file.path, 'application/octet-stream'),
      chunk_index: chunk_index,
      total_chunks: total_chunks,
      file_size: file_size,
      upload_type_name: upload_type_name,
      schema_id: 'scfair_7_1_0'
    }
    params[:fu_id] = fu_id if fu_id
    IsolatedComplianceStatusStore.stub(:write, true) do
      post '/fus/upload_chunk', params: params
    end
    JSON.parse(response.body)
  ensure
    file&.close!
  end

  # ------------------------------------------------------------------------------------------------- refusals

  test 'a dataset upload with a refused name, size or upload type gets a 422 JSON error' do
    assert_no_difference -> { Fu.count } do
      body = post_chunk!(filename: 'matrix.csv', data: 'x', chunk_index: 0, total_chunks: 1, file_size: 1)
      assert_response :unprocessable_entity
      assert_equal ComplianceFileCheckQueueService::UNSUPPORTED_FORMAT_ERROR_CODE, body['error_code']
      assert_equal ComplianceFileCheckQueueService.unsupported_format_error_message, body['error']

      body = post_chunk!(filename: 'atac.h5ad', data: 'x', chunk_index: 0, total_chunks: 1, file_size: 0)
      assert_response :unprocessable_entity
      assert_match(/\AInvalid file size/, body['error'])
      refute body.key?('error_code')

      body = post_chunk!(filename: 'atac.h5ad', data: 'x', chunk_index: 0, total_chunks: 1, file_size: 1,
                         upload_type_name: 'no_such_type')
      assert_response :unprocessable_entity
      assert_equal 'Unknown upload type: no_such_type', body['error']
    end
  end
end
