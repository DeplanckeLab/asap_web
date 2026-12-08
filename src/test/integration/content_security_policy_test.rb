# frozen_string_literal: true

require 'test_helper'

# Script CSP, step 1 (report-only) and step 2 (nonces on inline scripts).
class ContentSecurityPolicyTest < ActionDispatch::IntegrationTest
  def report_only_nonce
    response.headers['Content-Security-Policy-Report-Only'].to_s[/'nonce-([^']+)'/, 1]
  end

  test 'HTML pages send the script policy as report-only, without enforcing it' do
    get root_path
    assert_response :success
    report_only = response.headers['Content-Security-Policy-Report-Only'].to_s
    assert_includes report_only, "script-src 'self' 'nonce-"
    assert_includes report_only, 'report-uri /csp_reports'

    enforced = response.headers['Content-Security-Policy'].to_s
    refute_includes enforced, 'script-src', 'scripts must not be blocked yet'
    assert_includes enforced, "object-src 'none'"
  end

  test 'inline scripts and the meta tag carry the nonce of the policy' do
    get root_path
    nonce = report_only_nonce
    assert nonce.present?
    assert_select "meta[name='csp-nonce'][content=?]", nonce
    inline = css_select('script:not([src])')
    assert inline.any?, 'the home page has inline scripts'
    inline.each { |script| assert_equal nonce, script['nonce'], script.to_html[0, 120] }
  end

  test 'the nonce stays the same within a browser session (Turbo Drive)' do
    get root_path
    first = report_only_nonce
    get compliance_index_path
    assert_equal first, report_only_nonce
  end

  test 'JSON responses get no report-only header' do
    get compliance_checks_lookup_path, params: { source_url: 'https://example.com/none.h5ad' }
    assert_nil response.headers['Content-Security-Policy-Report-Only']
  end

  test 'violation reports are accepted in both formats, and malformed ones are ignored' do
    legacy = { 'csp-report' => { 'document-uri' => 'https://asap.epfl.ch/projects/abc', 'violated-directive' => 'script-src',
                                 'blocked-uri' => 'inline', 'source-file' => 'https://asap.epfl.ch/projects/abc', 'line-number' => 12 } }
    post '/csp_reports', params: legacy.to_json, headers: { 'CONTENT_TYPE' => 'application/csp-report' }
    assert_response :no_content

    reporting_api = [{ 'type' => 'csp-violation', 'body' => { 'documentURL' => 'https://asap.epfl.ch/', 'effectiveDirective' => 'script-src-attr', 'blockedURL' => 'inline' } }]
    post '/csp_reports', params: reporting_api.to_json, headers: { 'CONTENT_TYPE' => 'application/reports+json' }
    assert_response :no_content

    post '/csp_reports', params: 'not json', headers: { 'CONTENT_TYPE' => 'application/csp-report' }
    assert_response :no_content

    post '/csp_reports', params: 'x' * 20_000, headers: { 'CONTENT_TYPE' => 'application/csp-report' }
    assert_response :content_too_large
  end
end
