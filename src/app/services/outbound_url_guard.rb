# frozen_string_literal: true

require 'ipaddr'
require 'socket'
require 'uri'

# Decides whether the server may fetch a user-supplied URL (SSRF protection).
#
# A URL is allowed only when it is plain http(s) on an allowed port, carries no userinfo, and
# every address its host resolves to is a public unicast address. The checked address is returned
# so the caller connects to that address (Net::HTTP#ipaddr=, curl --connect-to): a DNS answer
# that changes between the check and the connection (DNS rebinding) cannot redirect the request.
#
# Every redirect hop must be checked again: see OutboundHttp.
#
# Configuration (comma-separated, read on each call):
#   OUTBOUND_ALLOWED_PORTS  ports allowed besides 80 and 443
#   OUTBOUND_DENY_RANGES    extra CIDRs to refuse, e.g. an institution's public ranges that host
#                           intranet-only services (EPFL: 128.178.0.0/15)
#   OUTBOUND_ALLOW_HOSTS    hostnames exempt from OUTBOUND_DENY_RANGES (never from the built-in ranges)
#   OUTBOUND_PROXY_URL      egress proxy for the download itself (see OutboundHttp)
class OutboundUrlGuard
  # Message is safe to show to users: it never contains a resolved address.
  class Blocked < StandardError; end

  Target = Struct.new(:uri, :host, :port, :address, keyword_init: true) do
    # Host part for curl --connect-to / logging (IPv6 in brackets).
    def address_for_url
      address.include?(':') ? "[#{address}]" : address
    end
  end

  DEFAULT_PORTS = [80, 443].freeze

  # Non-public IPv4 / IPv6 space (IANA special-purpose registries). IPv4-mapped and IPv4-compatible
  # IPv6 addresses are checked as their IPv4 address; 6to4 and NAT64 prefixes, which embed an IPv4
  # address, are refused outright.
  BLOCKED_RANGES = %w[
    0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24
    192.0.2.0/24 192.88.99.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24
    224.0.0.0/4 240.0.0.0/4
    ::/128 ::1/128 ::/96 64:ff9b::/96 64:ff9b:1::/48 100::/64 2001::/23 2001:db8::/32 2002::/16
    fc00::/7 fe80::/10 fec0::/10 ff00::/8
  ].map { |cidr| IPAddr.new(cidr) }.freeze

  BLOCKED_MESSAGE = 'This URL is not allowed: it must point to a public server on the internet.'

  class << self
    # @return [Target] the parsed URL and the checked address to connect to
    # @raise [Blocked] with a message that can be shown to the user
    def check!(url, resolver: method(:resolve))
      uri = parse!(url)
      host = uri.hostname.to_s.downcase.delete_suffix('.')
      port = uri.port

      raise Blocked, 'URL must use HTTP or HTTPS' unless uri.is_a?(URI::HTTP) && %w[http https].include?(uri.scheme)
      raise Blocked, 'URL has no host' if host.blank?
      raise Blocked, 'URLs with a user name or password are not supported' if uri.userinfo.present?
      raise Blocked, "Port #{port} is not allowed: use a URL on port 80 or 443" unless allowed_ports.include?(port)

      literal = ip_literal(host)
      if literal.nil? && !host.include?('.')
        # Single-label names (localhost, Docker service names like "redis") are internal by definition.
        raise Blocked, BLOCKED_MESSAGE
      end

      addresses = literal ? [literal] : resolver.call(host)
      raise Blocked, "Could not resolve host #{host}" if addresses.blank?

      ips = addresses.map { |a| normalize(a) }
      ips.each { |ip| refuse!(host, ip) if blocked?(host, ip) }

      Target.new(uri: uri, host: host, port: port, address: ips.first.to_s)
    end

    def allowed?(url, resolver: method(:resolve))
      check!(url, resolver: resolver)
      true
    rescue Blocked
      false
    end

    def blocked_address?(address, host: nil)
      blocked?(host, normalize(address))
    rescue IPAddr::InvalidAddressError
      true
    end

    def proxy_uri
      raw = ENV['OUTBOUND_PROXY_URL'].to_s.strip
      return nil if raw.empty?

      uri = URI.parse(raw)
      raise ArgumentError, "OUTBOUND_PROXY_URL must be an http:// URL (got #{raw})" unless uri.is_a?(URI::HTTP) && uri.host.present?

      uri
    end

    def resolve(host)
      Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address).uniq
    rescue SocketError
      []
    end

    private

    # Refuses what curl, browsers and Ruby's URI parser read differently (backslashes, whitespace,
    # control characters), so the host checked here is the host the downloader contacts.
    def parse!(url)
      raw = url.to_s.strip
      raise Blocked, 'No URL provided' if raw.empty?
      raise Blocked, 'URL contains characters that are not allowed' if raw.match?(/[\\\s\x00-\x1f\x7f]/)

      URI.parse(raw)
    rescue URI::InvalidURIError
      raise Blocked, 'Invalid URL'
    end

    def ip_literal(host)
      return nil unless host.match?(/\A[0-9a-f:.\[\]]+\z/i) && (host.include?(':') || host.match?(/\A[\d.]+\z/))

      IPAddr.new(host.delete('[]')).to_s
    rescue IPAddr::InvalidAddressError
      # Shorthand IPv4 forms such as 127.1 or 2130706433 are not valid IPAddr input but are accepted
      # by resolvers: refuse them rather than guess.
      raise Blocked, BLOCKED_MESSAGE
    end

    def normalize(address)
      ip = IPAddr.new(address.to_s.sub(/%.*\z/, ''))
      ip = ip.native if ip.ipv6? && (ip.ipv4_mapped? || ip.ipv4_compat?)
      ip
    end

    def blocked?(host, ip)
      return true if BLOCKED_RANGES.any? { |range| range.family == ip.family && range.include?(ip) }
      return false if host && extra_allowed_hosts.include?(host)

      extra_deny_ranges.any? { |range| range.family == ip.family && range.include?(ip) }
    end

    def refuse!(host, ip)
      Rails.logger.warn("[OutboundUrlGuard] refused #{host} -> #{ip}")
      raise Blocked, BLOCKED_MESSAGE
    end

    def allowed_ports
      DEFAULT_PORTS + env_list('OUTBOUND_ALLOWED_PORTS').filter_map { |p| Integer(p, exception: false) }
    end

    def extra_deny_ranges
      env_list('OUTBOUND_DENY_RANGES').filter_map do |cidr|
        IPAddr.new(cidr)
      rescue IPAddr::InvalidAddressError
        Rails.logger.error("[OutboundUrlGuard] ignoring invalid OUTBOUND_DENY_RANGES entry #{cidr.inspect}")
        nil
      end
    end

    def extra_allowed_hosts
      env_list('OUTBOUND_ALLOW_HOSTS').map { |h| h.downcase.delete_suffix('.') }
    end

    def env_list(name)
      ENV.fetch(name, '').split(',').map(&:strip).reject(&:empty?)
    end
  end
end
