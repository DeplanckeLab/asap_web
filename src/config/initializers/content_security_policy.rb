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
# Not yet: script-src / style-src. The views still use inline scripts and ~200 inline event
# handlers (onclick=...), which a script-src policy would block. Moving them into Stimulus
# controllers, then adding script-src with nonces (content_security_policy_nonce_generator),
# is the next step to make the policy stop injected scripts.
Rails.application.configure do
  config.content_security_policy do |policy|
    policy.object_src :none
    policy.base_uri :self
    policy.frame_ancestors :self
  end
end
