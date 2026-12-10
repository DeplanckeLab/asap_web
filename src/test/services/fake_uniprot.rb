# frozen_string_literal: true

# Answers of rest.uniprot.org/uniprotkb/search for the UniProt tests, without the network. The entries copy what
# UniProt returned on 2026-12-10 (release 2026_04) for these accessions: active Swiss-Prot and TrEMBL entries, an
# isoform, a secondary accession (inactive MERGED into P05112) and a deleted one. Any other accession has no entry.
module FakeUniprot
  SWISS_PROT = 'UniProtKB reviewed (Swiss-Prot)'
  ENTRIES = {
    'P05112' => { 'entryType' => SWISS_PROT, 'uniProtkbId' => 'IL4_HUMAN' },
    'P05112-2' => { 'entryType' => SWISS_PROT, 'uniProtkbId' => 'IL4_HUMAN' },
    'Q99467' => { 'entryType' => SWISS_PROT, 'uniProtkbId' => 'CD180_HUMAN' },
    'P08575' => { 'entryType' => SWISS_PROT, 'uniProtkbId' => 'PTPRC_HUMAN' },
    'A0A0A0MS99' => { 'entryType' => 'UniProtKB unreviewed (TrEMBL)', 'uniProtkbId' => 'A0A0A0MS99_HUMAN' },
    'Q14630' => { 'entryType' => 'Inactive', 'uniProtkbId' => 'Q14630',
                  'inactiveReason' => { 'inactiveReasonType' => 'MERGED', 'mergeDemergeTo' => ['P05112'] } },
    'A0A008APQ8' => { 'entryType' => 'Inactive', 'uniProtkbId' => 'A0A008APQ8_STAAU',
                      'inactiveReason' => { 'inactiveReasonType' => 'DELETED', 'deletedReason' => 'Not part of a reference proteome' } }
  }.freeze

  # A transport for Scfair::UniprotAccessionLookup that records the requested URIs.
  class Transport
    attr_reader :requests

    def initialize(entries = ENTRIES)
      @entries = entries
      @requests = []
    end

    def call(uri)
      @requests << uri
      params = URI.decode_www_form(uri.query.to_s).to_h
      accessions = params['query'].to_s.scan(/accession:([A-Z0-9-]+)/).flatten
      results = accessions.filter_map do |accession|
        entry = @entries[accession]
        entry && { 'primaryAccession' => accession }.merge(entry)
      end
      [200, { 'results' => results }.to_json]
    end
  end

  # A transport for an unreachable UniProt.
  class Unreachable
    attr_reader :requests

    def initialize
      @requests = []
    end

    def call(uri)
      @requests << uri
      raise Net::OpenTimeout, 'execution expired'
    end
  end
end
