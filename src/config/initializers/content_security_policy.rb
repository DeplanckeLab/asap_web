# Be sure to restart your server when you modify this file.

# Application-wide Content Security Policy.
# See https://guides.rubyonrails.org/security.html#content-security-policy-header
#
# Enforced now: only directives that no page relies on breaking, as defense in depth against
# injected markup:
#   object-src 'none'       no plugins (<object>/<embed>), a classic script-injection vector
#   base-uri 'self'         an injected <base> tag cannot redirect relative script/link URLs
#   frame-ancestors 'self'  no framing by other sites (same as the X-Frame-Options default)
#
# Not yet enforced: script-src. The views still use ~460 inline event handlers (onclick=...),
# which a script-src policy would block; inline <script> blocks already carry the nonce. See below.
Rails.application.configure do
  config.content_security_policy do |policy|
    policy.object_src :none
    policy.base_uri :self
    policy.frame_ancestors :self
  end

  # Script nonce, stable for a browser session: Turbo Drive swaps pages without reloading the
  # document, so scripts of later pages must carry the nonce of the policy the browser loaded first.
  # A random value kept in the session (never the session id itself). Views add it with
  # javascript_tag nonce: true / nonce: content_security_policy_nonce; csp_meta_tag exposes it to JS.
  config.content_security_policy_nonce_generator = ->(request) { request.session[:csp_nonce] ||= SecureRandom.base64(16) }
  config.content_security_policy_nonce_directives = %w[script-src]
end

# Step 1 towards enforcing script-src: the target policy is sent as Content-Security-Policy-Report-Only
# (CspReportOnlyMiddleware, registered at the end of this file). Browsers report what it would block to
# POST /csp_reports (CspReportsController, logged as "[CSP]") but block nothing. Enforce it once the
# reports are quiet, i.e. once the inline event handlers (onclick=...) are moved to Stimulus.
module CspReportOnly
  SCRIPT_HOSTS = %w[
    https://cdn.jsdelivr.net
    https://cdnjs.cloudflare.com
    https://cdn.plot.ly
    https://ga.jspm.io
    https://cdn.skypack.dev
    https://cdn.tailwindcss.com
    https://www.googletagmanager.com
    https://cdn.sheetjs.com
  ].freeze
  REPORT_PATH = '/csp_reports'

  def self.policy(nonce)
    "script-src 'self' 'nonce-#{nonce}' #{SCRIPT_HOSTS.join(' ')}; report-uri #{REPORT_PATH}"
  end
end

require Rails.root.join('app/middleware/csp_report_only_middleware')
Rails.application.config.middleware.insert_before(
  ActionDispatch::ContentSecurityPolicy::Middleware,
  CspReportOnlyMiddleware
)
