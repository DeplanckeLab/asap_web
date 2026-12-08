# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'
require 'ostruct'

# Regression tests for the 2026-12 security audit: annotation names in HTML, admin-authored rich
# text, and annotation names in ASAP.jar command lines.
class SecurityAuditEscapingTest < ActionView::TestCase
  include ApplicationHelper

  XSS_NAME = '/col_attrs/<img src=x onerror=alert(1)>'

  def fake_annot
    OpenStruct.new(id: 1, name: XSS_NAME, nber_cols: 10, nber_rows: 1, nber_cats: 2, categories_json: nil,
                   run_id: nil, dim: 1)
  end

  test 'dataset buttons escape annotation names' do
    stub(:results_dataset_obs_count, 10) do
      %i[legacy_button link_chip].each do |variant|
        html = Rails.application.routes.url_helpers.stub(:annot_path, '/annots/1') do
          render_results_dataset_button(fake_annot, 1, variant: variant)
        end
        refute_includes html, '<img', variant.to_s
        assert_includes html, '&lt;img src=x onerror=alert(1)&gt;', variant.to_s
      end
    end
  end

  test 'sanitize keeps formatting and drops scripts in admin-authored text' do
    html = sanitize('<b>New</b> release <a href="https://asap.epfl.ch">here</a><script>alert(1)</script><img src=x onerror=alert(1)>')
    assert_includes html, '<b>New</b>'
    assert_includes html, '<a href="https://asap.epfl.ch">here</a>'
    refute_includes html, '<script'
    refute_includes html, 'onerror'
  end

  test 'ASAP.jar runs without a shell, with metadata names as single arguments' do
    calls = []
    fake = lambda do |*args|
      calls << args
      ['{"values":[]}', nil]
    end
    name = '/col_attrs/x"; touch /tmp/pwned; echo "'
    Open3.stub(:capture2, fake) do
      Basic.local_asap_jar_output('-T', 'ExtractMetadata', '-loom', Pathname.new('/p/parsing/output.loom'), '-meta', name)
    end
    args = calls.first
    assert_equal 'java', args[0], 'java must be executed directly, not through sh -c'
    assert_equal name, args.last
    assert_includes args, '/p/parsing/output.loom'
  end

  test 'run warnings and errors are escaped in result cards' do
    html = RunMessagesHtml.warnings(['<script>alert(1)</script>', { 'name' => '<b>x</b>', 'description' => '"onmouseover="alert(1)' }])
    refute_includes html, '<script>'
    refute_includes html, '<b>x</b>'
    refute_match(/title="[^"]*"onmouseover/, html)
    assert_includes html, '&lt;script&gt;'

    errors = RunMessagesHtml.errors(['<img src=x onerror=alert(1)> ran out of memory'], help_path: '/tutorial?t=out_of_ram')
    refute_includes errors, '<img'
    assert_includes errors, "<a href='/tutorial?t=out_of_ram'>Help</a>"
  end

  test 'JSON in data attributes is escaped for the attribute' do
    payload = { 'run' => [{ 'name' => "it's'><img src=x onerror=alert(1)>" }] }
    attr = ERB::Util.html_escape(payload.to_json)
    refute_includes attr, "'"
    refute_includes attr, '<img'
    assert_equal payload, JSON.parse(CGI.unescapeHTML(attr))
  end
end
