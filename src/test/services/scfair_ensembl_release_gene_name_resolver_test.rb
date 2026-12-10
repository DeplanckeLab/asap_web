# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'tmpdir'

class ScfairEnsemblReleaseGeneNameResolverTest < TestBaseWithoutFixtures
  test 'resolves display gene names for ensembl release from local dumps' do
    resolver = Scfair::EnsemblReleaseGeneNameResolver.new
    skip 'Local Ensembl data unavailable' unless resolver.available?

    resolver.preload!(
      db_type: :vertebrates,
      ensembl_db_name: 'homo_sapiens',
      release: 114,
      ensembl_ids: %w[ENSG00000237491 ENSG00000241860 ENSG00000272512]
    )

    assert_equal 'LINC01409', resolver.gene_name_for(
      'ENSG00000237491',
      db_type: :vertebrates,
      ensembl_db_name: 'homo_sapiens',
      release: 114
    )
    assert_equal 'ENSG00000241860', resolver.gene_name_for(
      'ENSG00000241860',
      db_type: :vertebrates,
      ensembl_db_name: 'homo_sapiens',
      release: 114
    )
    assert_equal 'ENSG00000272512', resolver.gene_name_for(
      'ENSG00000272512',
      db_type: :vertebrates,
      ensembl_db_name: 'homo_sapiens',
      release: 114
    )
  end

  # Local Ensembl dump of one release, written as the MySQL table dumps ASAP keeps (tab-separated, no header).
  def with_fake_ensembl_dump
    Dir.mktmpdir('scfair_ensembl_') do |base|
      dir = File.join(base, 'vertebrates', '114', 'homo_sapiens')
      FileUtils.mkdir_p(dir)
      gene = lambda do |id, biotype, seq_region_id, xref, stable_id|
        [id, biotype, '1', seq_region_id, '100', '900', '1', xref, 'ensembl', 'desc', '1', '1', stable_id, '1', '', ''].join("\t")
      end
      File.write(File.join(dir, 'gene.txt'), [
        gene.call('1', 'protein_coding', '10', '501', 'ENSG00000141510'),
        gene.call('2', 'Mt_tRNA', '12', '\\N', 'ENSG00000210049')
      ].join("\n") + "\n")
      File.write(File.join(dir, 'xref.txt'), "501\t1\tTP53\tTP53\t1\tdesc\n")
      File.write(File.join(dir, 'seq_region.txt'), [
        "10\t17\t1\t83257441",
        "11\t17\t2\t81195210",
        "12\tMT\t1\t16569",
        "13\tY\t2\t59373566",
        "14\tAC000001.1\t3\t40000"
      ].join("\n") + "\n")
      previous = ENV['ENSEMBL_DATA_DIR']
      ENV['ENSEMBL_DATA_DIR'] = base
      yield
    ensure
      ENV['ENSEMBL_DATA_DIR'] = previous
    end
  end

  test 'keeps the gene type and Ensembl sequence name of each preloaded gene' do
    with_fake_ensembl_dump do
      resolver = Scfair::EnsemblReleaseGeneNameResolver.new
      source = { db_type: :vertebrates, ensembl_db_name: 'homo_sapiens', release: 114 }
      resolver.preload!(**source, ensembl_ids: %w[ENSG00000141510 ENSG00000210049])

      assert_equal 'TP53', resolver.gene_name_for('ENSG00000141510', **source)
      assert_equal({ biotype: 'protein_coding', chromosome: '17' }, resolver.gene_annotation_for('ENSG00000141510', **source))
      assert_equal({ biotype: 'Mt_tRNA', chromosome: 'MT' }, resolver.gene_annotation_for('ENSG00000210049', **source))
      assert_nil resolver.gene_annotation_for('ENSG00000000003', **source)
    end
  end

  # Decision 7: the names and lengths of the release's genome FASTA come from the list loaded by
  # rake asap_data:load_genome_sequences, not from the seq_region table of the dump.
  test 'reads the genome sequence list of a release' do
    with_fake_ensembl_dump do
      path = AsapData::EnsemblGenomeSequences.path_in(
        ENV.fetch('ENSEMBL_DATA_DIR'), division: :vertebrates, release: 114, ensembl_db_name: 'homo_sapiens'
      )
      AsapData::EnsemblGenomeSequences.write!(path, AsapData::EnsemblGenomeSequences::List.new(
        assembly: 'GRCh38', fasta: 'Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz', source: 'test',
        division: 'vertebrates', release: 114, lengths: { '17' => 83_257_441, 'MT' => 16_569, 'KI270728.1' => 1_872_759 }
      ))
      resolver = Scfair::EnsemblReleaseGeneNameResolver.new

      list = resolver.genome_sequences(db_type: :vertebrates, ensembl_db_name: 'homo_sapiens', release: 114)
      assert_equal 'GRCh38', list.assembly
      assert_equal 'Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz', list.fasta
      assert_equal({ '17' => 83_257_441, 'MT' => 16_569, 'KI270728.1' => 1_872_759 },
                   resolver.sequence_lengths(db_type: :vertebrates, ensembl_db_name: 'homo_sapiens', release: '114'))
      # the seq_region table of the dump is no longer read: no list, no lengths
      assert_nil resolver.sequence_lengths(db_type: :vertebrates, ensembl_db_name: 'homo_sapiens', release: 113)
      assert_nil resolver.genome_sequences(db_type: :vertebrates, ensembl_db_name: 'homo_sapiens', release: nil)
    end
  end
end
