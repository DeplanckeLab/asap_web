# frozen_string_literal: true

# Limits how often one client can make the server download a URL (anti-abuse companion to
# OutboundUrlGuard). Counts live in Rails.cache, so tests (null_store) are never limited.
#
# Configuration:
#   OUTBOUND_DOWNLOAD_LIMIT         downloads per window and client (default 30)
#   OUTBOUND_DOWNLOAD_WINDOW_SEC    window length (default 600)
#   OUTBOUND_DOWNLOAD_MAX_INFLIGHT  compliance URL checks downloading or validating at once
#                                   per client (default 5)
class OutboundDownloadRateLimit
  class Exceeded < StandardError
    attr_reader :retry_after

    def initialize(message, retry_after:)
      @retry_after = retry_after.to_i
      super(message)
    end
  end

  class << self
    def limit
      Integer(ENV.fetch('OUTBOUND_DOWNLOAD_LIMIT', '30'))
    end

    def window
      Integer(ENV.fetch('OUTBOUND_DOWNLOAD_WINDOW_SEC', '600'))
    end

    def max_inflight
      Integer(ENV.fetch('OUTBOUND_DOWNLOAD_MAX_INFLIGHT', '5'))
    end

    # Counts one download start for +client_key+ (e.g. "user:12" or "ip:203.0.113.4").
    # @raise [Exceeded] when the client already started +limit+ downloads in the window
    def hit!(client_key, store: Rails.cache)
      return if client_key.blank?

      bucket = Time.now.to_i / window
      count = store.increment("outbound_download:#{client_key}:#{bucket}", 1, expires_in: window * 2)
      return if count.nil? || count <= limit

      retry_after = window - (Time.now.to_i % window)
      raise Exceeded.new(
        "Too many URL downloads (limit #{limit} per #{window / 60} minutes). Try again later.",
        retry_after: retry_after
      )
    end

    # @raise [Exceeded] when +scope+ (Fu relation of this client's downloads) already has
    # +max_inflight+ downloads or validations running
    def check_inflight!(scope)
      running = scope.where(status: %w[downloading validating]).where('created_at > ?', 6.hours.ago).count
      return if running < max_inflight

      raise Exceeded.new(
        "#{running} URL checks are already running for you; wait for them to finish.",
        retry_after: 60
      )
    end
  end
end
