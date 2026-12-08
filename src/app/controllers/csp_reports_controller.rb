# frozen_string_literal: true

# Receives Content-Security-Policy-Report-Only violation reports from browsers and logs each distinct
# violation once a day as "[CSP] ...", to show what still has to change before script-src is enforced.
# Accepts the legacy report-uri format ({"csp-report": {...}}) and the Reporting API format (array).
class CspReportsController < ApplicationController
  skip_forgery_protection
  skip_before_action :init_session, raise: false

  MAX_BODY_BYTES = 16.kilobytes

  def create
    body = request.body.read(MAX_BODY_BYTES + 1).to_s
    return head(:content_too_large) if body.bytesize > MAX_BODY_BYTES

    RequestRateLimit.hit!('csp_reports', request.remote_ip, limit: 120, window: 600, message: 'too many reports')
    reports(body).each { |report| log_once(report) }
    head :no_content
  rescue RequestRateLimit::Exceeded
    head :no_content
  end

  private

  def reports(body)
    data = JSON.parse(body)
    items = data.is_a?(Array) ? data.map { |r| r.is_a?(Hash) ? r['body'] : nil } : [data.is_a?(Hash) ? data['csp-report'] : nil]
    items.compact.select { |r| r.is_a?(Hash) }.map { |r| normalize(r) }
  rescue JSON::ParserError
    []
  end

  def normalize(r)
    {
      directive: (r['effective-directive'] || r['effectiveDirective'] || r['violated-directive']).to_s[0, 40],
      blocked: short_url(r['blocked-uri'] || r['blockedURL']),
      page: short_url(r['document-uri'] || r['documentURL'], path_only: true),
      source: short_url(r['source-file'] || r['sourceFile']),
      line: (r['line-number'] || r['lineNumber']).to_i,
      sample: (r['script-sample'] || r['sample']).to_s[0, 60]
    }
  end

  def short_url(value, path_only: false)
    uri = URI.parse(value.to_s)
    return value.to_s[0, 120] unless uri.is_a?(URI::HTTP)

    (path_only ? uri.path : "#{uri.host}#{uri.path}").to_s[0, 120]
  rescue URI::InvalidURIError
    value.to_s[0, 120]
  end

  def log_once(report)
    key = "csp_report:#{Digest::SHA256.hexdigest(report.except(:sample).to_json)}"
    return unless Rails.cache.write(key, 1, unless_exist: true, expires_in: 1.day)

    Rails.logger.warn("[CSP] #{report.map { |k, v| "#{k}=#{v}" }.join(' ')}")
  end
end
