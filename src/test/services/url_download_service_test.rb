# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'fileutils'

class UrlDownloadServiceTest < ActiveSupport::TestCase
  setup do
    @tmp_root = Dir.mktmpdir('url-download-service')
    @previous_upload_data_dir = ENV['UPLOAD_DATA_DIR']
    ENV['UPLOAD_DATA_DIR'] = File.join(@tmp_root, 'fus')
    FileUtils.mkdir_p(ENV['UPLOAD_DATA_DIR'])
  end

  teardown do
    ENV['UPLOAD_DATA_DIR'] = @previous_upload_data_dir
    FileUtils.rm_rf(@tmp_root) if @tmp_root.present?
  end

  test 'live_pid returns the pid when the process is running' do
    Dir.mktmpdir do |dir|
      pid_path = File.join(dir, UrlDownloadService::PID_FILENAME)
      File.write(pid_path, Process.pid.to_s)
      assert_equal Process.pid, UrlDownloadService.live_pid(pid_path)
    end
  end

  test 'live_pid returns nil when the pid is not running' do
    Dir.mktmpdir do |dir|
      pid_path = File.join(dir, UrlDownloadService::PID_FILENAME)
      File.write(pid_path, '99999999')
      assert_nil UrlDownloadService.live_pid(pid_path)
    end
  end

  test 'raises when downloaded size is below Content-Length' do
    fu = register_for_test_cleanup(
      Fu.create!(
        name: 'remote.h5ad',
        upload_file_name: 'input_file.h5ad',
        upload_file_size: 0,
        status: 'downloading',
        url: 'https://example.com/remote.h5ad'
      )
    )
    dest = File.join(fu.global_upload_dir.to_s, fu.upload_file_name)
    FileUtils.mkdir_p(File.dirname(dest))
    service = UrlDownloadService.new(fu: fu, url: fu.url, dest_path: dest)
    service.define_singleton_method(:fetch_remote_size) { 100 }
    service.define_singleton_method(:download_with_curl!) { |_pid_path| File.write(dest, 'x' * 10) }

    error = assert_raises(UrlDownloadService::Error) { service.call }
    assert_match(/Download incomplete/, error.message)
    assert_match(/got 10 bytes/, error.message)
    assert_match(/expected 100 bytes/, error.message)
  end

  # A Google Drive / Dropbox share link answers HTTP 200 with a web page; it was saved and preparsed as a matrix.
  test 'refuses a web page and deletes it so a retry does not resume after it' do
    fu, dest = remote_fu('input_file.txt')
    service = UrlDownloadService.new(fu: fu, url: fu.url, dest_path: dest)
    service.define_singleton_method(:fetch_remote_size) { nil }
    service.define_singleton_method(:download_with_curl!) do |_pid_path|
      File.write(dest, "\n  <!doctype html><html lang=\"en-US\"><head><script>z=[\"BOQ_wizbind\"]</script></head></html>")
    end

    error = assert_raises(UrlDownloadService::Error) { service.call }
    assert_equal UrlDownloadService::WEB_PAGE_MESSAGE, error.message
    refute File.exist?(dest), 'the downloaded web page should be deleted'
  end

  test 'keeps text matrices and binary files' do
    {
      'input_file.txt' => "gene\tcell1\tcell2\nWASH7P\t0\t1\n",
      'input_file.csv' => "\"\",\"cell1\"\n\"html\",3\n",
      'input_file.h5ad' => "\x89HDF\r\n\x1a\n#{'x' * 64}".b
    }.each do |name, content|
      fu, dest = remote_fu(name)
      service = UrlDownloadService.new(fu: fu, url: fu.url, dest_path: dest)
      service.define_singleton_method(:fetch_remote_size) { nil }
      service.define_singleton_method(:download_with_curl!) { |_pid_path| File.binwrite(dest, content) }

      assert_equal content.bytesize, service.call, name
      assert File.exist?(dest), name
    end
  end

  test 'progress_callback receives downloaded and total bytes' do
    fu = register_for_test_cleanup(
      Fu.create!(
        name: 'remote.h5ad',
        upload_file_name: 'input_file.h5ad',
        upload_file_size: 0,
        status: 'downloading',
        url: 'https://example.com/remote.h5ad'
      )
    )
    dest = File.join(fu.global_upload_dir.to_s, fu.upload_file_name)
    FileUtils.mkdir_p(File.dirname(dest))
    reports = []
    service = UrlDownloadService.new(
      fu: fu,
      url: fu.url,
      dest_path: dest,
      progress_callback: ->(downloaded, total) { reports << [downloaded, total] }
    )
    service.define_singleton_method(:fetch_remote_size) { 20 }
    service.define_singleton_method(:download_with_curl!) do |_pid_path|
      File.write(dest, 'x' * 20)
    end

    assert_equal 20, service.call
    assert reports.any? { |downloaded, total| downloaded == 20 && total == 20 }
  end

  private

  def remote_fu(upload_file_name)
    fu = register_for_test_cleanup(
      Fu.create!(
        name: upload_file_name,
        upload_file_name: upload_file_name,
        upload_file_size: 0,
        status: 'downloading',
        url: "https://example.com/#{upload_file_name}"
      )
    )
    dest = File.join(fu.global_upload_dir.to_s, fu.upload_file_name)
    FileUtils.mkdir_p(File.dirname(dest))
    [fu, dest]
  end
end
