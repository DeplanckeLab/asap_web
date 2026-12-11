# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'tempfile'
require 'fileutils'

# Project ATAC assets (DnaAccessibilityFinalizeService) uploaded through /fus/upload_chunk: a fragments file named
# .tsv.gz (Cell Ranger's atac_fragments.tsv.gz) and its .tsv.gz.tbi index are accepted and stored under the usual
# names. Every row is written inside a transaction rolled back in teardown, as the test database may lack the
# dna_accessibility upload types (created by migrations only). The transaction is joinable, so nothing inside it
# commits: the project is never indexed in Elasticsearch (an after_commit callback; no Elasticsearch in tests).
class DnaAccessibilityUploadExtensionsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tx_connection = ActiveRecord::Base.connection
    @tx_connection.begin_transaction(joinable: true, _lazy: false)
    DnaAccessibilityFinalizeService::UPLOAD_TYPE_NAMES.each do |name|
      UploadType.id_for(name) || UploadType.create!(name: name)
    end
    @tmp_root = Dir.mktmpdir('dna-accessibility-upload')
    @previous_env = ENV.to_h.slice('UPLOAD_DATA_DIR', 'USER_DATA_DIR')
    ENV['UPLOAD_DATA_DIR'] = File.join(@tmp_root, 'fus')
    ENV['USER_DATA_DIR'] = File.join(@tmp_root, 'users')
    FileUtils.mkdir_p(ENV['UPLOAD_DATA_DIR'])

    @owner = User.create!(email: "dna_upload_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    @project = Project.create!(name: 'DNA accessibility upload', key: "dnagz#{SecureRandom.hex(4)}", user_id: @owner.id)
    sign_in @owner
  end

  teardown do
    @tx_connection&.rollback_transaction if @tx_connection&.transaction_open?
    %w[UPLOAD_DATA_DIR USER_DATA_DIR].each { |key| ENV[key] = @previous_env[key] }
    FileUtils.rm_rf(@tmp_root) if @tmp_root.present?
  end

  def upload_asset!(filename:, content:, upload_type_name:, project_id: @project.id)
    file = Tempfile.new('chunk')
    file.binmode
    file.write(content)
    file.rewind
    post '/fus/upload_chunk',
         params: {
           filename: filename,
           chunk: Rack::Test::UploadedFile.new(file.path, 'application/octet-stream'),
           chunk_index: 0,
           total_chunks: 1,
           file_size: content.bytesize,
           upload_type_name: upload_type_name,
           project_id: project_id
         }.compact
    JSON.parse(response.body)
  ensure
    file&.close!
  end

  test 'a .tsv.gz fragments file and its .tsv.gz.tbi index are stored under the project asset names' do
    parsing_dir = @project.data_dir.join('parsing')

    body = upload_asset!(filename: 'atac_fragments.tsv.gz', content: 'fragments-bytes', upload_type_name: 'dna_accessibility')
    assert_response :success
    assert_equal true, body['complete']
    assert_equal 'dna_accessibility.tsv.bgz', body['saved_filename']
    assert_equal 'fragments-bytes', File.binread(parsing_dir.join('dna_accessibility.tsv.bgz'))
    fragments_fu = Fu.find(body['fu_id'])
    assert_equal 'atac_fragments.tsv.gz', fragments_fu.name
    assert_equal @project.id, fragments_fu.project_id

    body = upload_asset!(filename: 'atac_fragments.tsv.gz.tbi', content: 'index-bytes',
                         upload_type_name: 'dna_accessibility_tbi')
    assert_response :success
    assert_equal 'dna_accessibility.tsv.bgz.tbi', body['saved_filename']
    assert_equal 'index-bytes', File.binread(parsing_dir.join('dna_accessibility.tsv.bgz.tbi'))
    assert_equal 'input_file.tsv.gz.tbi', Fu.find(body['fu_id']).upload_file_name

    assert DnaAccessibilityFinalizeService.assets_present?(parsing_dir)
  end

  test 'the project pickers take .tsv.gz fragments and a .tsv.gz.tbi index' do
    html = ComplianceController.render(
      partial: 'compliance/dna_accessibility_upload',
      locals: { project: @project, fragments_present: false, fragments_size: nil, fragments_name: 'dna_accessibility.tsv.bgz',
                tbi_present: false, tbi_size: nil, tbi_name: 'dna_accessibility.tsv.bgz.tbi' }
    )
    assert_includes html, 'accept=".bgz,.gz,application/gzip"'
    %w[dna_accessibility dna_accessibility_tbi].each do |upload_type_name|
      extensions = DnaAccessibilityFinalizeService.allowed_extensions_for(upload_type_name)
      assert_includes html,
                      %(data-dna-accessibility-upload-accept-extensions-value="#{ERB::Util.html_escape(extensions.to_json)}")
    end
    assert_includes html, 'Accepted format: <code>.tsv.bgz or .tsv.gz</code>'
  end

  # These checks run before the chunk is written; they used to escape upload_chunk as unhandled errors (500).
  test 'a refused asset name or project gets a 422 JSON error' do
    assert_no_difference -> { Fu.count } do
      body = upload_asset!(filename: 'atac_fragments.tsv', content: 'x', upload_type_name: 'dna_accessibility')
      assert_response :unprocessable_entity
      assert_equal 'DNA accessibility fragments (.tsv.bgz or .tsv.gz) must be a .tsv.bgz or .tsv.gz file', body['error']

      body = upload_asset!(filename: 'atac_fragments.tsv.gz', content: 'x', upload_type_name: 'dna_accessibility_tbi')
      assert_response :unprocessable_entity
      assert_equal 'DNA accessibility tabix index (.tsv.bgz.tbi or .tsv.gz.tbi) must be a .tsv.bgz.tbi or .tsv.gz.tbi file',
                   body['error']

      body = upload_asset!(filename: 'atac_fragments.tsv.gz', content: 'x', upload_type_name: 'dna_accessibility',
                           project_id: nil)
      assert_response :unprocessable_entity
      assert_equal 'project_id is required for DNA accessibility upload', body['error']
    end
    refute @project.data_dir.join('parsing').exist?
  end

  test 'a .tsv.bgz fragments file is stored as before' do
    body = upload_asset!(filename: 'fragments.tsv.bgz', content: 'bgz-bytes', upload_type_name: 'dna_accessibility')
    assert_response :success
    assert_equal 'dna_accessibility.tsv.bgz', body['saved_filename']
    assert_equal 'bgz-bytes', File.binread(@project.data_dir.join('parsing', 'dna_accessibility.tsv.bgz'))
  end
end
