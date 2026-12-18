# frozen_string_literal: true

require 'net/http'
require 'openssl'

# GET requests to user-supplied URLs, with SSRF protection:
# - every hop (the URL and each redirect Location) is checked with OutboundUrlGuard;
# - the connection goes to the address the guard checked (no second DNS lookup), or through the
#   egress proxy named by OUTBOUND_PROXY_URL, which refuses non-public addresses itself;
# - connect / read timeouts are bounded, and a body cut short of its Content-Length is an error;
# - network failures become OutboundHttp::Error with a generic message, so internal details
#   (addresses, ports, TCP errors) are logged but never shown to users.
class OutboundHttp
  class Error < StandardError; end

  class HttpError < Error
    attr_reader :code

    def initialize(code)
      @code = code.to_s
      super("Download failed (HTTP #{@code})")
    end
  end

  # The connection broke while the body was streaming (closed early, reset or timed out): a caller can
  # resume from the bytes it already has with a Range request.
  class Interrupted < Error; end

  # Final 2xx response of a redirect chain, without its body.
  Probe = Struct.new(:url, :target, :content_length, keyword_init: true)

  MAX_REDIRECTS = 5
  OPEN_TIMEOUT = Integer(ENV.fetch('OUTBOUND_OPEN_TIMEOUT_SEC', '15'))
  READ_TIMEOUT = Integer(ENV.fetch('OUTBOUND_READ_TIMEOUT_SEC', '60'))
  USER_AGENT = 'ASAP-external-catalog (https://asap.epfl.ch)'

  NETWORK_ERRORS = [
    SocketError, SystemCallError, IOError, EOFError, Timeout::Error, OpenSSL::SSL::SSLError,
    Net::HTTPBadResponse, Net::ProtocolError
  ].freeze

  # Socket errors while reading a body; any other SystemCallError from the caller's block is the caller's own
  # (e.g. ENOSPC while writing the file).
  BODY_NETWORK_ERRNOS = [
    Errno::ECONNRESET, Errno::ECONNABORTED, Errno::EPIPE, Errno::ETIMEDOUT, Errno::EHOSTUNREACH, Errno::ENETUNREACH
  ].freeze

  class << self
    # Follows redirects and yields (response, target, url) for the final 2xx response; the block may
    # stream response.read_body. Returns the block's value. Leaving the block without reading the body
    # closes the connection, so a probe does not download the file.
    #
    # headers_for: ->(url) { {...} } extra headers per hop (e.g. a token only for its own host).
    def get(url, headers_for: nil, max_redirects: MAX_REDIRECTS, transport: method(:transport))
      current = url.to_s.strip
      in_caller_block = false

      (max_redirects + 1).times do
        target = OutboundUrlGuard.check!(current)
        headers = { 'User-Agent' => USER_AGENT }.merge(headers_for&.call(current) || {})

        next_url = transport.call(target, headers) do |response|
          refuse_if_proxy_denied!(response)

          if response.is_a?(Net::HTTPRedirection)
            redirect_target(target, response)
          elsif response.code.to_i.between?(200, 299)
            in_caller_block = true
            return yield(response, target, current)
          else
            raise HttpError, response.code
          end
        end
        current = next_url
      end

      raise Error, 'Too many redirects while downloading'
    rescue *NETWORK_ERRORS => e
      # A file-system error from the caller's block (e.g. ENOSPC while writing) is not a network failure.
      raise if in_caller_block && e.is_a?(SystemCallError) && BODY_NETWORK_ERRNOS.none? { |k| e.is_a?(k) }

      Rails.logger.warn("[OutboundHttp] #{url}: #{e.class}: #{e.message}")
      raise Interrupted, network_error_message(e) if in_caller_block

      # An HTTPS tunnel the proxy did not open raises with the proxy's answer.
      refuse_if_proxy_denied!(e.response) if e.respond_to?(:response) && e.response
      raise Error, network_error_message(e)
    end

    # Resolves redirects and returns the final URL with its Content-Length, reading no body.
    def probe(url, headers_for: nil, transport: method(:transport))
      get(url, headers_for: headers_for, transport: transport) do |response, target, final_url|
        length = response['Content-Length'].to_i
        Probe.new(url: final_url, target: target, content_length: length.positive? ? length : nil)
      end
    end

    private

    # Opens one connection to the checked target and yields the response of a single GET.
    def transport(target, headers)
      proxy = OutboundUrlGuard.proxy_uri
      http =
        if proxy
          Net::HTTP.new(target.host, target.port, proxy.host, proxy.port)
        else
          Net::HTTP.new(target.host, target.port, nil).tap { |h| h.ipaddr = target.address }
        end
      http.use_ssl = target.uri.scheme == 'https'
      http.open_timeout = OPEN_TIMEOUT
      http.ssl_timeout = OPEN_TIMEOUT
      http.read_timeout = READ_TIMEOUT
      http.write_timeout = READ_TIMEOUT
      # Net::HTTP ignores an end of file before Content-Length bytes by default: a connection cut mid-download
      # (by the remote server, a proxy deadline or the network) would end read_body as if the file were whole.
      http.ignore_eof = false

      http.start do
        request = Net::HTTP::Get.new(target.uri.request_uri, headers)
        http.request(request) { |response| return yield(response) }
      end
    end

    def redirect_target(target, response)
      location = response['location'].to_s.strip
      raise Error, "Download failed (HTTP #{response.code}) without a redirect location" if location.empty?

      URI.join(target.uri.to_s, location).to_s
    rescue URI::Error
      raise Error, 'The server redirected to an invalid URL'
    end

    # Smokescreen marks its own answers with X-Smokescreen-Error: 407 when its egress rules refuse the destination
    # (a blocked URL), 502 or 504 when it could not reach an allowed destination (the remote server refused the
    # connection, was unreachable or did not answer): a network error, not a blocked URL.
    PROXY_DENIED_STATUS = '407'

    def refuse_if_proxy_denied!(response)
      reason = response['X-Smokescreen-Error'].to_s
      return if reason.blank?

      Rails.logger.warn("[OutboundHttp] egress proxy #{response.code}: #{reason}")
      raise OutboundUrlGuard::Blocked, OutboundUrlGuard::BLOCKED_MESSAGE if response.code.to_s == PROXY_DENIED_STATUS

      raise Error, proxy_unreachable_message(response.code.to_s, reason)
    end

    def proxy_unreachable_message(code, reason)
      if code == '504' || reason.match?(/timeout|timed out/i)
        'The remote server did not respond in time'
      elsif reason.match?(/connection refused/i)
        'The remote server refused the connection'
      else
        'Could not connect to the remote server'
      end
    end

    def network_error_message(error)
      case error
      when Timeout::Error then 'The remote server did not respond in time'
      when EOFError then 'The download was interrupted: the connection closed before the end of the file'
      when Errno::ECONNRESET, Errno::ECONNABORTED, Errno::EPIPE
        'The download was interrupted: the remote server reset the connection'
      when OpenSSL::SSL::SSLError then 'Could not establish a secure (HTTPS) connection to the remote server'
      when SocketError then 'Could not resolve the remote server'
      else 'Could not connect to the remote server'
      end
    end
  end
end
