# frozen_string_literal: true

require 'open3'

# Streams a remote URL to disk with curl so a long CELLxGENE download can resume
# after a worker prune instead of truncating the dest file with a second curl.
class UrlDownloadService
  PID_FILENAME = 'download.pid'
  HEARTBEAT_SEC = 15
  PROGRESS_INTERVAL_SEC = 1
  # HuBMAP assets CDN rejects requests with no / default curl User-Agent (HTTP 403).
  USER_AGENT = 'ASAP-external-catalog (https://asap.epfl.ch)'.freeze
  HTML_STARTS = ['<!doctype html', '<html', '<head', '<body'].freeze
  WEB_PAGE_MESSAGE = 'The link led to a web page (HTML), not to a data file. If it is a Google Drive, Dropbox or ' \
                     "repository page link, use the file's direct download link, or download the file and upload it.".freeze

  class Error < StandardError; end

  def self.pid_path_for_fu(fu)
    File.join(fu.global_upload_dir.to_s, PID_FILENAME)
  end

  def self.live_pid(pid_path)
    return nil unless pid_path && File.exist?(pid_path)

    pid = File.read(pid_path).to_i
    return nil if pid <= 0

    Process.kill(0, pid)
    pid
  rescue Errno::ESRCH
    nil
  rescue Errno::EPERM
    pid
  end

  # progress_callback receives (downloaded_bytes, total_bytes_or_nil) while curl runs.
  # size_hint: expected size from elsewhere (e.g. the catalog entry), reported as the total when the server
  # sends no Content-Length (Broad SCP); progress only, never used to judge the download complete.
  def initialize(fu:, url:, dest_path:, logger: Rails.logger, progress_callback: nil, size_hint: nil)
    @fu = fu
    @url = url.to_s
    @dest_path = dest_path.to_s
    @logger = logger
    @progress_callback = progress_callback
    @expected_size = nil
    @size_hint = size_hint.to_i.positive? ? size_hint.to_i : nil
  end

  def call
    FileUtils.mkdir_p(File.dirname(@dest_path))
    FileUtils.mkdir_p(@fu.global_upload_dir.to_s)
    @expected_size = fetch_remote_size
    @fu.update_column(:upload_file_size, @expected_size) if @expected_size.to_i.positive?
    report_progress!

    pid_path = self.class.pid_path_for_fu(@fu)
    existing_pid = self.class.live_pid(pid_path)
    if existing_pid
      @logger.info("[UrlDownloadService] Fu##{@fu.id} waiting for in-flight curl pid=#{existing_pid}")
      wait_for_pid(existing_pid)
    else
      download_with_curl!(pid_path)
    end

    verify_complete!(@expected_size)
    verify_not_web_page!
    size = File.size(@dest_path)
    report_progress!(downloaded: size)
    size
  end

  # True when the file starts like an HTML page (BOM and leading whitespace ignored).
  def self.web_page?(path)
    head = File.open(path, 'rb') { |f| f.read(4096) } || ''
    text = head.dup.force_encoding(Encoding::UTF_8).scrub.delete_prefix("﻿").lstrip.downcase
    text.start_with?(*HTML_STARTS) || (text.include?('<html') && (text.include?('<head') || text.include?('<script')))
  rescue SystemCallError
    false
  end

  private

  # curl never follows redirects itself: OutboundHttp.probe already resolved them, checking every hop,
  # and curl is pinned to the address that was checked (or sent through the egress proxy).
  def download_with_curl!(pid_path)
    target = download_target!
    cmd = [
      'curl',
      '--fail',
      '--silent',
      '--show-error',
      '--proto', '=http,https',
      '--max-redirs', '0',
      '--connect-timeout', '30',
      '--retry', '5',
      '--retry-delay', '2',
      '-C', '-',
      '-o', @dest_path,
      '-w', '%{http_code}'
    ]
    cmd += ['-A', USER_AGENT]
    cmd += self.class.curl_routing_args(target.target)
    auth = authorization_header(target.url)
    cmd += ['-H', "Authorization: #{auth}"] if auth
    cmd << target.url

    Open3.popen3(*cmd) do |stdin, stdout, stderr, wait_thr|
      stdin.close
      File.write(pid_path, wait_thr.pid.to_s)
      begin
        heartbeat_until(wait_thr)
      rescue ExternalCatalog::ImportProgress::Cancelled
        # Leaving the popen3 block would otherwise wait for curl to finish the whole file.
        stop_curl(wait_thr.pid)
        raise
      end
      err = stderr.read.to_s
      http_code = stdout.read.to_s.strip
      status = wait_thr.value
      unless status.success?
        @logger.warn("[UrlDownloadService] Fu##{@fu.id} curl exit #{status.exitstatus}: #{err.strip}")
        raise Error, self.class.curl_error_message(status.exitstatus, err)
      end
      unless http_code.start_with?('2')
        # A second redirect (or other non-2xx answer curl --fail accepts): the body is not the file.
        FileUtils.rm_f(@dest_path)
        raise Error, "Download failed (HTTP #{http_code})"
      end
    end
  ensure
    FileUtils.rm_f(pid_path) unless self.class.live_pid(pid_path)
  end

  # Pins curl to the checked address, or routes it through the egress proxy.
  def self.curl_routing_args(target)
    proxy = OutboundUrlGuard.proxy_uri
    if proxy
      ['--proxy', proxy.to_s]
    else
      ['--noproxy', '*', '--connect-to', "::#{target.address_for_url}:#{target.port}"]
    end
  end

  # curl's stderr names hosts and addresses: users get a generic message, the log keeps the detail.
  def self.curl_error_message(exitstatus, stderr)
    http = stderr.to_s[/returned error:\s*(\d{3})/, 1]
    return "Download failed (HTTP #{http})" if http

    case exitstatus
    when 6 then 'Could not resolve the remote server'
    when 7 then 'Could not connect to the remote server'
    when 28 then 'The remote server did not respond in time'
    when 35, 60 then 'Could not establish a secure (HTTPS) connection to the remote server'
    when 56 then 'The connection to the remote server was interrupted'
    else "Download failed (curl error #{exitstatus})"
    end
  end

  # Final URL after redirects (each hop checked by OutboundUrlGuard) and its Content-Length.
  def download_target!
    @download_target ||= OutboundHttp.probe(
      @url,
      headers_for: ->(hop_url) { (auth = authorization_header(hop_url)) ? { 'Authorization' => auth } : {} }
    )
  rescue OutboundUrlGuard::Blocked, OutboundHttp::Error => e
    raise Error, e.message
  end

  def authorization_header(url = @url)
    ExternalCatalog::BroadScpCatalog.authorization_header_for!(url)
  rescue ExternalCatalog::BroadScpCatalog::MissingAccessToken => e
    raise Error, e.message
  end

  def heartbeat_until(wait_thr)
    last_touch = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    interval = @progress_callback ? PROGRESS_INTERVAL_SEC : HEARTBEAT_SEC
    while wait_thr.alive?
      report_progress!
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if now - last_touch >= HEARTBEAT_SEC
        @fu.touch
        last_touch = now
      end
      wait_thr.join(interval)
    end
  end

  def wait_for_pid(pid)
    loop do
      begin
        Process.kill(0, pid)
      rescue Errno::ESRCH
        break
      rescue Errno::EPERM
        # Process exists.
      end
      begin
        report_progress!
      rescue ExternalCatalog::ImportProgress::Cancelled
        stop_curl(pid)
        raise
      end
      @fu.touch
      sleep(@progress_callback ? PROGRESS_INTERVAL_SEC : HEARTBEAT_SEC)
    end
  end

  def stop_curl(pid)
    Process.kill('TERM', pid)
    @logger.info("[UrlDownloadService] Fu##{@fu.id} import cancelled, stopped curl pid=#{pid}")
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  def report_progress!(downloaded: nil)
    return unless @progress_callback

    bytes =
      if downloaded
        downloaded.to_i
      elsif File.exist?(@dest_path)
        File.size(@dest_path)
      else
        0
      end
    @progress_callback.call(bytes, @expected_size || @size_hint)
  rescue ExternalCatalog::ImportProgress::Cancelled
    raise
  rescue StandardError => e
    @logger.warn("[UrlDownloadService] progress callback failed: #{e.class}: #{e.message}")
  end

  def verify_complete!(expected)
    unless File.exist?(@dest_path) && File.size(@dest_path).positive?
      raise Error, 'Downloaded file is missing or empty'
    end

    actual = File.size(@dest_path)
    return if expected.to_i <= 0
    return if actual >= expected

    raise Error,
          "Download incomplete: got #{actual} bytes, expected #{expected} bytes from Content-Length"
  end

  # A share link (Google Drive, Dropbox, a repository landing page) answers HTTP 200 with a web page, which curl --fail
  # accepts: preparsing would then read the HTML as a data matrix. The page is deleted, otherwise a retry would resume
  # (curl -C -) after its last byte.
  def verify_not_web_page!
    return unless self.class.web_page?(@dest_path)

    @logger.info("[UrlDownloadService] Fu##{@fu.id} #{@url} returned a web page, not a file")
    FileUtils.rm_f(@dest_path)
    raise Error, WEB_PAGE_MESSAGE
  end

  def fetch_remote_size
    download_target!.content_length
  end
end
