# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'
require_relative '../services/compliance_fragments_test_helpers'

# The optional ATAC fragments file of the standalone check: page, URL mode (/compliance/file-check), browser
# upload (/fus/upload_chunk) and API (GET /api/compliance/checks?fragments_url=...).
class ComplianceFileCheckFragmentsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include ComplianceFragmentsTestHelpers

  PUBLIC_ADDRESS = '93.184.215.14'

  setup do
    clear_enqueued_jobs
    clear_performed_jobs
  end

  teardown do
    clear_enqueued_jobs
    clear_performed_jobs
  end

  # Hosts resolve to a public address (no DNS in tests); status writes go nowhere.
  def with_network_stubs(&block)
    OutboundUrlGuard.stub(:resolve, ->(_host) { [PUBLIC_ADDRESS] }) do
      IsolatedComplianceStatusStore.stub(:write, true, &block)
    end
  end

  def unique_url(name)
    "https://example.com/#{SecureRandom.hex(4)}/#{name}"
  end

  def record_check!(source_url:, fragments: nil)
    StandaloneComplianceCheckRecorder.record_completed!(
      task_id: SecureRandom.uuid,
      result: fake_validation_result.merge(facet_metadata: { 'version' => 1, 'facets' => {} }),
      filename: 'atac.h5ad',
      schema_id: 'scfair_7_1_0',
      source_url: source_url,
      admin_run: true,
      fragments: fragments
    )
  end

  # Rendered without the layout: the test image has no tailwind.css build.
  test 'the file-check page offers an optional fragments file in both modes' do
    html = ComplianceFileChecksController.render(
      :index, layout: false,
      assigns: { available_schemas: Scfair::CheckCatalog.available_schemas, default_schema_id: Scfair::Rules::DEFAULT_SCHEMA_ID }
    )

    assert_includes html, 'Fragments file (ATAC datasets)'
    assert_includes html, 'optional'
    assert_includes html, 'exactly one fragments file'
    assert_includes html, 'data-isolated-compliance-target="fragmentsFileInput"'
    assert_includes html, 'data-isolated-compliance-target="fragmentsUrlInput"'
  end

  test 'the fragments picker takes .tsv.gz as well as .tsv.bgz' do
    html = ComplianceFileChecksController.render(
      :index, layout: false,
      assigns: { available_schemas: Scfair::CheckCatalog.available_schemas, default_schema_id: Scfair::Rules::DEFAULT_SCHEMA_ID }
    )
    picker = html[/<input type="file"[^>]*fragmentsFileInput[^>]*>/m]
    assert picker, 'Expected the fragments file picker'
    assert_includes picker, 'accept=".bgz,.gz"'
    assert_includes html, 'named <code>.tsv.bgz</code> or <code>.tsv.gz</code>'
  end

  # ---------------------------------------------------------------------------------------------- URL mode

  test 'URL check with fragments_url queues one task for the dataset and its fragments file' do
    data_url = unique_url('atac.h5ad')
    fragments_url = unique_url('atac_fragments.tsv.bgz')

    with_network_stubs do
      assert_enqueued_with(job: IsolatedComplianceUrlDownloadJob) do
        post compliance_file_check_create_path,
             params: { source: 'url', data_url: data_url, fragments_url: fragments_url, schema_id: 'scfair_7_1_0' },
             headers: { 'HTTP_ACCEPT' => 'application/json' }
      end
    end
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal fragments_url, body['fragments_url']

    dataset_fu = Fu.find(body['fu_id'])
    assert_equal 'downloading', dataset_fu.status
    fragments_fu = fragments_fu_for(body['task_id'])
    assert fragments_fu, 'Expected a fragments Fu linked to the task'
    assert_equal fragments_url, fragments_fu.url
    assert_equal 'atac_fragments.tsv.bgz', fragments_fu.name
    assert_equal ComplianceFragmentsInput::STATUS_PENDING, fragments_fu.status
    assert_equal dataset_fu.project_key, fragments_fu.project_key
    refute_equal dataset_fu.id, fragments_fu.id
  end

  # The URL's file name is only shown; the file is stored as input_file.tsv.bgz and checked as bgzip.
  test 'a fragments URL ending in .tsv.gz is taken and stored under the fragments name' do
    fragments_url = unique_url('atac_fragments.tsv.gz')
    with_network_stubs do
      post compliance_file_check_create_path,
           params: { source: 'url', data_url: unique_url('atac.h5ad'), fragments_url: fragments_url, schema_id: 'scfair_7_1_0' },
           headers: { 'HTTP_ACCEPT' => 'application/json' }
    end
    assert_response :success
    fragments_fu = fragments_fu_for(JSON.parse(response.body)['task_id'])
    assert_equal 'atac_fragments.tsv.gz', fragments_fu.name
    assert_equal ComplianceFragmentsInput::INPUT_FILENAME, fragments_fu.upload_file_name
  end

  test 'URL check without fragments_url creates no fragments Fu' do
    with_network_stubs do
      post compliance_file_check_create_path,
           params: { source: 'url', data_url: unique_url('rna.h5ad'), schema_id: 'scfair_7_1_0' },
           headers: { 'HTTP_ACCEPT' => 'application/json' }
    end
    assert_response :success
    body = JSON.parse(response.body)
    assert_nil fragments_fu_for(body['task_id'])
    refute body.key?('fragments_url')
  end

  test 'a fragments URL the server must not fetch is refused like the dataset URL' do
    data_url = unique_url('atac.h5ad')

    with_network_stubs do
      assert_no_difference -> { Fu.count } do
        post compliance_file_check_create_path,
             params: { source: 'url', data_url: data_url, fragments_url: 'http://127.0.0.1/fragments.tsv.bgz' },
             headers: { 'HTTP_ACCEPT' => 'application/json' }
        assert_response :unprocessable_entity
        assert_match(/\AFragments file URL: /, JSON.parse(response.body)['error'])

        post compliance_file_check_create_path,
             params: { source: 'url', data_url: data_url, fragments_url: 'ftp://example.com/fragments.tsv.bgz' },
             headers: { 'HTTP_ACCEPT' => 'application/json' }
        assert_response :unprocessable_entity
        assert_match(/Fragments file URL: only HTTP/, JSON.parse(response.body)['error'])
      end
    end
    assert_no_enqueued_jobs(only: IsolatedComplianceUrlDownloadJob)
  end

  test 'a fragments URL counts as a second download for the rate limit' do
    hits = []
    with_network_stubs do
      OutboundDownloadRateLimit.stub(:hit!, ->(key, **_opts) { hits << key }) do
        post compliance_file_check_create_path,
             params: { source: 'url', data_url: unique_url('a.h5ad'), fragments_url: unique_url('f.tsv.bgz') },
             headers: { 'HTTP_ACCEPT' => 'application/json' }
        assert_response :success
        assert_equal 2, hits.size

        post compliance_file_check_create_path,
             params: { source: 'url', data_url: unique_url('b.h5ad') },
             headers: { 'HTTP_ACCEPT' => 'application/json' }
        assert_response :success
        assert_equal 3, hits.size
      end
    end
  end

  # ------------------------------------------------------------------------------------------ browser upload

  def upload_chunk!(filename:, content:, extra: {})
    file = Tempfile.new(['chunk', File.extname(filename)])
    file.binmode
    file.write(content)
    file.rewind
    post upload_chunk_fus_path,
         params: {
           filename: filename,
           chunk: Rack::Test::UploadedFile.new(file.path, 'application/octet-stream'),
           chunk_index: 0,
           total_chunks: 1,
           file_size: content.bytesize,
           upload_type_name: 'compliance_file_check',
           schema_id: 'scfair_7_1_0'
         }.merge(extra)
    JSON.parse(response.body)
  ensure
    file&.close!
  end

  test 'an uploaded fragments file is checked with the dataset uploaded after it' do
    fragments = upload_chunk!(filename: 'atac_fragments.tsv.bgz', content: 'fragments-bytes',
                              extra: { compliance_input: 'fragments' })
    assert_response :success
    assert_equal true, fragments['complete']
    assert_nil fragments['task_id'], 'The fragments upload alone must not queue a check'
    fragments_fu = Fu.find(fragments['fu_id'])
    assert_equal ComplianceFragmentsInput::INPUT_FILENAME, fragments_fu.upload_file_name
    assert_equal 'uploaded', fragments_fu.status
    assert_no_enqueued_jobs(only: IsolatedComplianceValidationJob)

    dataset = nil
    with_network_stubs do
      assert_enqueued_with(job: IsolatedComplianceValidationJob) do
        dataset = upload_chunk!(filename: 'atac.h5ad', content: 'h5ad-bytes',
                                extra: { fragments_fu_id: fragments_fu.id })
      end
    end
    assert_response :success
    assert dataset['task_id'].present?
    assert_equal 'atac_fragments.tsv.bgz', dataset['fragments_filename']
    assert_equal dataset['task_id'], fragments_fu.reload.compliance_task_id

    calls = []
    ScfairComplianceService.stub(:new, recording_compliance_service(calls)) do
      IsolatedComplianceStatusStore.stub(:write, true) do
        perform_enqueued_jobs(only: IsolatedComplianceValidationJob)
      end
    end
    assert_equal [fragments_fu.file_path.to_s], calls.map { |kwargs| kwargs[:fragments_path] }
    check = StandaloneComplianceCheck.find_by(task_id: dataset['task_id'])
    assert_equal 'atac_fragments.tsv.bgz', check.fragments_filename
    assert_nil check.fragments_url
    assert Fu.find_by(id: fragments_fu.id), 'An uploaded fragments file is kept, as the uploaded dataset is'
    assert File.exist?(fragments_fu.file_path.to_s)
  end

  test 'a fragments upload takes only the extensions of the project fragments asset' do
    %w[atac_fragments.tsv atac_fragments.gz atac.h5ad].each do |filename|
      body = upload_chunk!(filename: filename, content: 'x', extra: { compliance_input: 'fragments' })
      assert_response :unprocessable_entity
      assert_equal 'The fragments file must be a bgzip-compressed .tsv.bgz or .tsv.gz file (schema_atac.md)', body['error']
    end
  end

  # Cell Ranger names the file atac_fragments.tsv.gz; the content is still checked as bgzip.
  test 'a fragments file named .tsv.gz is uploaded, found again and checked with the dataset' do
    fragments = upload_chunk!(filename: 'atac_fragments.tsv.gz', content: 'fragments-bytes',
                              extra: { compliance_input: 'fragments' })
    assert_response :success
    assert_equal true, fragments['complete']
    fragments_fu = Fu.find(fragments['fu_id'])
    assert_equal 'atac_fragments.tsv.gz', fragments_fu.name
    assert_equal ComplianceFragmentsInput::INPUT_FILENAME, fragments_fu.upload_file_name
    assert_equal 'fragments-bytes', File.binread(fragments_fu.file_path.to_s)

    # The page's resume lookup finds it by its stored name.
    get '/fus/upload_status', params: { filename: 'atac_fragments.tsv.gz', compliance_input: 'fragments',
                                        upload_type_name: 'compliance_file_check' }
    assert_response :success
    status = JSON.parse(response.body)
    assert_equal fragments_fu.id, status['fu_id']
    assert_equal true, status['complete']

    dataset = nil
    with_network_stubs do
      assert_enqueued_with(job: IsolatedComplianceValidationJob) do
        dataset = upload_chunk!(filename: 'atac.h5ad', content: 'h5ad-bytes',
                                extra: { fragments_fu_id: fragments_fu.id })
      end
    end
    assert_response :success
    assert_equal 'atac_fragments.tsv.gz', dataset['fragments_filename']
    assert_equal dataset['task_id'], fragments_fu.reload.compliance_task_id
  end

  test 'a dataset upload refuses a fragments_fu_id that is not an uploaded fragments file' do
    with_network_stubs do
      other = upload_chunk!(filename: 'other.h5ad', content: 'h5ad-bytes')
      assert_response :success

      body = upload_chunk!(filename: 'atac.h5ad', content: 'h5ad-bytes', extra: { fragments_fu_id: other['fu_id'] })
      assert_response :unprocessable_entity
      assert_match(/Fragments file upload not found/, body['error'])
    end
  end

  # ---------------------------------------------------------------------------------------------- API

  test 'API lookup with fragments_url does not reuse a check run without a fragments file' do
    url = unique_url('atac.h5ad')
    fragments_url = unique_url('fragments.tsv.bgz')
    record_check!(source_url: url)

    with_network_stubs do
      assert_enqueued_with(job: IsolatedComplianceUrlDownloadJob) do
        get '/api/compliance/checks', params: { source_url: url, fragments_url: fragments_url }
      end
    end
    assert_response :accepted
    body = JSON.parse(response.body)
    assert_equal fragments_url, body['fragments_url']
    assert_equal fragments_url, fragments_fu_for(body['task_id']).url
  end

  test 'API lookup reuses a stored check only for the same fragments file URL' do
    url = unique_url('atac.h5ad')
    fragments_url = unique_url('fragments.tsv.bgz')
    with_fragments = record_check!(source_url: url, fragments: { url: fragments_url, filename: 'fragments.tsv.bgz' })

    get '/api/compliance/checks', params: { source_url: url, fragments_url: fragments_url }
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal with_fragments.id, body['id']
    assert_equal fragments_url, body['fragments_url']
    assert_equal 'fragments.tsv.bgz', body['fragments_filename']
    refute body['result'].key?(StandaloneComplianceCheck::FRAGMENTS_INPUT_KEY)

    with_network_stubs do
      # Without fragments_url: the check run with a fragments file is not the answer.
      assert_enqueued_with(job: IsolatedComplianceUrlDownloadJob) do
        get '/api/compliance/checks', params: { source_url: url }
      end
      assert_response :accepted
      assert_nil fragments_fu_for(JSON.parse(response.body)['task_id'])

      # Another fragments file: neither.
      other_fragments = unique_url('other.tsv.bgz')
      assert_enqueued_with(job: IsolatedComplianceUrlDownloadJob) do
        get '/api/compliance/checks', params: { source_url: url, fragments_url: other_fragments }
      end
      assert_response :accepted
      assert_equal other_fragments, JSON.parse(response.body)['fragments_url']
    end

    # The public lookup applies the same rule.
    get compliance_checks_lookup_path, params: { source_url: url }
    assert_response :not_found
    get compliance_checks_lookup_path, params: { source_url: url, fragments_url: fragments_url }
    assert_response :success
    assert_equal with_fragments.id, JSON.parse(response.body)['id']
  end

  test 'API lookup reports a running check only when its fragments file URL matches' do
    url = unique_url('atac.h5ad')
    fragments_url = unique_url('fragments.tsv.bgz')

    with_network_stubs do
      get '/api/compliance/checks', params: { source_url: url, fragments_url: fragments_url }
      assert_response :accepted
      first = JSON.parse(response.body)

      assert_no_enqueued_jobs(only: IsolatedComplianceUrlDownloadJob) do
        get '/api/compliance/checks', params: { source_url: url, fragments_url: fragments_url }
      end
      assert_response :accepted
      assert_equal first['task_id'], JSON.parse(response.body)['task_id']
      assert_equal fragments_url, JSON.parse(response.body)['fragments_url']

      assert_enqueued_with(job: IsolatedComplianceUrlDownloadJob) do
        get '/api/compliance/checks', params: { source_url: url }
      end
      assert_response :accepted
      refute_equal first['task_id'], JSON.parse(response.body)['task_id']
    end
  end

  test 'API recheck with fragments_url queues the fragments file too' do
    url = unique_url('atac.h5ad')
    fragments_url = unique_url('fragments.tsv.bgz')
    record_check!(source_url: url, fragments: { url: fragments_url, filename: 'fragments.tsv.bgz' })

    with_network_stubs do
      assert_enqueued_with(job: IsolatedComplianceUrlDownloadJob) do
        get '/api/compliance/checks', params: { source_url: url, fragments_url: fragments_url, recheck: 1 }
      end
    end
    assert_response :accepted
    assert_equal fragments_url, fragments_fu_for(JSON.parse(response.body)['task_id']).url
  end

  test 'the OpenAPI spec documents fragments_url' do
    get '/api/openapi.yaml'
    assert_response :success
    spec = YAML.safe_load(response.body, aliases: true, permitted_classes: [Date, Time])
    operation = spec.dig('paths', '/compliance/checks', 'get')
    parameter = operation['parameters'].find { |p| p['name'] == 'fragments_url' }
    assert parameter, 'Expected a fragments_url parameter'
    assert_equal false, parameter['required']
    assert_match(/exactly one fragments file/, parameter['description'])
    assert_match(/`\.tsv\.bgz` or\s+`\.tsv\.gz`/, parameter['description'])
    assert spec.dig('components', 'schemas', 'StandaloneComplianceCheckLookup', 'properties', 'fragments_url')
  end
end
