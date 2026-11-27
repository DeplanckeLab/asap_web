# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'fileutils'

# A share link (here a Google Drive page) answers HTTP 200 with HTML: the download must fail with a message for the
# user instead of sending the page to preparsing (it was then parsed as a text matrix and failed in parse.v8.py).
class FuDownloadFromUrlJobWebPageTest < ActiveJob::TestCase
  GOOGLE_PAGE = '<!doctype html><html lang="en-US" dir="ltr"><head><script nonce="x">' \
                'z=["BOQ_wizbind"],A=window||l;</script></head><body></body></html>'

  setup do
    @tmp_root = Dir.mktmpdir('fu-download-web-page')
    @previous_upload_data_dir = ENV['UPLOAD_DATA_DIR']
    ENV['UPLOAD_DATA_DIR'] = File.join(@tmp_root, 'fus')
    FileUtils.mkdir_p(ENV['UPLOAD_DATA_DIR'])
  end

  teardown do
    ENV['UPLOAD_DATA_DIR'] = @previous_upload_data_dir
    FileUtils.rm_rf(@tmp_root) if @tmp_root.present?
  end

  test 'a link to a web page fails the download, tells the user why and does not preparse' do
    fu = register_for_test_cleanup(
      Fu.create!(
        name: 'matrix.txt',
        upload_file_name: 'input_file.txt',
        upload_file_size: 0,
        status: 'downloading',
        url: 'https://drive.google.com/file/d/abc/view?usp=sharing'
      )
    )
    real_new = UrlDownloadService.method(:new)
    serve_page = lambda do |**kwargs|
      service = real_new.call(**kwargs)
      service.define_singleton_method(:fetch_remote_size) { nil }
      service.define_singleton_method(:download_with_curl!) { |_pid_path| File.write(kwargs[:dest_path], GOOGLE_PAGE) }
      service
    end
    broadcasts = []
    preparsed = false

    UrlDownloadService.stub(:new, serve_page) do
      FuPreparsingService.stub(:new, ->(*) { preparsed = true; raise 'preparsing must not run' }) do
        ActionCable.server.stub(:broadcast, ->(_channel, payload) { broadcasts << payload }) do
          FuDownloadFromUrlJob.perform_now(fu.id, fu.url, version_id: 8)
        end
      end
    end

    assert_equal 'download_failed', fu.reload.status
    refute preparsed, 'the web page must not be preparsed'
    failed = broadcasts.find { |payload| payload[:status] == 'failed' }
    assert failed, 'the upload form should be told the download failed'
    assert_equal UrlDownloadService::WEB_PAGE_MESSAGE, failed[:error]
    refute File.exist?(fu.upload_dir.join(fu.upload_file_name)), 'the web page should not stay on disk'
  end
end
