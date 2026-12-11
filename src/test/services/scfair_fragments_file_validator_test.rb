# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

# schema_atac.md "scATAC-seq Asset: Fragments File": the content checks of the fragments file, from the summary
# lib/scfair/scfair_fragments_check.py writes (the runner is stubbed here; the script has its own self-test).
class ScfairFragmentsFileValidatorTest < TestBaseWithoutFixtures
  RunnerStub = Struct.new(:result, :error) do
    def summary(fragments_path:, dataset_path:)
      raise error if error

      result
    end
  end

  LookupStub = Struct.new(:list, :calls) do
    def genome_sequences_at_release(organism_term:, release:, assembly: nil)
      calls << [organism_term, release, assembly]
      list
    end
  end

  HUMAN = AsapData::EnsemblGenomeSequences::List.new(
    assembly: 'GRCh38', fasta: 'Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz',
    lengths: { '1' => 248_956_422, 'MT' => 16_569, 'chrUn_x' => 500 }
  )

  def field_values
    { 'uns/organism_ontology_term_id' => ['NCBITaxon:9606'], 'uns/ensembl_release' => ['115'],
      'uns/ensembl_assembly' => ['GRCh38'] }
  end

  def good_summary(**overrides)
    {
      'bgzf' => { 'valid' => true, 'blocks' => 3, 'eof_marker' => true },
      'rows' => 1200,
      'issues' => {},
      'chromosomes' => [{ 'name' => '1', 'rows' => 1000, 'max_end' => 248_000_000 },
                        { 'name' => 'MT', 'rows' => 200, 'max_end' => 16_569 }],
      'obs' => { 'source' => 'obs/_index', 'n_obs' => 2, 'missing_count' => 0, 'missing_examples' => [],
                 'distinct_barcodes_in_obs' => 2, 'distinct_barcodes_not_in_obs' => 0 }
    }.merge(overrides.transform_keys(&:to_s))
  end

  def validate(summary: nil, error: nil, list: HUMAN, values: field_values)
    calls = []
    result = Scfair::FragmentsFileValidator.new(
      fragments_path: '/p/parsing/dna_accessibility.tsv.bgz', dataset_path: '/p/parsing/output.h5ad',
      field_values: values, format: 'h5ad', lookup: LookupStub.new(list, calls), runner: RunnerStub.new(summary, error)
    ).call
    [result, calls]
  end

  def check(result, field)
    result[:valid_checks].find { |entry| entry[:field] == field }
  end

  test 'a valid fragments file passes the three checks' do
    result, calls = validate(summary: good_summary)

    assert_empty result[:errors]
    assert_empty result[:warnings]
    assert_equal [%w[NCBITaxon:9606 115 GRCh38]], calls
    assert_equal %w[passed passed passed], %w[format chromosomes barcodes].map { |c| check(result, "extension.atac.fragments.#{c}")[:status] }
    assert_match(/bgzip-compressed with 1200 rows/, check(result, 'extension.atac.fragments.format')[:message])
    assert_match(/2 chromosomes, all sequence names of Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz \(Ensembl release 115\)/,
                 check(result, 'extension.atac.fragments.chromosomes')[:message])
    assert_match(/Every one of the 2 obs index values \(obs\/_index\)/, check(result, 'extension.atac.fragments.barcodes')[:message])
  end

  test 'row rules fail the format check with counts and examples, in schema order' do
    issues = {
      'unsorted_start' => { 'count' => 2, 'examples' => ['line 9: 1\t50 after 1\t90'] },
      'header_line' => { 'count' => 1, 'examples' => ['line 1: # id=x'] },
      'count_below_one' => { 'count' => 4, 'examples' => %w[a b c d] }
    }
    result, = validate(summary: good_summary(issues: issues))

    message = check(result, 'extension.atac.fragments.format')[:message]
    assert_equal 'failed', check(result, 'extension.atac.fragments.format')[:status]
    assert_match(/\AThe fragments file does not follow schema_atac.md: header lines beginning with "#" MUST NOT be included \(1 rows, e.g. line 1: # id=x\); the read count MUST be 1 or greater \(4 rows, e.g. a; b; c\); the file MUST be sorted by the second column/,
                 message)
    assert_equal 'passed', check(result, 'extension.atac.fragments.chromosomes')[:status]
  end

  test 'a file that is not bgzip fails and the other checks are skipped' do
    summary = good_summary('bgzf' => { 'valid' => false, 'error' => 'not a BGZF block at byte 0' }, 'rows' => 0,
                           'chromosomes' => [])
    result, calls = validate(summary: summary)

    assert_match(/MUST be compressed with bgzip so that it can be indexed with tabix \(not a BGZF block at byte 0\)/,
                 check(result, 'extension.atac.fragments.format')[:message])
    assert_equal 'skipped', check(result, 'extension.atac.fragments.chromosomes')[:status]
    assert_equal 'skipped', check(result, 'extension.atac.fragments.barcodes')[:status]
    assert_empty calls
  end

  test 'a missing end-of-file block is a warning, an empty file a failure' do
    result, = validate(summary: good_summary('bgzf' => { 'valid' => true, 'eof_marker' => false }))
    assert_equal 'warning', check(result, 'extension.atac.fragments.format')[:status]
    assert_match(/may be truncated/, result[:warnings].first[:message])

    result, = validate(summary: good_summary('rows' => 0, 'chromosomes' => []))
    assert_match(/the fragments file holds no fragment/, check(result, 'extension.atac.fragments.format')[:message])
    assert_equal 'failed', check(result, 'extension.atac.fragments.format')[:status]
  end

  test 'chromosome names must be sequence names of the assembly and ends within their length' do
    chromosomes = [{ 'name' => 'chr1', 'rows' => 7, 'max_end' => 100 }, { 'name' => 'MT', 'rows' => 3, 'max_end' => 16_570 },
                   { 'name' => 'Un_x', 'rows' => 1, 'max_end' => 400 }]
    result, = validate(summary: good_summary(chromosomes: chromosomes))

    message = check(result, 'extension.atac.fragments.chromosomes')[:message]
    assert_equal 'failed', check(result, 'extension.atac.fragments.chromosomes')[:status]
    assert_equal '1 chromosome names are not sequence names of Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz ' \
                 '(e.g. chr1 (7 rows)); the end MUST be at most the length of the chromosome (MT: end 16570 > 16569)', message
  end

  test 'chromosomes are not verified without the sequence list (decision 8)' do
    result, = validate(summary: good_summary, list: nil)

    chromosomes = check(result, 'extension.atac.fragments.chromosomes')
    assert_equal 'warning', chromosomes[:status]
    assert_match(/not verified \(2 chromosomes\): ASAP holds no Ensembl genome sequence list for NCBITaxon:9606, ensembl_release 115/,
                 chromosomes[:message])
    assert_includes result[:warnings].map { |w| w[:field] }, 'extension.atac.fragments.chromosomes'
  end

  test 'every obs index value must be a barcode and every barcode an obs index value' do
    obs = good_summary['obs'].merge('n_obs' => 5, 'missing_count' => 2, 'missing_examples' => %w[AAAC-1 AAAG-1],
                                    'distinct_barcodes_not_in_obs' => 100_000, 'distinct_barcodes_not_in_obs_capped' => true)
    issues = { 'barcode_not_in_obs' => { 'count' => 250_000, 'examples' => ['line 3: TTTT-1'] } }
    result, = validate(summary: good_summary(obs: obs, issues: issues))

    barcodes = check(result, 'extension.atac.fragments.barcodes')
    assert_equal 'failed', barcodes[:status]
    assert_match(/2 of 5 have no fragment \(e.g. AAAC-1, AAAG-1\)/, barcodes[:message])
    assert_match(/250000 rows \(100000\+ distinct barcodes\) are not \(e.g. line 3: TTTT-1\)/, barcodes[:message])
    # barcode_not_in_obs is reported by the barcode check only
    assert_equal 'passed', check(result, 'extension.atac.fragments.format')[:status]
  end

  # The obs index is required: a dataset whose index cannot be read (an encoding the decoder does not read, missing
  # values, a dataset the input guard refuses) fails the barcode check instead of leaving it as a warning.
  test 'an unreadable obs index fails the barcode check' do
    result, = validate(summary: good_summary(obs: { 'error' => "ValueError: obs index 'cell_id' has 1 missing values" }))
    barcodes = check(result, 'extension.atac.fragments.barcodes')
    assert_equal 'failed', barcodes[:status]
    assert_match(/could not be read to check it \(ValueError: obs index 'cell_id' has 1 missing values\)/, barcodes[:message])
    assert_includes result[:errors].map { |e| e[:field] }, 'extension.atac.fragments.barcodes'

    result, = validate(summary: good_summary(obs: {}))
    assert_equal 'warning', check(result, 'extension.atac.fragments.barcodes')[:status], 'No dataset given'
  end

  test 'a fragments file too large to check within the limits fails the format check' do
    result, = validate(error: Scfair::FragmentsCheckRunner::LimitExceeded.new(
      'the file is too large or took too long to check: the check stopped after 4 hours'
    ))
    assert_equal ['extension.atac.fragments.format'], result[:errors].map { |e| e[:field] }
    assert_equal 'The fragments file could not be checked: the file is too large or took too long to check: ' \
                 'the check stopped after 4 hours', check(result, 'extension.atac.fragments.format')[:message]
    assert_equal 'skipped', check(result, 'extension.atac.fragments.barcodes')[:status]
  end

  test 'a failed run gives a warning, not a failure' do
    result, = validate(error: Scfair::FragmentsCheckRunner::Error.new('ASAP_RUN_CONTAINER is not set'))
    assert_empty result[:errors]
    assert_equal [{ field: 'extension.atac.fragments.format', status: 'warning',
                    message: 'Fragments file content not verified: the fragments check could not run (ASAP_RUN_CONTAINER is not set)' }],
                 result[:valid_checks]
  end
end
