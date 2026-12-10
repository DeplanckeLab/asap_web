# frozen_string_literal: true

require_relative '../services/test_base_without_fixtures'
require 'minitest/mock'
require 'stringio'
require 'tmpdir'

# Decision 7: the sequence names and lengths of the genome FASTA the schema names (dna.primary_assembly if Ensembl
# provides one for the species, otherwise dna.toplevel), built from the Ensembl FTP and stored per release.
class EnsemblGenomeSequencesTest < TestBaseWithoutFixtures
  SEQ = AsapData::EnsemblGenomeSequences
  HUMAN = 'https://ftp.ensembl.org/pub/release-115/fasta/homo_sapiens/'
  FAI = "1\t248956422\t112\t60\t61\nMT\t16569\t3\t60\t61\nKI270728.1\t1872759\t9\t60\t61\n" \
        "HSCHR6_MHC_COX_CTG1\t4795265\t7\t60\t61\n"

  # A fake Ensembl FTP: directory listings, text files, FASTA header names, FASTA lengths and byte sizes by URL.
  def with_ftp(listings: {}, texts: {}, headers: {}, fasta: {}, sizes: {}, &block)
    calls = []
    SEQ.stub(:list_directory, ->(url) { calls << [:list, url]; listings[url] }) do
      SEQ.stub(:fetch_text, ->(url) { calls << [:text, url]; texts.fetch(url) }) do
        SEQ.stub(:fasta_header_names, ->(url) { calls << [:headers, url]; headers.fetch(url) }) do
          SEQ.stub(:fasta_lengths, ->(url) { calls << [:fasta, url]; fasta.fetch(url) }) do
            SEQ.stub(:content_length, ->(url) { calls << [:size, url]; sizes[url] }) do
              block.call(calls)
            end
          end
        end
      end
    end
  end

  def human_listings(dna)
    { "#{HUMAN}dna/" => dna, "#{HUMAN}dna_index/" => ['Homo_sapiens.GRCh38.dna.toplevel.fa.gz.fai'] }
  end

  test 'primary_assembly is the toplevel index minus the sequences of the alt FASTA' do
    listings = human_listings(%w[Homo_sapiens.GRCh38.dna.alt.fa.gz Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz
                                 Homo_sapiens.GRCh38.dna.toplevel.fa.gz])
    with_ftp(listings: listings, texts: { "#{HUMAN}dna_index/Homo_sapiens.GRCh38.dna.toplevel.fa.gz.fai" => FAI },
             headers: { "#{HUMAN}dna/Homo_sapiens.GRCh38.dna.alt.fa.gz" => %w[HSCHR6_MHC_COX_CTG1] }) do |calls|
      status, list = SEQ.build(division: :vertebrates, release: 115, ensembl_db_name: 'homo_sapiens')

      assert_equal :loaded, status
      assert_equal 'GRCh38', list.assembly
      assert_equal 'Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz', list.fasta
      assert_equal({ '1' => 248_956_422, 'MT' => 16_569, 'KI270728.1' => 1_872_759 }, list.lengths)
      assert_match(/minus the sequences of .*dna\.alt\.fa\.gz/, list.source)
      refute(calls.any? { |kind, _| kind == :fasta }, 'the primary FASTA itself is not downloaded')
    end
  end

  test 'an alt sequence missing from the toplevel index fails the load' do
    listings = human_listings(%w[Homo_sapiens.GRCh38.dna.alt.fa.gz Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz
                                 Homo_sapiens.GRCh38.dna.toplevel.fa.gz])
    with_ftp(listings: listings, texts: { "#{HUMAN}dna_index/Homo_sapiens.GRCh38.dna.toplevel.fa.gz.fai" => FAI },
             headers: { "#{HUMAN}dna/Homo_sapiens.GRCh38.dna.alt.fa.gz" => %w[UNKNOWN_ALT] }) do
      Dir.mktmpdir do |base|
        status, detail = SEQ.load!(division: :vertebrates, release: 115, ensembl_db_name: 'homo_sapiens', base_dir: base)

        assert_equal :failed, status
        assert_match(/1 sequences not in/, detail)
        refute SEQ.path_in(base, division: :vertebrates, release: 115, ensembl_db_name: 'homo_sapiens').exist?
      end
    end
  end

  test 'toplevel only: the index is the list' do
    listings = human_listings(%w[Homo_sapiens.GRCh38.dna.toplevel.fa.gz])
    with_ftp(listings: listings, texts: { "#{HUMAN}dna_index/Homo_sapiens.GRCh38.dna.toplevel.fa.gz.fai" => FAI }) do
      status, list = SEQ.build(division: :vertebrates, release: 115, ensembl_db_name: 'homo_sapiens')

      assert_equal :loaded, status
      assert_equal 'Homo_sapiens.GRCh38.dna.toplevel.fa.gz', list.fasta
      assert_equal 4, list.lengths.size
    end
  end

  test 'primary_assembly without alt FASTA: same size as toplevel loads, a different size is unresolved' do
    dna = %w[Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz Homo_sapiens.GRCh38.dna.toplevel.fa.gz]
    primary = "#{HUMAN}dna/Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz"
    toplevel = "#{HUMAN}dna/Homo_sapiens.GRCh38.dna.toplevel.fa.gz"
    texts = { "#{HUMAN}dna_index/Homo_sapiens.GRCh38.dna.toplevel.fa.gz.fai" => FAI }

    with_ftp(listings: human_listings(dna), texts: texts, sizes: { primary => 100, toplevel => 100 }) do
      status, list = SEQ.build(division: :vertebrates, release: 115, ensembl_db_name: 'homo_sapiens')
      assert_equal :loaded, status
      assert_equal 'Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz', list.fasta
      assert_equal 4, list.lengths.size
    end

    with_ftp(listings: human_listings(dna), texts: texts, sizes: { primary => 90, toplevel => 100 },
             fasta: { primary => { '1' => 248_956_422 } }) do
      status, detail = SEQ.build(division: :vertebrates, release: 115, ensembl_db_name: 'homo_sapiens')
      assert_equal :unresolved, status
      assert_match(/no dna\.alt FASTA/, detail)

      status, list = SEQ.build(division: :vertebrates, release: 115, ensembl_db_name: 'homo_sapiens', allow_fasta: true)
      assert_equal :loaded, status
      assert_equal({ '1' => 248_956_422 }, list.lengths)
      assert_equal primary, list.source
    end
  end

  test 'a release without dna_index needs the FASTA download, and an unknown species is not found' do
    base = 'https://ftp.ensembl.org/pub/release-75/fasta/homo_sapiens/'
    fasta = "#{base}dna/Homo_sapiens.GRCh37.75.dna.primary_assembly.fa.gz"
    listings = { "#{base}dna/" => %w[Homo_sapiens.GRCh37.75.dna.primary_assembly.fa.gz
                                     Homo_sapiens.GRCh37.75.dna.toplevel.fa.gz] }
    with_ftp(listings: listings, fasta: { fasta => { '1' => 249_250_621, 'MT' => 16_569 } }) do
      status, detail = SEQ.build(division: :vertebrates, release: 75, ensembl_db_name: 'homo_sapiens')
      assert_equal :no_index, status
      assert_match(/ALLOW_FASTA_DOWNLOAD/, detail)

      status, list = SEQ.build(division: :vertebrates, release: 75, ensembl_db_name: 'homo_sapiens', allow_fasta: true)
      assert_equal :loaded, status
      assert_equal 'GRCh37', list.assembly
      assert_equal({ '1' => 249_250_621, 'MT' => 16_569 }, list.lengths)

      assert_equal :not_found, SEQ.build(division: :vertebrates, release: 75, ensembl_db_name: 'nope').first
    end
  end

  test 'Ensembl Genomes divisions use the EBI FTP' do
    assert_equal 'https://ftp.ebi.ac.uk/ensemblgenomes/pub/release-62/plants/fasta/', SEQ.fasta_base_url(:plants, 62)
    assert_equal 'https://ftp.ensembl.org/pub/release-115/fasta/', SEQ.fasta_base_url('vertebrates', 115)
    assert_equal 36, SEQ.first_index_release(:metazoa)
    assert_equal 89, SEQ.first_index_release(:vertebrates)
  end

  test 'assembly names come from the FASTA file name' do
    assert_equal 'GRCh38', SEQ.assembly_from_fasta_name('Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz', 115)
    assert_equal 'BDGP6.54', SEQ.assembly_from_fasta_name('Drosophila_melanogaster.BDGP6.54.dna.toplevel.fa.gz', 115)
    assert_equal 'GRCh37', SEQ.assembly_from_fasta_name('Homo_sapiens.GRCh37.75.dna.toplevel.fa.gz', 75)
    assert_nil SEQ.assembly_from_fasta_name('Homo_sapiens.GRCh38.cdna.all.fa.gz', 115)
  end

  test 'a stored list is found again under ENSEMBL_DATA_DIR' do
    Dir.mktmpdir do |base|
      list = SEQ::List.new(assembly: 'GRCm39', fasta: 'Mus_musculus.GRCm39.dna.primary_assembly.fa.gz',
                           source: 'test', division: 'vertebrates', release: 115, lengths: { '1' => 195_154_279 })
      path = SEQ.path_in(base, division: :vertebrates, release: 115, ensembl_db_name: 'mus_musculus')
      SEQ.write!(path, list)

      assert_equal "#{base}/genome_sequences/vertebrates/115/mus_musculus.tsv", path.to_s
      found = SEQ.find(division: 'vertebrates', release: '115', ensembl_db_name: 'mus_musculus', base_dirs: [Pathname.new(base)])
      assert_equal 'GRCm39', found.assembly
      assert_equal 115, found.release
      assert_equal({ '1' => 195_154_279 }, found.lengths)
      assert_nil SEQ.find(division: 'vertebrates', release: 114, ensembl_db_name: 'mus_musculus', base_dirs: [Pathname.new(base)])
      assert_nil SEQ.find(division: 'vertebrates', release: 0, ensembl_db_name: 'mus_musculus', base_dirs: [Pathname.new(base)])
    end
  end

  test 'populate loads the listed species, skips stored lists and counts missing species' do
    listings = human_listings(%w[Homo_sapiens.GRCh38.dna.toplevel.fa.gz])
                 .merge('https://ftp.ensembl.org/pub/release-115/fasta/' => %w[homo_sapiens mus_musculus])
    organisms = [{ ensembl_db_name: 'homo_sapiens', subdomain: 'vertebrates', latest_ensembl_release: 115 },
                 { ensembl_db_name: 'danio_rerio', subdomain: 'vertebrates', latest_ensembl_release: 115 },
                 { ensembl_db_name: 'escherichia_coli', subdomain: 'bacteria', latest_ensembl_release: 62 }]
    with_ftp(listings: listings, texts: { "#{HUMAN}dna_index/Homo_sapiens.GRCh38.dna.toplevel.fa.gz.fai" => FAI }) do
      Dir.mktmpdir do |base|
        log = StringIO.new
        stats = SEQ.populate!(organisms: organisms, base_dir: base, releases: [115], log: log)
        assert_equal({ loaded: 1, not_found: 1 }, stats.to_h)
        assert_match(%r{vertebrates/115/homo_sapiens: loaded 4 sequences}, log.string)

        stats = SEQ.populate!(organisms: organisms, base_dir: base, releases: [115], log: log)
        assert_equal({ exists: 1, not_found: 1 }, stats.to_h)
      end
    end
  end

  test 'release range defaults to the first release with dna_index and the organism latest release' do
    organism = { ensembl_db_name: 'homo_sapiens', subdomain: 'vertebrates', latest_ensembl_release: 91 }
    assert_equal [89, 90, 91], SEQ.organism_releases(organism, :vertebrates, releases: nil, release_from: nil,
                                                                              release_to: nil, allow_fasta: false)
    assert_equal [100, 114], SEQ.organism_releases(organism, :vertebrates, releases: %w[114 100 114], release_from: nil,
                                                                                release_to: nil, allow_fasta: false)
  end
end
