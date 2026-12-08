# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

class OutboundDownloadRateLimitTest < ActiveSupport::TestCase
  test 'allows up to the limit per window, then raises with Retry-After' do
    store = ActiveSupport::Cache::MemoryStore.new
    key = "ip:test-#{SecureRandom.hex(4)}"
    OutboundDownloadRateLimit.stub(:limit, 3) do
      3.times { OutboundDownloadRateLimit.hit!(key, store: store) }
      error = assert_raises(OutboundDownloadRateLimit::Exceeded) { OutboundDownloadRateLimit.hit!(key, store: store) }
      assert error.retry_after.positive?
      OutboundDownloadRateLimit.hit!("#{key}-other", store: store) # other clients are not affected
    end
  end

  test 'null_store (test env) never limits' do
    50.times { OutboundDownloadRateLimit.hit!('ip:1.2.3.4', store: ActiveSupport::Cache::NullStore.new) }
  end
end
