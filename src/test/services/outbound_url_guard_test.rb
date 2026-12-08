# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

class OutboundUrlGuardTest < ActiveSupport::TestCase
  PUBLIC_IP = '93.184.216.34'

  setup do
    @saved_env = ENV.to_h.slice('OUTBOUND_DENY_RANGES', 'OUTBOUND_ALLOW_HOSTS', 'OUTBOUND_ALLOWED_PORTS', 'OUTBOUND_PROXY_URL')
    %w[OUTBOUND_DENY_RANGES OUTBOUND_ALLOW_HOSTS OUTBOUND_ALLOWED_PORTS OUTBOUND_PROXY_URL].each { |k| ENV.delete(k) }
  end

  teardown do
    %w[OUTBOUND_DENY_RANGES OUTBOUND_ALLOW_HOSTS OUTBOUND_ALLOWED_PORTS OUTBOUND_PROXY_URL].each { |k| ENV.delete(k) }
    @saved_env.each { |k, v| ENV[k] = v }
  end

  def resolver(map)
    ->(host) { Array(map.fetch(host, [])) }
  end

  test 'allows a public https URL and returns the checked address' do
    target = OutboundUrlGuard.check!('https://data.example.org/a/b.h5ad?x=1',
                                     resolver: resolver('data.example.org' => PUBLIC_IP))
    assert_equal 'data.example.org', target.host
    assert_equal 443, target.port
    assert_equal PUBLIC_IP, target.address
  end

  test 'refuses private, loopback, link-local, CGNAT and metadata addresses' do
    %w[10.1.2.3 172.18.0.5 192.168.1.1 127.0.0.1 169.254.169.254 100.64.0.1 0.0.0.0 224.0.0.1
       ::1 fc00::1 fe80::1 ::ffff:10.0.0.1 ::ffff:127.0.0.1 64:ff9b::a00:1 2002:a00:1::1].each do |ip|
      error = assert_raises(OutboundUrlGuard::Blocked, ip) do
        OutboundUrlGuard.check!('https://evil.example.com/x', resolver: resolver('evil.example.com' => ip))
      end
      assert_equal OutboundUrlGuard::BLOCKED_MESSAGE, error.message
      refute_includes error.message, ip
    end
  end

  test 'refuses a host when any of its addresses is internal' do
    assert_raises(OutboundUrlGuard::Blocked) do
      OutboundUrlGuard.check!('https://mixed.example.com/',
                              resolver: resolver('mixed.example.com' => [PUBLIC_IP, '10.0.0.7']))
    end
  end

  test 'refuses IP literals in internal ranges, including IPv6 and shorthand forms' do
    ['http://127.0.0.1/', 'http://169.254.169.254/latest/meta-data/', 'http://[::1]/', 'http://[::ffff:7f00:1]/',
     'http://127.1/', 'http://2130706433/', 'http://10.0.0.1:443/'].each do |url|
      assert_raises(OutboundUrlGuard::Blocked, url) { OutboundUrlGuard.check!(url, resolver: resolver({})) }
    end
  end

  test 'allows a public IP literal' do
    assert_equal PUBLIC_IP, OutboundUrlGuard.check!("https://#{PUBLIC_IP}/f", resolver: resolver({})).address
  end

  test 'refuses single-label hosts such as Docker service names' do
    %w[http://redis:6379/ http://elasticsearch/ http://localhost/ http://postgres/].each do |url|
      assert_raises(OutboundUrlGuard::Blocked, url) do
        OutboundUrlGuard.check!(url, resolver: ->(_h) { [PUBLIC_IP] })
      end
    end
  end

  test 'refuses other schemes, ports, userinfo and ambiguous characters' do
    blocked = {
      'ftp://example.com/f' => /HTTP or HTTPS/,
      'file:///etc/passwd' => /HTTP or HTTPS/,
      'gopher://example.com/' => /HTTP or HTTPS/,
      'https://example.com:9200/' => /Port 9200/,
      'https://user:pw@example.com/' => /user name or password/,
      'https://example.com@10.0.0.1/' => /user name or password/,
      "https://example.com\\@10.0.0.1/" => /characters/,
      "https://exa mple.com/" => /characters/,
      '' => /No URL/
    }
    blocked.each do |url, message|
      error = assert_raises(OutboundUrlGuard::Blocked, url) do
        OutboundUrlGuard.check!(url, resolver: ->(_h) { [PUBLIC_IP] })
      end
      assert_match message, error.message, url
    end
  end

  test 'OUTBOUND_ALLOWED_PORTS adds ports' do
    ENV['OUTBOUND_ALLOWED_PORTS'] = '8443'
    assert OutboundUrlGuard.allowed?('https://example.com:8443/', resolver: ->(_h) { [PUBLIC_IP] })
  end

  test 'refuses unresolvable hosts' do
    error = assert_raises(OutboundUrlGuard::Blocked) do
      OutboundUrlGuard.check!('https://nowhere.invalid/', resolver: ->(_h) { [] })
    end
    assert_match(/Could not resolve/, error.message)
  end

  test 'OUTBOUND_DENY_RANGES refuses extra public ranges, except OUTBOUND_ALLOW_HOSTS' do
    ENV['OUTBOUND_DENY_RANGES'] = '128.178.0.0/15'
    epfl = resolver('intranet.epfl.ch' => '128.178.50.1', 'data.epfl.ch' => '128.179.1.1')
    assert_raises(OutboundUrlGuard::Blocked) { OutboundUrlGuard.check!('https://intranet.epfl.ch/', resolver: epfl) }

    ENV['OUTBOUND_ALLOW_HOSTS'] = 'data.epfl.ch'
    assert OutboundUrlGuard.allowed?('https://data.epfl.ch/f.h5ad', resolver: epfl)
    refute OutboundUrlGuard.allowed?('https://intranet.epfl.ch/', resolver: epfl)
  end

  test 'OUTBOUND_ALLOW_HOSTS never exempts private addresses' do
    ENV['OUTBOUND_ALLOW_HOSTS'] = 'data.epfl.ch'
    refute OutboundUrlGuard.allowed?('https://data.epfl.ch/', resolver: resolver('data.epfl.ch' => '10.0.0.5'))
  end

  test 'proxy_uri reads OUTBOUND_PROXY_URL' do
    assert_nil OutboundUrlGuard.proxy_uri
    ENV['OUTBOUND_PROXY_URL'] = 'http://egress_proxy:4750'
    assert_equal 'egress_proxy', OutboundUrlGuard.proxy_uri.host
    assert_equal 4750, OutboundUrlGuard.proxy_uri.port
  end
end
