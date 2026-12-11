# frozen_string_literal: true

require 'test_helper'
require 'tempfile'
require 'minitest/mock'
require_relative '../services/compliance_fragments_test_helpers'

# Dataset uploads of the standalone file check (/compliance/file-check) through /fus/upload_chunk and
# /fus/upload_status, as isolated_compliance_controller.js makes them: refusals answered as JSON, and the resume
# lookup the page makes before each run. ComplianceFragmentsTestHelpers creates the compliance_file_check upload
# type inside a transaction rolled back in teardown.
class ComplianceFileCheckUploadTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include ComplianceFragmentsTestHelpers

  # FusController#upload_chunk resumes at chunk_index * 5 MiB, the page's chunk size.
  CHUNK_SIZE = 5 * 1024 * 1024

  setup do
    clear_enqueued_jobs
  end

  teardown do
    clear_enqueued_jobs
  end

  def post_chunk!(filename:, data:, chunk_index:, total_chunks:, file_size:, fu_id: nil,
                  upload_type_name: 'compliance_file_check', extra: {})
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
    params.merge!(extra)
    IsolatedComplianceStatusStore.stub(:write, true) do
      post '/fus/upload_chunk', params: params
    end
    JSON.parse(response.body)
  ensure
    file&.close!
  end

  # Sends the chunks from from_chunk on, as the page does; returns the last response.
  def upload_in_chunks!(filename, content, fu_id: nil, from_chunk: 0)
    total_chunks = (content.bytesize.to_f / CHUNK_SIZE).ceil
    body = nil
    (from_chunk...total_chunks).each do |index|
      body = post_chunk!(filename: filename, data: content.byteslice(index * CHUNK_SIZE, CHUNK_SIZE),
                         chunk_index: index, total_chunks: total_chunks, file_size: content.bytesize, fu_id: fu_id)
      assert_response :success
      fu_id = body['fu_id']
    end
    body
  end

  # The lookup the page makes before uploading (run() starts without an upload id).
  def resume_lookup(filename)
    get '/fus/upload_status', params: { filename: filename, upload_type_name: 'compliance_file_check' }
    assert_response :success
    JSON.parse(response.body)
  end

  def two_chunk_content(fill = 'a')
    (fill * CHUNK_SIZE) + 'last-chunk'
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

  # ----------------------------------------------------------------------------------------------- re-runs

  # The call the page makes when the lookup offers the same file already uploaded whole.
  def queue_check!(fu_id, extra = {})
    IsolatedComplianceStatusStore.stub(:write, true) do
      post '/fus/queue_compliance_check',
           params: { fu_id: fu_id, schema_id: 'scfair_7_1_0', upload_type_name: 'compliance_file_check' }.merge(extra)
    end
    JSON.parse(response.body)
  end

  test 're-running a finished upload queues a new check on it without sending the file again' do
    content = two_chunk_content
    first = upload_in_chunks!('atac.h5ad', content)
    assert first['task_id'].present?
    first_fu = Fu.find(first['fu_id'])
    assert_equal 'validating', first_fu.status

    # Offered by name (not another .h5ad file) while its check runs and after it, as complete and whole.
    assert_equal false, resume_lookup('other.h5ad')['exists']
    first_fu.update!(status: 'validated')
    status = resume_lookup('atac.h5ad')
    assert_equal [true, first_fu.id, true], status.values_at('exists', 'fu_id', 'complete')
    assert_equal 'atac.h5ad', status['filename']
    assert_equal [content.bytesize, content.bytesize], status.values_at('size', 'total_size')

    # The old page resumed it at its last chunk, which upload_chunk skips (the file is already whole): the run
    # ended with "Upload finished without validation task id". It now asks for a new check on the same upload.
    second = nil
    assert_no_difference -> { Fu.count } do
      assert_enqueued_with(job: IsolatedComplianceValidationJob) { second = queue_check!(first_fu.id) }
    end
    assert_response :success
    assert second['task_id'].present?
    refute_equal first['task_id'], second['task_id']
    assert_equal [first_fu.id, true, true], second.values_at('fu_id', 'complete', 'reused_upload')
    assert_equal [second['task_id'], 'validating'], first_fu.reload.values_at(:compliance_task_id, :status)
    assert_equal content, File.binread(first_fu.file_path.to_s), 'The upload is left as it was'
  end

  test 're-running a finished upload with its uploaded fragments file names both' do
    dataset = upload_in_chunks!('atac.h5ad', 'h5ad-bytes')
    fragments = post_chunk!(filename: 'atac_fragments.tsv.gz', data: 'frag-bytes', chunk_index: 0, total_chunks: 1,
                            file_size: 10, extra: { compliance_input: 'fragments' })
    assert_response :success
    fragments_fu = Fu.find(fragments['fu_id'])

    body = queue_check!(dataset['fu_id'], fragments_fu_id: fragments_fu.id)
    assert_response :success
    assert_equal 'atac_fragments.tsv.gz', body['fragments_filename']
    assert_equal fragments_fu.id, fragments_fu_for(body['task_id'])&.id
  end

  test 'a new check is queued only on a whole dataset upload of this actor' do
    content = two_chunk_content('c')
    started = post_chunk!(filename: 'atac.h5ad', data: content.byteslice(0, CHUNK_SIZE), chunk_index: 0,
                          total_chunks: 2, file_size: content.bytesize)
    assert_response :success
    assert_no_enqueued_jobs do
      body = queue_check!(started['fu_id'])
      assert_response :unprocessable_entity
      assert_equal 'The upload is incomplete: upload the file again', body['error']

      queue_check!(0)
      assert_response :not_found

      fragments = post_chunk!(filename: 'atac_fragments.tsv.gz', data: 'frag-bytes', chunk_index: 0, total_chunks: 1,
                              file_size: 10, extra: { compliance_input: 'fragments' })
      assert fragments['complete']
      queue_check!(fragments['fu_id'])
      assert_response :not_found, 'A fragments file is not a dataset'

      other = Fu.create!(upload_file_name: 'input_file.h5ad', upload_file_size: 1, name: 'atac.h5ad',
                         status: 'validated', upload_type: @upload_type_id, user_id: nil, project_key: 'another-sandbox')
      queue_check!(other.id)
      assert_response :not_found, "Another actor's upload"
    end
  end

  test 'an unfinished upload is resumed only by a run on the same file name' do
    content = two_chunk_content('b')
    started = post_chunk!(filename: 'atac.h5ad', data: content.byteslice(0, CHUNK_SIZE), chunk_index: 0,
                          total_chunks: 2, file_size: content.bytesize)
    assert_response :success
    assert_equal false, started['complete']

    # The stored name keeps only the extension (input_file.h5ad): another .h5ad file must not resume into it.
    assert_equal false, resume_lookup('other.h5ad')['exists']

    status = resume_lookup('atac.h5ad')
    assert_equal true, status['exists']
    assert_equal started['fu_id'], status['fu_id']
    assert_equal false, status['complete']
    assert_equal 'atac.h5ad', status['filename']
    assert_equal CHUNK_SIZE, status['size']
    assert_equal content.bytesize, status['total_size']

    finished = upload_in_chunks!('atac.h5ad', content, fu_id: status['fu_id'], from_chunk: 1)
    assert finished['task_id'].present?
    assert_equal started['fu_id'], finished['fu_id']
    assert_equal content, File.binread(Fu.find(finished['fu_id']).file_path.to_s)
  end
end
