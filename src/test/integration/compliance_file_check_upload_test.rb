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
  include Devise::Test::IntegrationHelpers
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

  # The lookup by name (the file-check page now asks by the upload id it recorded for the same file).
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

  # ----------------------------------------------------------------------------------------- chunk positions

  test 'a chunk that would make the file larger than its declared size is refused' do
    content = two_chunk_content('d')
    started = post_chunk!(filename: 'atac.h5ad', data: content.byteslice(0, CHUNK_SIZE), chunk_index: 0,
                          total_chunks: 2, file_size: content.bytesize)
    assert_response :success
    path = Fu.find(started['fu_id']).file_path.to_s

    body = post_chunk!(filename: 'atac.h5ad', data: 'x' * 100, chunk_index: 1, total_chunks: 2,
                       file_size: content.bytesize, fu_id: started['fu_id'])
    assert_response :unprocessable_entity
    assert_equal "Invalid chunk: it would make the file larger than its declared size (#{content.bytesize} bytes)",
                 body['error']
    assert_equal CHUNK_SIZE, File.size(path)

    # A chunk past the declared end, or longer than a chunk, is refused before an upload is created.
    assert_no_difference -> { Fu.count } do
      post_chunk!(filename: 'other.h5ad', data: 'x', chunk_index: 3, total_chunks: 2, file_size: content.bytesize)
      assert_response :unprocessable_entity
      body = post_chunk!(filename: 'other.h5ad', data: 'x' * (CHUNK_SIZE + 1), chunk_index: 0, total_chunks: 2,
                         file_size: (2 * CHUNK_SIZE) + 10)
      assert_response :unprocessable_entity
      assert_equal "Invalid chunk: a chunk is at most #{CHUNK_SIZE} bytes", body['error']
    end
  end

  test 'a chunk sent after a lost one is refused with the chunk to resend from' do
    content = ('a' * CHUNK_SIZE) + ('b' * CHUNK_SIZE) + 'tail'
    started = post_chunk!(filename: 'atac.h5ad', data: content.byteslice(0, CHUNK_SIZE), chunk_index: 0,
                          total_chunks: 3, file_size: content.bytesize)
    fu = Fu.find(started['fu_id'])
    path = fu.file_path.to_s
    send_last = lambda do
      post_chunk!(filename: 'atac.h5ad', data: 'tail', chunk_index: 2, total_chunks: 3, file_size: content.bytesize,
                  fu_id: fu.id)
    end

    # Chunk 1 was lost: chunk 2 used to be appended where chunk 1 goes.
    body = send_last.call
    assert_response :conflict
    assert_equal [fu.id, 1, CHUNK_SIZE, false],
                 body.values_at('fu_id', 'resume_chunk_index', 'uploaded_size', 'complete')
    assert_equal 'Upload out of sync: resend the file from chunk 1', body['error']
    assert_equal CHUNK_SIZE, File.size(path)

    # A file that ends inside a chunk is cut back to its last whole chunk.
    File.open(path, 'ab') { |f| f.write('b' * 100) }
    body = send_last.call
    assert_response :conflict
    assert_equal [1, CHUNK_SIZE], body.values_at('resume_chunk_index', 'uploaded_size')
    assert_equal CHUNK_SIZE, File.size(path)

    # The page resends from there.
    finished = upload_in_chunks!('atac.h5ad', content, fu_id: fu.id, from_chunk: 1)
    assert finished['task_id'].present?
    assert_equal content, File.binread(path)
    assert_equal Digest::SHA256.hexdigest(content), fu.reload.content_sha256
  end

  test 'a chunk written in part is written again when resent' do
    content = two_chunk_content('e')
    started = post_chunk!(filename: 'atac.h5ad', data: content.byteslice(0, CHUNK_SIZE), chunk_index: 0,
                          total_chunks: 2, file_size: content.bytesize)
    fu = Fu.find(started['fu_id'])
    File.open(fu.file_path.to_s, 'ab') { |f| f.write('last-') } # the connection dropped inside the last chunk
    assert_equal CHUNK_SIZE + 5, resume_lookup('atac.h5ad')['size']

    # It used to be skipped (the file was "ahead"), and the upload never completed.
    finished = upload_in_chunks!('atac.h5ad', content, fu_id: fu.id, from_chunk: 1)
    assert finished['task_id'].present?
    assert_equal content, File.binread(fu.file_path.to_s)
    assert_equal Digest::SHA256.hexdigest(content), fu.reload.content_sha256
  end

  # ---------------------------------------------------------------------------------------- unfinished uploads

  # The first chunk of a two-chunk upload, left unfinished.
  def start_upload!(filename)
    post_chunk!(filename: filename, data: 'x' * 10, chunk_index: 0, total_chunks: 2, file_size: CHUNK_SIZE + 10)
  end

  def make_idle!(fu, since)
    fu.update_columns(updated_at: since)
    File.utime(since.to_time, since.to_time, fu.file_path.to_s)
  end

  test 'a guest session or a user has at most three unfinished uploads' do
    max = ComplianceUnfinishedUploads::MAX_PER_ACTOR
    started = (1..max).map do |i|
      start_upload!("data#{i}.h5ad").tap { assert_response :success }
    end
    assert_no_difference -> { Fu.count } do
      body = start_upload!('one_more.h5ad')
      assert_response :unprocessable_entity
      assert_equal "You already have #{max} unfinished file-check uploads: finish one of them (run the check " \
                   'again on the same file to resume it) or start again in an hour', body['error']
    end

    # Resuming one of them is not a new upload.
    post_chunk!(filename: 'data1.h5ad', data: 'x' * 10, chunk_index: 0, total_chunks: 2, file_size: CHUNK_SIZE + 10,
                fu_id: started.first['fu_id'])
    assert_response :success

    # One of its uploads idle for an hour makes room, and is deleted with its file.
    idle = Fu.find(started.last['fu_id'])
    make_idle!(idle, 2.hours.ago)
    start_upload!('one_more.h5ad')
    assert_response :success
    refute Fu.exists?(idle.id)
    refute File.exist?(idle.global_upload_dir.to_s)

    # Another guest session and a signed-in user have their own.
    reset!
    start_upload!('data1.h5ad')
    assert_response :success
    sign_in User.create!(email: "cfu_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    max.times do |i|
      start_upload!("user#{i}.h5ad")
      assert_response :success
    end
    start_upload!('user_more.h5ad')
    assert_response :unprocessable_entity
  end

  test 'an idle unfinished upload is kept while its actor is under the limit' do
    idle = Fu.find(start_upload!('data1.h5ad')['fu_id'])
    make_idle!(idle, 2.hours.ago)
    start_upload!('data2.h5ad')
    assert_response :success
    assert Fu.exists?(idle.id), 'Resumable until it is a day old'
  end

  test 'guest sessions from one address have at most ten unfinished uploads together' do
    first = Fu.find(start_upload!('atac.h5ad')['fu_id'])
    assert first.creator_ip.present?
    (ComplianceUnfinishedUploads::MAX_PER_GUEST_IP - 1).times do |i|
      Fu.create!(upload_file_name: 'input_file.h5ad', upload_file_size: CHUNK_SIZE + 10, name: "d#{i}.h5ad",
                 status: 'uploading', upload_type: @upload_type_id, user_id: nil, project_key: "other-session-#{i}",
                 creator_ip: first.creator_ip)
    end
    body = start_upload!('other.h5ad')
    assert_response :unprocessable_entity
    assert_equal 'Too many unfinished file-check uploads from this address: finish one of them or try again later',
                 body['error']

    sign_in User.create!(email: "cfu_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    start_upload!('other.h5ad')
    assert_response :success, 'A signed-in user is counted on their own'
  end

  test 'unfinished uploads idle for a day are deleted with their files every hour' do
    old = Fu.find(start_upload!('old.h5ad')['fu_id'])
    recent = Fu.find(start_upload!('recent.h5ad')['fu_id'])
    written_recently = Fu.find(start_upload!('slow.h5ad')['fu_id'])
    finished = Fu.create!(upload_file_name: 'input_file.h5ad', upload_file_size: 1, name: 'done.h5ad',
                          status: 'validated', upload_type: @upload_type_id, user_id: nil, project_key: 'some-session')
    two_days_ago = 2.days.ago
    make_idle!(old, two_days_ago)
    # A chunk appends to the file without saving the Fu: the file was written a minute ago.
    written_recently.update_columns(updated_at: two_days_ago)
    finished.update_columns(updated_at: two_days_ago)

    assert_equal 1, ComplianceUnfinishedUploads.expire!
    refute Fu.exists?(old.id)
    refute File.exist?(old.global_upload_dir.to_s)
    assert Fu.exists?(recent.id)
    assert File.exist?(recent.file_path.to_s)
    assert Fu.exists?(written_recently.id)
    assert Fu.exists?(finished.id)

    recurring = YAML.load_file(Rails.root.join('config/recurring.yml'))
    %w[production development].each do |env|
      assert_equal 'ComplianceUnfinishedUploads.expire!',
                   recurring.dig(env, 'expire_unfinished_compliance_uploads', 'command')
    end
  end

  # ------------------------------------------------------------------------------------------- schema id

  test 'an unknown schema is refused before a file is uploaded, downloaded or checked' do
    message = "Unknown scFAIR schema 'no_such_schema'"
    finished = upload_in_chunks!('atac.h5ad', 'h5ad-bytes')
    url = "https://example.com/#{SecureRandom.hex(4)}/atac.h5ad"

    assert_no_enqueued_jobs do
      assert_no_difference -> { Fu.count } do
        body = post_chunk!(filename: 'other.h5ad', data: 'x', chunk_index: 0, total_chunks: 1, file_size: 1,
                           extra: { schema_id: 'no_such_schema' })
        assert_response :unprocessable_entity
        assert_equal message, body['error']

        body = queue_check!(finished['fu_id'], schema_id: 'no_such_schema')
        assert_response :unprocessable_entity
        assert_equal message, body['error']

        OutboundUrlGuard.stub(:resolve, ->(_host) { ['93.184.215.14'] }) do
          IsolatedComplianceStatusStore.stub(:write, true) do
            post compliance_file_check_create_path, params: { source: 'url', data_url: url, schema_id: 'no_such_schema' },
                                                    headers: { 'HTTP_ACCEPT' => 'application/json' }
            assert_response :unprocessable_entity
            assert_equal message, JSON.parse(response.body)['error']

            get '/api/compliance/checks', params: { source_url: url, schema_id: 'no_such_schema' }
            assert_response :unprocessable_entity
            assert_equal message, JSON.parse(response.body)['error']
          end
        end
      end
    end
  end
end
