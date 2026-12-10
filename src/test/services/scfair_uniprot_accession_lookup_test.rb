# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require_relative 'fake_uniprot'

# Round 3, decision 5: UniProt accessions are looked up at rest.uniprot.org, batched and cached per accession.
# The HTTP calls are answered by FakeUniprot (no network).
class ScfairUniprotAccessionLookupTest < TestBaseWithoutFixtures
  def lookup_with(transport, cache: ActiveSupport::Cache::MemoryStore.new)
    Scfair::UniprotAccessionLookup.new(transport: transport, cache: cache)
  end

  test 'classifies active, isoform, TrEMBL, secondary, deleted and unknown accessions' do
    transport = FakeUniprot::Transport.new
    entries = lookup_with(transport).lookup(%w[P05112 P05112-2 A0A0A0MS99 Q14630 A0A008APQ8 C9Z9Z9Z9Z9 P05112])

    assert_equal %w[P05112 P05112-2 A0A0A0MS99 Q14630 A0A008APQ8 C9Z9Z9Z9Z9], entries.keys
    assert_equal [:active, 'IL4_HUMAN'], [entries['P05112'].status, entries['P05112'].entry_name]
    assert_equal [:active, 'IL4_HUMAN'], [entries['P05112-2'].status, entries['P05112-2'].entry_name]
    assert_equal [:active, 'A0A0A0MS99_HUMAN'], [entries['A0A0A0MS99'].status, entries['A0A0A0MS99'].entry_name]
    assert_equal [:secondary, ['P05112']], [entries['Q14630'].status, entries['Q14630'].primary_accessions]
    assert_equal [:deleted, 'Not part of a reference proteome'], [entries['A0A008APQ8'].status, entries['A0A008APQ8'].reason]
    assert_equal :unknown, entries['C9Z9Z9Z9Z9'].status

    # One request for the canonical accessions, one (with includeIsoform) for the isoform.
    assert_equal 2, transport.requests.size
    isoform, canonical = transport.requests.map { |uri| URI.decode_www_form(uri.query).to_h }
                                  .partition { |params| params['includeIsoform'] }.map(&:first)
    assert_equal '(accession:P05112) OR (accession:A0A0A0MS99) OR (accession:Q14630) OR (accession:A0A008APQ8) OR (accession:C9Z9Z9Z9Z9)',
                 canonical['query']
    assert_nil canonical['includeIsoform']
    assert_equal '(accession:P05112-2)', isoform['query']
    assert_equal 'true', isoform['includeIsoform']
    assert transport.requests.all? { |uri| uri.host == 'rest.uniprot.org' && uri.path == '/uniprotkb/search' }
  end

  test 'batches at most BATCH_SIZE accessions per request' do
    transport = FakeUniprot::Transport.new
    accessions = (1..(Scfair::UniprotAccessionLookup::BATCH_SIZE + 1)).map { |i| format('A0A%07d', i) }
    entries = lookup_with(transport).lookup(accessions)

    assert_equal 2, transport.requests.size
    assert(entries.values.all? { |entry| entry.status == :unknown })
  end

  test 'caches each accession: a second lookup does not call UniProt' do
    cache = ActiveSupport::Cache::MemoryStore.new
    first = FakeUniprot::Transport.new
    lookup_with(first, cache: cache).lookup(%w[P05112 Q14630])
    assert_equal 1, first.requests.size

    second = FakeUniprot::Transport.new
    entries = lookup_with(second, cache: cache).lookup(%w[P05112 Q14630 Q99467])
    assert_equal 1, second.requests.size
    assert_equal '(accession:Q99467)', URI.decode_www_form(second.requests.first.query).to_h['query']
    assert_equal 'IL4_HUMAN', entries['P05112'].entry_name
    assert_equal ['P05112'], entries['Q14630'].primary_accessions
    assert_equal 'CD180_HUMAN', entries['Q99467'].entry_name
  end

  test 'an unreachable UniProt or an HTTP error leaves the accessions unavailable, not cached' do
    cache = ActiveSupport::Cache::MemoryStore.new
    entries = lookup_with(FakeUniprot::Unreachable.new, cache: cache).lookup(%w[P05112])
    assert entries['P05112'].unavailable?
    assert_equal 'rest.uniprot.org could not be reached', entries['P05112'].reason

    server_error = ->(_uri) { [503, 'Service Unavailable'] }
    entries = lookup_with(server_error, cache: cache).lookup(%w[P05112])
    assert entries['P05112'].unavailable?
    assert_includes entries['P05112'].reason, 'HTTP 503'

    garbage = ->(_uri) { [200, '<html>'] }
    assert lookup_with(garbage, cache: cache).lookup(%w[P05112])['P05112'].unavailable?

    # Nothing was cached: a reachable UniProt answers next time.
    transport = FakeUniprot::Transport.new
    assert lookup_with(transport, cache: cache).lookup(%w[P05112])['P05112'].active?
    assert_equal 1, transport.requests.size
  end
end
