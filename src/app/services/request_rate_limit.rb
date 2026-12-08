# frozen_string_literal: true

# Fixed-window request counter per client (anti-abuse). Counts live in Rails.cache by default, so
# tests (null_store) are never limited unless they pass a store.
class RequestRateLimit
  class Exceeded < StandardError
    attr_reader :retry_after

    def initialize(message, retry_after:)
      @retry_after = retry_after.to_i
      super(message)
    end
  end

  # Counts one request for +client_key+ under +scope+.
  # @raise [Exceeded] (with +message+) once more than +limit+ requests fall in the current window
  def self.hit!(scope, client_key, limit:, window:, message:, store: Rails.cache)
    return if client_key.blank?

    bucket = Time.now.to_i / window
    count = store.increment("rate_limit:#{scope}:#{client_key}:#{bucket}", 1, expires_in: window * 2)
    return if count.nil? || count <= limit

    raise Exceeded.new(message, retry_after: window - (Time.now.to_i % window))
  end
end
