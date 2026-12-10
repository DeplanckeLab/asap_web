# frozen_string_literal: true

require 'json'
require 'net/http'
require 'openssl'

module Scfair
  # UniProtKB accessions of experimental_condition_ontology_term_id ("uniprot:" / "anti-uniprot:" terms), looked up at
  # rest.uniprot.org (maintainer decision, round 3: verify each accession, batched, cached per accession).
  #
  # One search request answers a whole batch: "(accession:A) OR (accession:B) ...". UniProt returns, per accession,
  # its active entry (Swiss-Prot or TrEMBL; uniProtkbId is the entry name, e.g. IL4_HUMAN), or an inactive entry
  # (inactiveReason DELETED; MERGED into mergeDemergeTo, i.e. the accession is now a secondary accession of that entry;
  # DEMERGED into several entries), or nothing (no such accession). Isoform accessions (P05112-2) are asked in a
  # separate request with includeIsoform=true, which would otherwise add every isoform of each canonical accession.
  #
  # Answers are kept in Rails.cache per accession (CACHE_TTL); a failed request (network error, timeout, HTTP error,
  # unreadable body) leaves its accessions :unavailable, which the validator reports as "not verified".
  class UniprotAccessionLookup
    Entry = Struct.new(:accession, :status, :entry_name, :primary_accessions, :reason, keyword_init: true) do
      def active? = status == :active
      def unavailable? = status == :unavailable
    end

    SEARCH_URL = ENV.fetch('SCFAIR_UNIPROT_SEARCH_URL', 'https://rest.uniprot.org/uniprotkb/search')
    BATCH_SIZE = 100
    OPEN_TIMEOUT = Integer(ENV.fetch('SCFAIR_UNIPROT_OPEN_TIMEOUT_SEC', '5'))
    READ_TIMEOUT = Integer(ENV.fetch('SCFAIR_UNIPROT_READ_TIMEOUT_SEC', '10'))
    CACHE_TTL = 7.days
    CACHE_PREFIX = 'scfair/uniprot/v1/'
    USER_AGENT = 'ASAP-scFAIR-validator (https://asap.epfl.ch)'

    # transport: ->(uri) { [http_status_code, body] } (tests inject one; the default uses Net::HTTP).
    def initialize(transport: nil, cache: Rails.cache)
      @transport = transport || method(:http_get)
      @cache = cache
      @entries = {}
    end

    # { accession => Entry } for every accession given (one entry per distinct accession).
    def lookup(accessions)
      wanted = Array(accessions).map { |accession| accession.to_s.strip }.reject(&:empty?).uniq
      missing = wanted.reject { |accession| @entries.key?(accession) || cached!(accession) }
      missing.partition { |accession| accession.include?('-') }.each do |group|
        isoforms = group.first&.include?('-')
        group.each_slice(BATCH_SIZE) { |batch| fetch_batch(batch, include_isoforms: isoforms) }
      end
      wanted.to_h { |accession| [accession, @entries[accession]] }
    end

    private

    def cached!(accession)
      stored = @cache&.read(cache_key(accession))
      return false unless stored.is_a?(Hash)

      @entries[accession] = Entry.new(**stored.symbolize_keys.merge(accession: accession, status: stored['status'].to_s.to_sym))
      true
    rescue StandardError
      false
    end

    def fetch_batch(batch, include_isoforms:)
      uri = search_uri(batch, include_isoforms: include_isoforms)
      code, body = @transport.call(uri)
      unless code.to_i.between?(200, 299)
        return mark_unavailable(batch, "rest.uniprot.org answered HTTP #{code}")
      end

      results = Array(JSON.parse(body.to_s)['results'])
      by_accession = results.each_with_object({}) { |result, out| out[result['primaryAccession'].to_s] ||= result }
      batch.each do |accession|
        entry = entry_from(accession, by_accession[accession])
        @entries[accession] = entry
        store(entry)
      end
    rescue JSON::ParserError => e
      Rails.logger.warn("[UniprotAccessionLookup] unreadable answer: #{e.message}")
      mark_unavailable(batch, 'rest.uniprot.org gave an unreadable answer')
    rescue StandardError => e
      # Network errors and timeouts (Net::OpenTimeout, Net::ReadTimeout), or anything else: validation goes on with a
      # "not verified" warning.
      Rails.logger.warn("[UniprotAccessionLookup] #{e.class}: #{e.message}")
      mark_unavailable(batch, 'rest.uniprot.org could not be reached')
    end

    def entry_from(accession, result)
      return Entry.new(accession: accession, status: :unknown) if result.nil?

      inactive = result['inactiveReason']
      if result['entryType'].to_s == 'Inactive' || inactive.present?
        type = inactive.is_a?(Hash) ? inactive['inactiveReasonType'].to_s : ''
        targets = inactive.is_a?(Hash) ? Array(inactive['mergeDemergeTo']).map(&:to_s) : []
        status = { 'MERGED' => :secondary, 'DEMERGED' => :demerged, 'DELETED' => :deleted }.fetch(type, :inactive)
        reason = inactive.is_a?(Hash) ? inactive['deletedReason'].to_s.presence : nil
        return Entry.new(accession: accession, status: status, primary_accessions: targets, reason: reason)
      end

      Entry.new(accession: accession, status: :active, entry_name: result['uniProtkbId'].to_s)
    end

    def mark_unavailable(batch, reason)
      batch.each { |accession| @entries[accession] = Entry.new(accession: accession, status: :unavailable, reason: reason) }
    end

    def store(entry)
      @cache&.write(cache_key(entry.accession), {
                      'status' => entry.status.to_s, 'entry_name' => entry.entry_name,
                      'primary_accessions' => entry.primary_accessions, 'reason' => entry.reason
                    }, expires_in: CACHE_TTL)
    rescue StandardError => e
      Rails.logger.warn("[UniprotAccessionLookup] cache write failed: #{e.class}: #{e.message}")
    end

    def cache_key(accession)
      "#{CACHE_PREFIX}#{accession}"
    end

    def search_uri(batch, include_isoforms:)
      uri = URI(SEARCH_URL)
      params = {
        'query' => batch.map { |accession| "(accession:#{accession})" }.join(' OR '),
        'fields' => 'accession,id',
        'format' => 'json',
        'size' => [batch.size * 2, 500].min.to_s
      }
      params['includeIsoform'] = 'true' if include_isoforms
      uri.query = URI.encode_www_form(params)
      uri
    end

    def http_get(uri)
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                          open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT) do |http|
        request = Net::HTTP::Get.new(uri)
        request['User-Agent'] = USER_AGENT
        request['Accept'] = 'application/json'
        response = http.request(request)
        [response.code.to_i, response.body]
      end
    end
  end
end
