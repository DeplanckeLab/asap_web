# frozen_string_literal: true

# Adds the report-only script policy (CspReportOnly.policy) to HTML responses.
#
# It wraps ActionDispatch::ContentSecurityPolicy::Middleware instead of being set by a controller:
# that middleware skips the enforced Content-Security-Policy header when any CSP header (report-only
# included) is already in the response, so this one is added only after it has run.
class CspReportOnlyMiddleware
  NONCE_ENV_KEY = 'action_dispatch.content_security_policy_nonce'

  def initialize(app)
    @app = app
  end

  def call(env)
    status, headers, body = @app.call(env)
    nonce = env[NONCE_ENV_KEY]
    if nonce.present? && headers['content-type'].to_s.start_with?('text/html')
      headers['content-security-policy-report-only'] ||= CspReportOnly.policy(nonce)
    end
    [status, headers, body]
  end
end
