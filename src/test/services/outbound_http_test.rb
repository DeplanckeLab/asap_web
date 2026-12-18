# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

class OutboundHttpTest < ActiveSupport::TestCase
  PUBLIC = { 'files.example.org' => '93.184.216.34', 'cdn.example.net' => '93.184.216.35' }.freeze

  setup do
    @saved_proxy = ENV.delete('OUTBOUND_PROXY_URL')
  end

  teardown do
    @saved_proxy ? ENV['OUTBOUND_PROXY_URL'] = @saved_proxy : ENV.delete('OUTBOUND_PROXY_URL')
  end

  def response(klass, code, headers = {}, body = '')
    res = klass.new('1.1', code, 'msg')
    headers.each { |k, v| res[k] = v }
    res.define_singleton_method(:read_body) { |&blk| blk ? blk.call(body) : body }
    res
  end

  # Fake transport: answers by URL and records which hosts and headers were contacted.
  def fake_transport(answers, calls)
    lambda do |target, headers, &blk|
      calls << [target.uri.to_s, target.address, headers]
      blk.call(answers.fetch(target.uri.to_s))
    end
  end

  def with_public_dns(map = PUBLIC, &)
    OutboundUrlGuard.stub(:resolve, ->(host) { Array(map[host]) }, &)
  end

  test 'follows a public redirect and yields the final response' do
    calls = []
    answers = {
      'https://files.example.org/d/1' => response(Net::HTTPFound, '302', 'Location' => 'https://cdn.example.net/signed?sig=x'),
      'https://cdn.example.net/signed?sig=x' => response(Net::HTTPOK, '200', { 'Content-Length' => '5' }, 'hello')
    }
    body = with_public_dns do
      OutboundHttp.get('https://files.example.org/d/1', transport: fake_transport(answers, calls)) do |res, target, url|
        assert_equal 'cdn.example.net', target.host
        assert_equal 'https://cdn.example.net/signed?sig=x', url
        res.read_body
      end
    end
    assert_equal 'hello', body
    assert_equal ['93.184.216.34', '93.184.216.35'], calls.map { |c| c[1] }
  end

  test 'resolves relative redirect locations' do
    calls = []
    answers = {
      'https://files.example.org/a' => response(Net::HTTPMovedPermanently, '301', 'Location' => '/b'),
      'https://files.example.org/b' => response(Net::HTTPOK, '200')
    }
    with_public_dns { OutboundHttp.get('https://files.example.org/a', transport: fake_transport(answers, calls)) { |*| :ok } }
    assert_equal 'https://files.example.org/b', calls.last[0]
  end

  test 'refuses a redirect to an internal address without contacting it' do
    calls = []
    answers = {
      'https://files.example.org/x' => response(Net::HTTPFound, '302', 'Location' => 'http://169.254.169.254/latest/meta-data/')
    }
    assert_raises(OutboundUrlGuard::Blocked) do
      with_public_dns { OutboundHttp.get('https://files.example.org/x', transport: fake_transport(answers, calls)) { |*| flunk } }
    end
    assert_equal 1, calls.size
  end

  test 'refuses a redirect to a Docker service name' do
    answers = { 'https://files.example.org/x' => response(Net::HTTPFound, '302', 'Location' => 'http://elasticsearch:9200/_cat/indices') }
    assert_raises(OutboundUrlGuard::Blocked) do
      with_public_dns { OutboundHttp.get('https://files.example.org/x', transport: fake_transport(answers, [])) { |*| flunk } }
    end
  end

  test 'stops after too many redirects' do
    answers = { 'https://files.example.org/loop' => response(Net::HTTPFound, '302', 'Location' => '/loop') }
    error = assert_raises(OutboundHttp::Error) do
      with_public_dns { OutboundHttp.get('https://files.example.org/loop', transport: fake_transport(answers, [])) { |*| flunk } }
    end
    assert_match(/Too many redirects/, error.message)
  end

  test 'reports HTTP errors with their status code only' do
    answers = { 'https://files.example.org/missing' => response(Net::HTTPNotFound, '404') }
    error = assert_raises(OutboundHttp::HttpError) do
      with_public_dns { OutboundHttp.get('https://files.example.org/missing', transport: fake_transport(answers, [])) { |*| flunk } }
    end
    assert_equal 'Download failed (HTTP 404)', error.message
  end

  test 'turns network errors into a generic message without addresses' do
    failing = ->(_target, _headers, &_blk) { raise Errno::ECONNREFUSED, 'connect(2) for "93.184.216.34" port 443' }
    error = assert_raises(OutboundHttp::Error) do
      with_public_dns { OutboundHttp.get('https://files.example.org/f', transport: failing) { |*| flunk } }
    end
    assert_equal 'Could not connect to the remote server', error.message
  end

  # Smokescreen answers 407 when its rules refuse the destination, 502/504 when it cannot reach an allowed one.
  test 'a refusal from the egress proxy (407) is reported as a blocked URL' do
    answers = { 'http://files.example.org/f' => response(Net::HTTPProxyAuthenticationRequired, '407',
                                                         'X-Smokescreen-Error' => "Egress proxying is denied to host 'x'") }
    assert_raises(OutboundUrlGuard::Blocked) do
      with_public_dns { OutboundHttp.get('http://files.example.org/f', transport: fake_transport(answers, [])) { |*| flunk } }
    end
  end

  test 'a remote server the egress proxy could not reach is a network error, not a blocked URL' do
    cases = {
      ['502', 'Failed to connect to remote host: dial tcp 193.62.193.165:443: connect: connection refused'] =>
        'The remote server refused the connection',
      ['502', 'Timed out connecting to remote host: dial tcp 193.62.193.165:443: i/o timeout'] =>
        'The remote server did not respond in time',
      ['504', 'gateway timeout'] => 'The remote server did not respond in time',
      ['502', 'Failed to resolve remote hostname'] => 'Could not connect to the remote server'
    }
    cases.each do |(code, reason), message|
      answers = { 'http://files.example.org/f' => response(Net::HTTPBadGateway, code, 'X-Smokescreen-Error' => reason) }
      error = assert_raises(OutboundHttp::Error) do
        with_public_dns { OutboundHttp.get('http://files.example.org/f', transport: fake_transport(answers, [])) { |*| flunk } }
      end
      assert_equal message, error.message, reason
    end
  end

  test 'an HTTPS tunnel the egress proxy did not open reports the same way' do
    refused = response(Net::HTTPBadGateway, '502', 'X-Smokescreen-Error' => 'Failed to connect to remote host: connection refused')
    tunnel = ->(_target, _headers, &_blk) { raise Net::HTTPFatalError.new('502 "Bad gateway"', refused) }
    error = assert_raises(OutboundHttp::Error) do
      with_public_dns { OutboundHttp.get('https://files.example.org/f', transport: tunnel) { |*| flunk } }
    end
    assert_equal 'The remote server refused the connection', error.message

    denied = response(Net::HTTPProxyAuthenticationRequired, '407', 'X-Smokescreen-Error' => 'denied')
    tunnel = ->(_target, _headers, &_blk) { raise Net::HTTPClientException.new('407', denied) }
    assert_raises(OutboundUrlGuard::Blocked) do
      with_public_dns { OutboundHttp.get('https://files.example.org/f', transport: tunnel) { |*| flunk } }
    end
  end

  test 'per-hop headers are computed for each URL' do
    calls = []
    answers = {
      'https://files.example.org/d' => response(Net::HTTPFound, '302', 'Location' => 'https://cdn.example.net/s'),
      'https://cdn.example.net/s' => response(Net::HTTPOK, '200')
    }
    headers_for = ->(url) { url.include?('files.example.org') ? { 'Authorization' => 'Bearer t' } : {} }
    with_public_dns do
      OutboundHttp.get('https://files.example.org/d', headers_for: headers_for, transport: fake_transport(answers, calls)) { |*| :ok }
    end
    assert_equal 'Bearer t', calls[0][2]['Authorization']
    assert_nil calls[1][2]['Authorization'], 'the token must not follow the redirect to another host'
  end

  test 'probe returns the final URL and Content-Length' do
    answers = {
      'https://files.example.org/d' => response(Net::HTTPFound, '302', 'Location' => 'https://cdn.example.net/s'),
      'https://cdn.example.net/s' => response(Net::HTTPOK, '200', 'Content-Length' => '1234')
    }
    probe = with_public_dns { OutboundHttp.probe('https://files.example.org/d', transport: fake_transport(answers, [])) }
    assert_equal 'https://cdn.example.net/s', probe.url
    assert_equal 1234, probe.content_length
    assert_equal '93.184.216.35', probe.target.address
  end

  test 'curl is pinned to the checked address, or sent through the proxy' do
    target = OutboundUrlGuard::Target.new(uri: URI('https://cdn.example.net/s'), host: 'cdn.example.net', port: 443,
                                          address: '93.184.216.35')
    assert_equal ['--noproxy', '*', '--connect-to', '::93.184.216.35:443'], UrlDownloadService.curl_routing_args(target)

    v6 = OutboundUrlGuard::Target.new(uri: URI('https://cdn.example.net/s'), host: 'cdn.example.net', port: 443,
                                      address: '2606:2800:220:1::1')
    assert_equal '::[2606:2800:220:1::1]:443', UrlDownloadService.curl_routing_args(v6).last

    ENV['OUTBOUND_PROXY_URL'] = 'http://egress_proxy:4750'
    assert_equal ['--proxy', 'http://egress_proxy:4750'], UrlDownloadService.curl_routing_args(target)
  end

  test 'curl errors are reported without host details' do
    assert_equal 'Download failed (HTTP 403)',
                 UrlDownloadService.curl_error_message(22, 'curl: (22) The requested URL returned error: 403')
    assert_equal 'Could not connect to the remote server',
                 UrlDownloadService.curl_error_message(7, 'curl: (7) Failed to connect to 93.184.216.35 port 443')
  end
  test 'a body cut short of its Content-Length raises instead of ending as if whole' do
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    thread = Thread.new do
      client = server.accept
      client.readpartial(4096)
      client.write("HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\nshort")
      client.close
    end
    target = OutboundUrlGuard::Target.new(uri: URI("http://127.0.0.1:#{port}/f"), host: '127.0.0.1', port: port,
                                          address: '127.0.0.1')
    received = +''
    assert_raises(EOFError) do
      OutboundHttp.send(:transport, target, {}) { |res| res.read_body { |chunk| received << chunk } }
    end
    assert_equal 'short', received
  ensure
    thread&.join(5)
    server&.close
  end

  test 'an interrupted download gets its own message' do
    transport = ->(_target, _headers, &blk) { blk.call(response(Net::HTTPOK, '200', 'Content-Length' => '100')) }
    error = with_public_dns do
      assert_raises(OutboundHttp::Error) do
        OutboundHttp.get('https://files.example.org/f', transport: transport) { |*| raise EOFError, 'end of file reached' }
      end
    end
    assert_equal 'The download was interrupted: the connection closed before the end of the file', error.message
  end

  test 'a connection reset while the body streams is an interruption, a disk error is not' do
    transport = ->(_target, _headers, &blk) { blk.call(response(Net::HTTPOK, '200', 'Content-Length' => '100')) }
    with_public_dns do
      error = assert_raises(OutboundHttp::Interrupted) do
        OutboundHttp.get('https://files.example.org/f', transport: transport) { |*| raise Errno::ECONNRESET }
      end
      assert_equal 'The download was interrupted: the remote server reset the connection', error.message
      assert_raises(Errno::ENOSPC) do
        OutboundHttp.get('https://files.example.org/f', transport: transport) { |*| raise Errno::ENOSPC }
      end
    end
  end
end
