# frozen_string_literal: true

require_relative '../services/test_base_without_fixtures'
require_relative '../services/compliance_fragments_test_helpers'
require 'minitest/mock'

# The optional ATAC fragments file in the standalone check jobs: the URL job downloads it after the dataset and
# both go to validation; the validation job runs the fragments checks on it, records it, and cleans it up as it
# does the dataset (a download is deleted, an upload kept).
class IsolatedComplianceFragmentsJobsTest < TestBaseWithoutFixtures
  include ActiveJob::TestHelper
  include ComplianceFragmentsTestHelpers

  def url_check_fus(fragments_url: 'https://example.com/run1/atac_fragments.tsv.bgz')
    task_id = SecureRandom.uuid
    dataset_fu = Fu.create!(
      upload_file_name: 'pending.download',
      upload_file_size: 0,
      name: 'atac.h5ad',
      status: 'downloading',
      upload_type: @upload_type_id,
      user_id: nil,
      project_key: 'sandbox1',
      url: 'https://example.com/run1/atac.h5ad',
      compliance_schema_id: 'scfair_7_1_0',
      compliance_task_id: task_id,
      admin_run: false,
      creator_ip: '198.51.100.9'
    )
    fragments_fu = ComplianceFragmentsInput.create_for_url!(task_id: task_id, url: fragments_url, dataset_fu: dataset_fu)
    [task_id, dataset_fu, fragments_fu]
  end

  # Job whose downloads write content per URL (no network); statuses and download messages are collected.
  def url_job(contents, statuses, downloads = [])
    job = IsolatedComplianceUrlDownloadJob.new
    job.define_singleton_method(:download_remote_file!) do |_task_id, url, dest_path: nil, message: nil|
      downloads << [url, message]
      content = contents.fetch(url)
      raise content if content.is_a?(Exception)

      File.binwrite(dest_path, content)
      dest_path
    end
    job.define_singleton_method(:write_and_broadcast) { |_task_id, payload| statuses << payload }
    job
  end

  test 'the URL job downloads the fragments file after the dataset and validates both' do
    task_id, dataset_fu, fragments_fu = url_check_fus
    statuses = []
    downloads = []
    job = url_job({ dataset_fu.url => 'h5ad-bytes', fragments_fu.url => 'fragments-bytes' }, statuses, downloads)
    seen_fragments = []
    calls = []
    service = lambda do |**kwargs|
      seen_fragments << File.binread(kwargs[:fragments_path]) if kwargs[:fragments_path]
      recording_compliance_service(calls).call(**kwargs)
    end

    ComplianceFileCheckQueueService.stub(:validate_downloaded_file!, 'h5ad') do
      ScfairComplianceService.stub(:new, service) do
        IsolatedComplianceStatusStore.stub(:write, true) do
          ActionCable.server.stub(:broadcast, true) do
            job.perform(dataset_fu.id)
          end
        end
      end
    end

    assert_equal ['fragments-bytes'], seen_fragments
    assert calls.first[:fragments_path].end_with?("/#{fragments_fu.id}/#{ComplianceFragmentsInput::INPUT_FILENAME}")
    assert_equal [[dataset_fu.url, 'Downloading file...'], [fragments_fu.url, 'Downloading fragments file...']], downloads

    check = StandaloneComplianceCheck.find_by(task_id: task_id)
    assert_equal 'completed', check.status
    assert_equal 'https://example.com/run1/atac_fragments.tsv.bgz', check.fragments_url
    assert_equal 'atac_fragments.tsv.bgz', check.fragments_filename
    assert_nil Fu.find_by(id: dataset_fu.id), 'The downloaded dataset is deleted after validation'
    assert_nil Fu.find_by(id: fragments_fu.id), 'The downloaded fragments file is deleted with it'
    refute File.exist?(fragments_fu.global_upload_dir.to_s)
  end

  test 'a fragments download failure fails the check and cleans up both downloads' do
    task_id, dataset_fu, fragments_fu = url_check_fus
    statuses = []
    job = url_job({ dataset_fu.url => 'h5ad-bytes', fragments_fu.url => ArgumentError.new('Remote file is too large') },
                  statuses)
    temp_dir = File.join(ENV['UPLOAD_DATA_DIR'], 'isolated_compliance_uploads')

    ComplianceFileCheckQueueService.stub(:validate_downloaded_file!, 'h5ad') do
      ScfairComplianceService.stub(:new, ->(**_kwargs) { flunk 'validation must not run' }) do
        job.perform(dataset_fu.id)
      end
    end

    failed = statuses.last
    assert_equal 'failed', failed[:status]
    assert_equal 'Fragments file: Remote file is too large', failed[:message]
    check = StandaloneComplianceCheck.find_by(task_id: task_id)
    assert_equal 'failed', check.status
    assert_equal fragments_fu.url, check.fragments_url
    assert_nil Fu.find_by(id: dataset_fu.id)
    assert_nil Fu.find_by(id: fragments_fu.id)
    assert_empty Dir.glob(File.join(temp_dir, "#{task_id}*"))
  end

  test 'the validation job checks an uploaded fragments file and keeps it' do
    task_id = SecureRandom.uuid
    dataset_fu = Fu.create!(name: 'atac.h5ad', upload_file_name: 'input_file.h5ad', upload_file_size: 3,
                            status: 'validating', upload_type: @upload_type_id, compliance_task_id: task_id)
    fragments_fu = Fu.create!(name: 'my_fragments.tsv.bgz', upload_file_name: ComplianceFragmentsInput::INPUT_FILENAME,
                              upload_file_size: 3, status: 'uploaded', upload_type: @upload_type_id,
                              compliance_task_id: task_id)
    [dataset_fu, fragments_fu].each do |fu|
      FileUtils.mkdir_p(fu.upload_dir)
      File.write(fu.file_path, 'abc')
    end
    calls = []

    ScfairComplianceService.stub(:new, recording_compliance_service(calls)) do
      IsolatedComplianceStatusStore.stub(:write, true) do
        ActionCable.server.stub(:broadcast, true) do
          IsolatedComplianceValidationJob.perform_now(task_id, dataset_fu.file_path.to_s, 'scfair_7_1_0', 'atac.h5ad',
                                                      fu_id: dataset_fu.id)
        end
      end
    end

    assert_equal fragments_fu.file_path.to_s, calls.first[:fragments_path]
    check = StandaloneComplianceCheck.find_by(task_id: task_id)
    assert_equal 'my_fragments.tsv.bgz', check.fragments_filename
    assert_nil check.fragments_url
    assert Fu.find_by(id: fragments_fu.id)
    assert File.exist?(fragments_fu.file_path)
  end

  test 'the validation job without a fragments file passes none' do
    task_id = SecureRandom.uuid
    dataset_fu = Fu.create!(name: 'rna.h5ad', upload_file_name: 'input_file.h5ad', upload_file_size: 3,
                            status: 'validating', upload_type: @upload_type_id, compliance_task_id: task_id)
    FileUtils.mkdir_p(dataset_fu.upload_dir)
    File.write(dataset_fu.file_path, 'abc')
    calls = []

    ScfairComplianceService.stub(:new, recording_compliance_service(calls)) do
      IsolatedComplianceStatusStore.stub(:write, true) do
        ActionCable.server.stub(:broadcast, true) do
          IsolatedComplianceValidationJob.perform_now(task_id, dataset_fu.file_path.to_s, 'scfair_7_1_0', 'rna.h5ad',
                                                      fu_id: dataset_fu.id)
        end
      end
    end

    assert_nil calls.first[:fragments_path]
    check = StandaloneComplianceCheck.find_by(task_id: task_id)
    assert_nil check.fragments_input
    assert_equal [check.id], StandaloneComplianceCheck.where(id: check.id).with_fragments_url(nil).pluck(:id)
  end

  # An upload of the file check written to disk, with its status.
  def uploaded_fu!(name, upload_file_name, status, content = 'abc')
    fu = Fu.create!(name: name, upload_file_name: upload_file_name, upload_file_size: content.bytesize, status: status,
                    upload_type: @upload_type_id, user_id: nil, project_key: 'sandbox1')
    FileUtils.mkdir_p(fu.upload_dir)
    File.write(fu.file_path, content)
    fu
  end

  def run_enqueued_checks(calls)
    ScfairComplianceService.stub(:new, recording_compliance_service(calls)) do
      IsolatedComplianceStatusStore.stub(:write, true) do
        ActionCable.server.stub(:broadcast, true) { perform_enqueued_jobs }
      end
    end
  end

  test 'two checks queued on the same fragments upload each check it' do
    fragments_fu = uploaded_fu!('atac_fragments.tsv.bgz', ComplianceFragmentsInput::INPUT_FILENAME, 'uploaded')
    first_dataset = uploaded_fu!('atac.h5ad', 'input_file.h5ad', 'uploaded')
    second_dataset = uploaded_fu!('atac_v2.h5ad', 'input_file.h5ad', 'uploaded')

    first = second = nil
    IsolatedComplianceStatusStore.stub(:write, true) do
      first = ComplianceFileCheckQueueService.call(fu: first_dataset, fragments_fu: fragments_fu)
      second = ComplianceFileCheckQueueService.call(fu: second_dataset, fragments_fu: fragments_fu)
    end
    assert_equal second[:task_id], fragments_fu.reload.compliance_task_id, 'The upload carries the newest task id'
    assert_equal [fragments_fu.id, fragments_fu.id],
                 [first_dataset, second_dataset].map { |fu| fu.reload.compliance_fragments_fu_id }

    calls = []
    run_enqueued_checks(calls)

    # The first check used to find no fragments file (its task id had moved to the second check).
    assert_equal [fragments_fu.file_path.to_s] * 2, calls.map { |call| call[:fragments_path] }
    [first, second].each do |queued|
      check = StandaloneComplianceCheck.find_by(task_id: queued[:task_id])
      assert_equal ['completed', 'atac_fragments.tsv.bgz'], [check.status, check.fragments_filename]
    end
  end

  test 'a check whose fragments upload is gone fails' do
    dataset_fu = uploaded_fu!('atac.h5ad', 'input_file.h5ad', 'validating')
    task_id = SecureRandom.uuid
    calls = []
    ScfairComplianceService.stub(:new, recording_compliance_service(calls)) do
      IsolatedComplianceStatusStore.stub(:write, true) do
        ActionCable.server.stub(:broadcast, true) do
          IsolatedComplianceValidationJob.perform_now(task_id, dataset_fu.file_path.to_s, 'scfair_7_1_0', 'atac.h5ad',
                                                      fu_id: dataset_fu.id, fragments_fu_id: dataset_fu.id + 1_000_000)
        end
      end
    end

    assert_empty calls, 'The dataset is not checked without its fragments file'
    check = StandaloneComplianceCheck.find_by(task_id: task_id)
    assert_equal 'failed', check.status
    assert_equal 'The fragments file of this check is missing: upload it again', check.result_json['error']
  end

  test 'a check re-queued after a restart keeps its fragments upload' do
    fragments_fu = uploaded_fu!('atac_fragments.tsv.bgz', ComplianceFragmentsInput::INPUT_FILENAME, 'uploaded')
    dataset_fu = uploaded_fu!('atac.h5ad', 'input_file.h5ad', 'uploaded')
    IsolatedComplianceStatusStore.stub(:write, true) do
      ComplianceFileCheckQueueService.call(fu: dataset_fu, fragments_fu: fragments_fu)
    end
    task_id = dataset_fu.reload.compliance_task_id
    fragments_fu.update!(compliance_task_id: SecureRandom.uuid) # another check queued on it since
    clear_enqueued_jobs # the worker died: the job is lost

    assert_enqueued_with(job: IsolatedComplianceValidationJob,
                         args: [task_id, dataset_fu.file_path.to_s, 'scfair_7_1_0', 'atac.h5ad',
                                { fu_id: dataset_fu.id, fragments_fu_id: fragments_fu.id }]) do
      InterruptedJobRecovery.new.send(:recover_fus)
    end
    calls = []
    run_enqueued_checks(calls)
    assert_equal [fragments_fu.file_path.to_s], calls.map { |call| call[:fragments_path] }
  end

  # ------------------------------------------------------------------------------- uploads typed by content

  def run_upload_check(dataset_fu, detected:)
    calls = []
    detect = lambda do |path|
      flunk 'a URL download is typed by the download job' if detected == :not_called
      assert File.file?(path)
      detected
    end
    ComplianceFileCheckQueueService.stub(:detect_compliance_format, detect) do
      ScfairComplianceService.stub(:new, recording_compliance_service(calls)) do
        IsolatedComplianceStatusStore.stub(:write, true) do
          ActionCable.server.stub(:broadcast, true) do
            IsolatedComplianceValidationJob.perform_now(SecureRandom.uuid, dataset_fu.file_path.to_s, 'scfair_7_1_0',
                                                        dataset_fu.name, fu_id: dataset_fu.id)
          end
        end
      end
    end
    calls.first
  end

  test 'an upload is read as the format of its content, not of its name' do
    dataset_fu = uploaded_fu!('atac.h5ad', 'input_file.h5ad', 'validating', 'loom-bytes')
    old_path = dataset_fu.file_path.to_s

    call = run_upload_check(dataset_fu, detected: 'loom')

    assert_equal File.join(File.dirname(old_path), 'input_file.loom'), call[:file_path]
    assert_equal 'input_file.loom', dataset_fu.reload.upload_file_name
    assert_equal 'atac.h5ad', dataset_fu.name, 'The name shown is the uploaded one'
    assert_equal 'loom-bytes', File.read(call[:file_path])
    refute File.exist?(old_path)
  end

  test 'an upload of its own format or not recognised keeps its name' do
    { 'h5ad' => 'atac.h5ad', nil => 'rna.h5ad' }.each do |detected, name|
      dataset_fu = uploaded_fu!(name, 'input_file.h5ad', 'validating')
      call = run_upload_check(dataset_fu, detected: detected)
      assert_equal dataset_fu.file_path.to_s, call[:file_path]
      assert_equal 'input_file.h5ad', dataset_fu.reload.upload_file_name
    end
  end

  test 'a URL download is not typed again' do
    dataset_fu = uploaded_fu!('atac.h5ad', 'input_file.h5ad', 'validating')
    dataset_fu.update!(url: 'https://example.com/atac.h5ad')
    call = run_upload_check(dataset_fu, detected: :not_called)
    assert call[:file_path].end_with?('input_file.h5ad')
  end
end
