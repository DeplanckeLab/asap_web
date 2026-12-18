# frozen_string_literal: true

require_relative '../services/test_base_without_fixtures'
require 'tmpdir'
require 'fileutils'
require 'minitest/mock'

class IsolatedComplianceUrlDownloadJobTest < TestBaseWithoutFixtures
  include ActiveJob::TestHelper

  setup do
    clear_enqueued_jobs
    clear_performed_jobs
    @tmp_root = Dir.mktmpdir('isolated-compliance-url')
    @previous_upload_data_dir = ENV['UPLOAD_DATA_DIR']
    ENV['UPLOAD_DATA_DIR'] = File.join(@tmp_root, 'fus')
    FileUtils.mkdir_p(ENV['UPLOAD_DATA_DIR'])
    @upload_type_id = UploadType.id_for('compliance_file_check')
    skip 'compliance_file_check upload type missing' if @upload_type_id.blank?
  end

  teardown do
    ENV['UPLOAD_DATA_DIR'] = @previous_upload_data_dir
    FileUtils.rm_rf(@tmp_root) if @tmp_root.present?
    clear_enqueued_jobs
    clear_performed_jobs
  end

  test 'finalize_downloaded_fu stores a guest-scoped canonical input file' do
    source_path = File.join(@tmp_root, 'downloaded.h5ad')
    File.write(source_path, 'h5ad-bytes')
    fu = register_for_test_cleanup(
      Fu.create!(
        upload_file_name: 'pending.download',
        upload_file_size: 0,
        name: 'demo.h5ad',
        status: 'downloading',
        upload_type: @upload_type_id,
        user_id: nil,
        project_key: 'abc123',
        url: 'https://example.com/path/demo.h5ad',
        compliance_schema_id: 'scfair_7_1_0',
        compliance_task_id: SecureRandom.uuid
      )
    )
    job = IsolatedComplianceUrlDownloadJob.new

    job.finalize_downloaded_fu!(fu, source_path, 'h5ad')

    fu.reload
    assert_equal 'input_file.h5ad', fu.upload_file_name
    assert_equal 'demo.h5ad', fu.name
    assert_equal 'abc123', fu.project_key
    assert_nil fu.user_id
    assert_equal 'https://example.com/path/demo.h5ad', fu.url
    assert_equal 'validating', fu.status
    assert_equal @upload_type_id, fu.upload_type
    assert File.exist?(fu.file_path.to_s)
    assert_equal 'h5ad-bytes', File.read(fu.file_path)
    assert_equal false, File.exist?(source_path)
  end

  test 'finalize_downloaded_fu keeps the .zarr.zip extension of an AnnData-Zarr archive' do
    source_path = File.join(@tmp_root, 'downloaded.zarr.zip')
    File.write(source_path, 'zip-bytes')
    fu = register_for_test_cleanup(
      Fu.create!(
        upload_file_name: 'pending.download',
        upload_file_size: 0,
        name: 'spatial.zarr.zip',
        status: 'downloading',
        upload_type: @upload_type_id,
        user_id: nil,
        project_key: 'abc123',
        url: 'https://example.com/path/spatial.zarr.zip',
        compliance_schema_id: 'scfair_7_1_0',
        compliance_task_id: SecureRandom.uuid
      )
    )

    IsolatedComplianceUrlDownloadJob.new.finalize_downloaded_fu!(fu, source_path, 'zarr.zip')

    assert_equal 'input_file.zarr.zip', fu.reload.upload_file_name
    assert File.exist?(fu.file_path.to_s)
  end

  test 'perform validates inline after download instead of enqueueing a separate job' do
    task_id = SecureRandom.uuid
    fu = register_for_test_cleanup(
      Fu.create!(
        upload_file_name: 'pending.download',
        upload_file_size: 0,
        name: 'inline.h5ad',
        status: 'downloading',
        upload_type: @upload_type_id,
        user_id: nil,
        url: 'https://example.com/inline.h5ad',
        compliance_schema_id: 'scfair_7_1_0',
        compliance_task_id: task_id,
        admin_run: true
      )
    )
    fu_id = fu.id

    downloaded = File.join(@tmp_root, "#{task_id}.download")
    File.write(downloaded, 'h5ad-bytes')

    job = IsolatedComplianceUrlDownloadJob.new
    job.define_singleton_method(:download_remote_file!) { |_tid, _url, **_opts| downloaded }
    job.define_singleton_method(:rename_downloaded_file!) do |path, tid, _fmt|
      final_path = File.join(@tmp_root, "#{tid}.h5ad")
      FileUtils.mv(path, final_path)
      final_path
    end
    job.define_singleton_method(:write_and_broadcast) { |*_args| true }

    fake_service = Object.new
    fake_service.define_singleton_method(:validate) do
      {
        valid: false,
        format: 'h5ad',
        schema_id: 'scfair_7_1_0',
        validated_at: Time.current.iso8601,
        field_values: {},
        checks_catalog: [],
        errors: [{ field: 'obs', message: 'missing' }],
        warnings: [],
        valid_checks: [],
        summary: { errors_count: 1, warnings_count: 0, valid_checks_count: 0 }
      }
    end

    ComplianceFileCheckQueueService.stub(:validate_downloaded_file!, 'h5ad') do
      ScfairComplianceService.stub(:new, ->(**_kwargs) { fake_service }) do
        IsolatedComplianceStatusStore.stub(:write, true) do
          ActionCable.server.stub(:broadcast, true) do
            job.perform(fu_id)
          end
        end
      end
    end

    assert_empty enqueued_jobs.select { |j| j[:job] == IsolatedComplianceValidationJob }
    check = StandaloneComplianceCheck.where(task_id: task_id).order(id: :desc).first
    assert check, 'Expected standalone compliance check from inline validation'
    register_for_test_cleanup(check)
    assert_equal false, check.passed
    assert_nil Fu.find_by(id: fu_id), 'Expected remote-download Fu to be deleted after inline validation'
  end
  test 'download_remote_file! refuses a file shorter than its Content-Length' do
    response = Net::HTTPOK.new('1.1', '200', 'OK')
    response['Content-Length'] = '10'
    response.define_singleton_method(:read_body) { |&blk| blk.call('1234') }
    dest = File.join(@tmp_root, 'short.download')
    job = IsolatedComplianceUrlDownloadJob.new
    job.define_singleton_method(:report_download_progress) { |*_args, **_opts| true }

    get = ->(_url, **_opts, &blk) { blk.call(response, nil, 'http://example.org/f.h5ad') }
    error = OutboundHttp.stub(:get, get) do
      assert_raises(ArgumentError) { job.send(:download_remote_file!, SecureRandom.uuid, 'http://example.org/f.h5ad', dest_path: dest) }
    end
    assert_equal 'The download was incomplete: received 4 of 10 bytes. Please try again.', error.message
  end

  # Fake OutboundHttp.get: each call takes the next answer [code, headers, chunks, error raised after the chunks]
  # and records the headers it was sent.
  def fake_ranged_get(answers, sent)
    lambda do |url, headers_for:, **_opts, &blk|
      sent << headers_for.call(url)
      code, headers, chunks, error = answers.shift
      klass = code == '206' ? Net::HTTPPartialContent : Net::HTTPOK
      res = klass.new('1.1', code, 'msg')
      headers.each { |k, v| res[k] = v }
      res.define_singleton_method(:read_body) do |&b|
        chunks.each { |c| b.call(c) }
        raise OutboundHttp::Interrupted, 'The download was interrupted' if error
      end
      blk.call(res, nil, url)
    end
  end

  def quiet_download_job
    job = IsolatedComplianceUrlDownloadJob.new
    job.define_singleton_method(:report_download_progress) { |*_args, **_opts| true }
    job.define_singleton_method(:pause_before_resume) { |_stalled| nil }
    job.define_singleton_method(:authorization_headers_for) { |_url| {} }
    job
  end

  test 'download_remote_file! resumes an interrupted download with a Range request' do
    sent = []
    answers = [
      ['200', { 'Content-Length' => '10', 'ETag' => '"v1"' }, %w[0123], true],
      ['206', { 'Content-Range' => 'bytes 4-9/10', 'Content-Length' => '6' }, %w[45 6789], false]
    ]
    dest = File.join(@tmp_root, 'resumed.download')
    OutboundHttp.stub(:get, fake_ranged_get(answers, sent)) do
      quiet_download_job.send(:download_remote_file!, SecureRandom.uuid, 'https://example.org/f.h5ad', dest_path: dest)
    end
    assert_equal '0123456789', File.binread(dest)
    assert_equal({}, sent[0])
    assert_equal({ 'Range' => 'bytes=4-', 'If-Range' => '"v1"' }, sent[1])
  end

  test 'download_remote_file! starts over when the server ignores the Range request' do
    sent = []
    answers = [
      ['200', { 'Content-Length' => '6', 'Last-Modified' => 'Mon, 01 Dec 2026 00:00:00 GMT' }, %w[abc], true],
      ['200', { 'Content-Length' => '6' }, %w[abcdef], false]
    ]
    dest = File.join(@tmp_root, 'restarted.download')
    OutboundHttp.stub(:get, fake_ranged_get(answers, sent)) do
      quiet_download_job.send(:download_remote_file!, SecureRandom.uuid, 'https://example.org/f.h5ad', dest_path: dest)
    end
    assert_equal 'abcdef', File.binread(dest)
    assert_equal 'Mon, 01 Dec 2026 00:00:00 GMT', sent[1]['If-Range']
  end

  test 'download_remote_file! refuses a resumed part of a file whose size changed' do
    answers = [
      ['200', { 'Content-Length' => '10' }, %w[0123], true],
      ['206', { 'Content-Range' => 'bytes 4-11/12' }, %w[45678901], false]
    ]
    dest = File.join(@tmp_root, 'changed.download')
    error = OutboundHttp.stub(:get, fake_ranged_get(answers, [])) do
      assert_raises(ArgumentError) do
        quiet_download_job.send(:download_remote_file!, SecureRandom.uuid, 'https://example.org/f.h5ad', dest_path: dest)
      end
    end
    assert_match(/wrong place/, error.message)
  end

  test 'download_remote_file! gives up after interruptions in a row that bring no new bytes' do
    stalled = IsolatedComplianceUrlDownloadJob::MAX_STALLED_RESUMES
    answers = [['200', { 'Content-Length' => '10' }, %w[0123], true]] +
              Array.new(stalled) { ['206', { 'Content-Range' => 'bytes 4-9/10' }, [], true] }
    dest = File.join(@tmp_root, 'stalled.download')
    sent = []
    error = OutboundHttp.stub(:get, fake_ranged_get(answers, sent)) do
      assert_raises(ArgumentError) do
        quiet_download_job.send(:download_remote_file!, SecureRandom.uuid, 'https://example.org/f.h5ad', dest_path: dest)
      end
    end
    assert_equal 'The download was interrupted', error.message
    assert_equal stalled + 1, sent.size
  end

  test 'a rerun after a worker restart resumes the partial file its sidecar describes' do
    url = 'https://example.org/f.h5ad'
    dest = File.join(@tmp_root, 'restart.download')
    File.binwrite(dest, '0123')
    File.write("#{dest}.resume.json", JSON.generate(url: url, total: 10, validator: '"v1"'))
    sent = []
    answers = [['206', { 'Content-Range' => 'bytes 4-9/10' }, %w[456789], false]]
    OutboundHttp.stub(:get, fake_ranged_get(answers, sent)) do
      quiet_download_job.send(:download_remote_file!, SecureRandom.uuid, url, dest_path: dest)
    end
    assert_equal '0123456789', File.binread(dest)
    assert_equal({ 'Range' => 'bytes=4-', 'If-Range' => '"v1"' }, sent[0])
  end

  test 'a rerun whose partial file is already whole downloads nothing' do
    url = 'https://example.org/f.h5ad'
    dest = File.join(@tmp_root, 'whole.download')
    File.binwrite(dest, '0123456789')
    File.write("#{dest}.resume.json", JSON.generate(url: url, total: 10, validator: nil))
    sent = []
    OutboundHttp.stub(:get, fake_ranged_get([], sent)) do
      quiet_download_job.send(:download_remote_file!, SecureRandom.uuid, url, dest_path: dest)
    end
    assert_empty sent
    assert_equal '0123456789', File.binread(dest)
  end

  test 'a partial file without a matching sidecar is downloaded again from the start' do
    url = 'https://example.org/f.h5ad'
    dest = File.join(@tmp_root, 'orphan.download')
    File.binwrite(dest, 'old!')
    File.write("#{dest}.resume.json", JSON.generate(url: 'https://example.org/other.h5ad', total: 10, validator: '"v1"'))
    sent = []
    answers = [['200', { 'Content-Length' => '6', 'ETag' => '"v2"' }, %w[abcdef], false]]
    OutboundHttp.stub(:get, fake_ranged_get(answers, sent)) do
      quiet_download_job.send(:download_remote_file!, SecureRandom.uuid, url, dest_path: dest)
    end
    assert_equal({}, sent[0])
    assert_equal 'abcdef', File.binread(dest)
    assert_equal({ 'url' => url, 'total' => 6, 'validator' => '"v2"' }, JSON.parse(File.read("#{dest}.resume.json")))
  end
end
