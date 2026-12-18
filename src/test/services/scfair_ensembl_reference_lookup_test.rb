# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'
require 'tmpdir'

class ScfairEnsemblReferenceLookupTest < TestBaseWithoutFixtures
  test 'gene_for_reference_and_index resolves gene_name from ASAP genes by ensembl id' do
    lookup = Scfair::EnsemblReferenceLookup.new
    skip 'ASAP reference genes unavailable' unless lookup.remote_available?

    organism = lookup.remote_organism_for_tax_id(9606)
    skip 'Homo sapiens reference organism unavailable' unless organism

    gene = lookup.gene_for_reference_and_index('NCBITaxon:9606', 'ENSG00000141510')
    skip 'TP53 reference gene unavailable' unless gene

    expected = lookup.expected_feature_name(
      feature_reference: 'NCBITaxon:9606',
      index_id: 'ENSG00000141510',
      biotype: 'gene'
    )

    assert_equal 'TP53', gene.name
    assert_equal 'TP53', expected
  end

  test 'expected_feature_name uses ensembl release gene names when available' do
    lookup = Scfair::EnsemblReferenceLookup.new
    skip 'ASAP reference genes unavailable' unless lookup.remote_available?
    # The asap_data test database is structure-only unless reference data was loaded into it.
    skip 'Homo sapiens reference organism unavailable' unless lookup.remote_organism_for_tax_id(9606)

    resolver = Scfair::EnsemblReleaseGeneNameResolver.new
    skip 'Local Ensembl data unavailable' unless resolver.available?

    lookup = Scfair::EnsemblReferenceLookup.new(release_gene_names: resolver)
    lookup.preload_release_gene_names(
      feature_reference: 'NCBITaxon:9606',
      release: 114,
      ensembl_ids: %w[ENSG00000237491 ENSG00000241860]
    )

    assert_equal 'LINC01409', lookup.expected_feature_name(
      feature_reference: 'NCBITaxon:9606',
      index_id: 'ENSG00000237491',
      biotype: 'gene',
      release: 114
    )
    assert_equal 'ENSG00000241860', lookup.expected_feature_name(
      feature_reference: 'NCBITaxon:9606',
      index_id: 'ENSG00000241860',
      biotype: 'gene',
      release: 114
    )
  end

  # A local Ensembl dump of release 114 (homo_sapiens): TP53 named, MT-TF without a display xref (no gene_name).
  def with_fake_release_dump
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
      File.write(File.join(dir, 'seq_region.txt'), "10\t17\t1\t83257441\n12\tMT\t1\t16569\n")
      previous = ENV['ENSEMBL_DATA_DIR']
      ENV['ENSEMBL_DATA_DIR'] = base
      yield
    ensure
      ENV['ENSEMBL_DATA_DIR'] = previous
    end
  end

  # A lookup on the fake dump whose ASAP organism and current gene table are stubbed: every current gene is named
  # "CURRENT-NAME".
  def fake_dump_lookup
    lookup = Scfair::EnsemblReferenceLookup.new(release_gene_names: Scfair::EnsemblReleaseGeneNameResolver.new)
    organism = Struct.new(:id, :ensembl_db_name, :ensembl_subdomain_id).new(1, 'homo_sapiens', 1)
    lookup.define_singleton_method(:remote_available?) { true }
    lookup.define_singleton_method(:remote_organism_for_tax_id) { |_tax_id| organism }
    lookup.define_singleton_method(:ensembl_subdomain_for_organism) { |_organism| :vertebrates }
    lookup.define_singleton_method(:gene_for_reference_and_index) { |_reference, _index| Struct.new(:name).new('CURRENT-NAME') }
    lookup
  end

  def expected_name(lookup, index_id, release: 114)
    lookup.expected_feature_name(feature_reference: 'NCBITaxon:9606', index_id: index_id, biotype: 'gene', release: release)
  end

  # schema.md feature_name: "If a gene_name attribute is not assigned, then this MUST default to the var.index
  # feature identifier." ASAP's current gene name stands in only when the release's gene tables are not in ASAP.
  test 'expected_feature_name defaults to the index identifier when the release assigns no gene_name' do
    with_fake_release_dump do
      lookup = fake_dump_lookup
      lookup.preload_release_gene_names(feature_reference: 'NCBITaxon:9606', release: 114,
                                        ensembl_ids: %w[ENSG00000141510 ENSG00000210049 ENSG00000999999])

      assert_equal 'TP53', expected_name(lookup, 'ENSG00000141510')
      assert_equal 'ENSG00000210049', expected_name(lookup, 'ENSG00000210049')
      # Read in the release's tables but absent from them: no gene_name assigned either.
      assert_equal 'ENSG00000999999', expected_name(lookup, 'ENSG00000999999')
      # No gene tables for release 113 in ASAP: the current gene name stands in.
      assert_equal 'CURRENT-NAME', expected_name(lookup, 'ENSG00000210049', release: 113)
    end
  end

  # Neither the release's tables nor ASAP's current genes hold the gene (an Ensembl species ASAP does not hold, or no
  # gene database): no name to compare with, nil, never the index (VarCrossFieldValidator: not verified).
  test 'expected_feature_name is nil for a gene ASAP holds in no gene table' do
    lookup = Scfair::EnsemblReferenceLookup.new
    lookup.define_singleton_method(:release_tables_read?) { |**_kwargs| false }
    lookup.define_singleton_method(:release_gene_name) { |**_kwargs| nil }
    lookup.define_singleton_method(:remote_available?) { false }
    assert_nil expected_name(lookup, 'ENSG00000141510')

    lookup.define_singleton_method(:remote_available?) { true }
    lookup.define_singleton_method(:gene_for_reference_and_index) { |_reference, _index| nil }
    assert_nil expected_name(lookup, 'ENSG00000141510')

    lookup.define_singleton_method(:gene_for_reference_and_index) { |_reference, _index| Struct.new(:name).new('') }
    assert_equal 'ENSG00000141510', expected_name(lookup, 'ENSG00000141510')
  end

  # var, raw.var and the perturb intended features share one lookup and preload their own identifiers.
  test 'a later preload of the same release reads the identifiers not read yet' do
    with_fake_release_dump do
      lookup = fake_dump_lookup
      lookup.preload_release_gene_names(feature_reference: 'NCBITaxon:9606', release: 114, ensembl_ids: %w[ENSG00000141510])
      assert_equal 'CURRENT-NAME', expected_name(lookup, 'ENSG00000210049')

      lookup.preload_release_gene_names(feature_reference: 'NCBITaxon:9606', release: 114, ensembl_ids: %w[ENSG00000210049])
      assert_equal 'ENSG00000210049', expected_name(lookup, 'ENSG00000210049')
      assert_equal 'TP53', expected_name(lookup, 'ENSG00000141510')
      assert_equal({ biotype: 'Mt_tRNA', chromosome: 'MT' },
                   lookup.gene_annotation_at_release(feature_reference: 'NCBITaxon:9606', ensembl_id: 'ENSG00000210049', release: 114))
    end
  end

  test 'resolve_release_for_gene_reference prefers declared release' do
    lookup = Scfair::EnsemblReferenceLookup.new
    release = lookup.resolve_release_for_gene_reference(
      feature_reference: 'NCBITaxon:9606',
      ensembl_release: '114',
      ensembl_assembly: 'GRCh38.p14'
    )

    assert_equal 114, release
  end

  test 'resolve_release_for_gene_reference uses assembly latest release when release missing' do
    lookup = Scfair::EnsemblReferenceLookup.new
    # The asap_data test database is structure-only unless reference data was loaded into it.
    skip 'ASAP assemblies unavailable' unless lookup.remote_available? && lookup.assemblies_for_tax_id(9606).any?

    release = lookup.resolve_release_for_gene_reference(
      feature_reference: 'NCBITaxon:9606',
      ensembl_assembly: 'GRCh38.p13'
    )

    assert_equal 109, release
  end

  test 'resolve_release_for_gene_reference uses latest local release when release and assembly missing' do
    lookup = Scfair::EnsemblReferenceLookup.new
    skip 'Local Ensembl data unavailable' unless Scfair::EnsemblReleaseGeneNameResolver.new.available?
    # The asap_data test database is structure-only unless reference data was loaded into it.
    skip 'Homo sapiens reference organism unavailable' unless lookup.remote_organism_for_tax_id(9606)

    # Expected: the highest release folder on disk holding homo_sapiens, listed directly here rather
    # than hard-coded, so the test follows new Ensembl downloads (115 when written, 116 in Dec 2026).
    newest_on_disk = AsapData::EnsemblAssembliesLoader.all_ensembl_base_dirs.flat_map do |base|
      Dir.glob(File.join(base.to_s, 'vertebrates', '*', 'homo_sapiens')).map { |dir| File.basename(File.dirname(dir)) }
    end.grep(/\A\d+\z/).map(&:to_i).max
    skip 'No homo_sapiens release folder on disk' unless newest_on_disk

    release = lookup.resolve_release_for_gene_reference(
      feature_reference: 'NCBITaxon:9606'
    )

    assert_equal newest_on_disk, release
    assert_operator release, :>=, 115
    assert_equal 'GRCh38.p14', lookup.assembly_for_gene_reference(feature_reference: 'NCBITaxon:9606')
  end

  test 'remote_organism_for_tax_id prefers reference ensembl_db_name over strain databases' do
    lookup = Scfair::EnsemblReferenceLookup.new(remote_db: 'asap_data_v8')
    skip 'ASAP reference genes unavailable' unless lookup.remote_available?

    organism = lookup.remote_organism_for_tax_id(10090)
    skip 'Mus musculus reference organism unavailable' unless organism

    assert_equal 'mus_musculus', organism.ensembl_db_name
    assert_equal 2, organism.id
  end

  test 'gene_status_at_release finds mouse genes in asap_data_v8 at release 113' do
    lookup = Scfair::EnsemblReferenceLookup.new(remote_db: 'asap_data_v8')
    skip 'ASAP reference genes unavailable' unless lookup.remote_available?

    organism = lookup.remote_organism_for_tax_id(10090)
    skip 'Mus musculus reference organism unavailable' unless organism

    status = lookup.gene_status_at_release(
      organism_id: organism.id,
      release: 113,
      ensembl_id: 'ENSMUSG00000109644'
    )
    assert_equal :ok, status
  end

  test 'assemblies_for_tax_id reads from latest asap_data DB even when lookup uses older remote_db' do
    lookup = Scfair::EnsemblReferenceLookup.new(remote_db: 'asap_data_v4')
    skip 'ASAP assemblies unavailable' unless lookup.assemblies_remote_available?

    latest_db = Asap2RemoteRecord.latest_remote_db
    skip 'Latest assemblies DB unavailable' unless latest_db

    assemblies = lookup.assemblies_for_tax_id(7159)
    skip 'Aedes assemblies unavailable in latest DB' if assemblies.empty?

    assert_equal latest_db, lookup.assemblies_remote_db
    assert assemblies.any? { |row| row.name == 'AaegL5' }
  end

  test 'insdc_accession_for_assembly maps AaegL5 to GCA accession for Aedes aegypti' do
    lookup = Scfair::EnsemblReferenceLookup.new(remote_db: 'asap_data_v8')
    skip 'ASAP assemblies unavailable' unless lookup.remote_available?

    accession = lookup.insdc_accession_for_assembly(7159, 'AaegL5', release: 62)
    skip 'AaegL5 assembly or INSDC accession not populated yet' if accession.blank?

    assert_equal 'GCA_002204515.1', accession
  end

  test 'gene_statuses_at_release batches mouse gene lookups' do
    lookup = Scfair::EnsemblReferenceLookup.new(remote_db: 'asap_data_v8')
    skip 'ASAP reference genes unavailable' unless lookup.remote_available?

    organism = lookup.remote_organism_for_tax_id(10090)
    skip 'Mus musculus reference organism unavailable' unless organism

    ids = %w[ENSMUSG00000109644 ENSMUSG00000108652 ENSMUSG00000086714 MISSINGGENE0001]
    statuses = lookup.gene_statuses_at_release(
      organism_id: organism.id,
      release: 113,
      ensembl_ids: ids
    )

    assert_equal :ok, statuses['ENSMUSG00000109644']
    assert_equal :ok, statuses['ENSMUSG00000108652']
    assert_equal :ok, statuses['ENSMUSG00000086714']
    assert_equal :not_found, statuses['MISSINGGENE0001']
  end

  test 'default remote_db is latest shard so modern ensembl_release checks do not use stale v4 windows' do
    lookup = Scfair::EnsemblReferenceLookup.new
    skip 'ASAP reference genes unavailable' unless lookup.remote_available?

    latest = Asap2RemoteRecord.latest_remote_db.to_s
    assert_equal latest, lookup.instance_variable_get(:@remote_db).to_s

    organism = lookup.remote_organism_for_tax_id(9606)
    skip 'Homo sapiens reference organism unavailable' unless organism

    statuses = lookup.gene_statuses_at_release(
      organism_id: organism.id,
      release: 114,
      ensembl_ids: %w[ENSG00000243485 ENSG00000000003]
    )

    assert_equal :ok, statuses['ENSG00000243485']
    assert_equal :ok, statuses['ENSG00000000003']
  end

  # Decision 7: the genome sequence list of the declared organism, release and assembly (nil when ASAP holds none).
  test 'genome_sequences_at_release returns the stored list when its assembly matches the declared one' do
    list = AsapData::EnsemblGenomeSequences::List.new(assembly: 'GRCh38', fasta: 'Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz',
                                                      lengths: { '1' => 248_956_422 })
    resolver = Object.new
    calls = []
    resolver.define_singleton_method(:genome_sequences) do |db_type:, ensembl_db_name:, release:|
      calls << [db_type, ensembl_db_name, release]
      release == 114 ? list : nil
    end
    lookup = Scfair::EnsemblReferenceLookup.new(remote_db: 'asap_data_test', release_gene_names: resolver)
    source = { db_type: :vertebrates, ensembl_db_name: 'homo_sapiens' }

    lookup.stub(:release_dump_source, ->(term) { term == 'NCBITaxon:9606' ? source : nil }) do
      assert_same list, lookup.genome_sequences_at_release(organism_term: 'NCBITaxon:9606', release: '114')
      assert_same list, lookup.genome_sequences_at_release(organism_term: 'NCBITaxon:9606', release: 114, assembly: 'GRCh38.p14')
      assert_equal({ '1' => 248_956_422 },
                   lookup.sequence_lengths_at_release(organism_term: 'NCBITaxon:9606', release: 114, assembly: 'GRCh38'))
      assert_nil lookup.genome_sequences_at_release(organism_term: 'NCBITaxon:9606', release: 114, assembly: 'GRCh37')
      assert_nil lookup.genome_sequences_at_release(organism_term: 'NCBITaxon:9606', release: 113)
      assert_nil lookup.genome_sequences_at_release(organism_term: 'NCBITaxon:9606', release: '2024_05')
      assert_nil lookup.genome_sequences_at_release(organism_term: 'NCBITaxon:10090', release: 114)
    end
    assert_equal [[:vertebrates, 'homo_sapiens', 114]] * 4 + [[:vertebrates, 'homo_sapiens', 113]], calls
  end

  # Lists are loaded once per assembly (its latest release): another release of the same assembly uses that list.
  test 'genome_sequences_at_release falls back to the list of the same assembly loaded at another release' do
    grch38 = AsapData::EnsemblGenomeSequences::List.new(assembly: 'GRCh38', fasta: 'Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz',
                                                        lengths: { '1' => 248_956_422 })
    resolver = Object.new
    resolver.define_singleton_method(:genome_sequences) do |db_type:, ensembl_db_name:, release:|
      release == 116 ? grch38 : nil
    end
    lookup = Scfair::EnsemblReferenceLookup.new(remote_db: 'asap_data_test', release_gene_names: resolver)
    source = { db_type: :vertebrates, ensembl_db_name: 'homo_sapiens' }
    assembly = Struct.new(:name, :first_ensembl_release, :latest_ensembl_release)
    assemblies = [assembly.new('GRCh37.p13', 55, 75), assembly.new('GRCh38.p13', 76, 103), assembly.new('GRCh38.p14', 104, 116)]

    lookup.stub(:release_dump_source, ->(term) { term == 'NCBITaxon:9606' ? source : nil }) do
      lookup.stub(:assemblies_for_tax_id, ->(tax_id) { tax_id.to_i == 9606 ? assemblies : [] }) do
        assert_same grch38, lookup.genome_sequences_at_release(organism_term: 'NCBITaxon:9606', release: 113)
        assert_same grch38, lookup.genome_sequences_at_release(organism_term: 'NCBITaxon:9606', release: 98)
        assert_same grch38, lookup.genome_sequences_at_release(organism_term: 'NCBITaxon:9606', release: 98, assembly: 'GRCh38')
        # GRCh37 has no loaded list; a declared assembly takes precedence over the release's.
        assert_nil lookup.genome_sequences_at_release(organism_term: 'NCBITaxon:9606', release: 75)
        assert_nil lookup.genome_sequences_at_release(organism_term: 'NCBITaxon:9606', release: 113, assembly: 'GRCh37')
      end
    end
  end

  test 'sequence_list_missing_message names the organism, release, assembly and the rake task' do
    assert_equal 'ASAP holds no Ensembl genome sequence list for NCBITaxon:9606, ensembl_release 114, ' \
                 'ensembl_assembly not set (rake asap_data:load_genome_sequences)',
                 Scfair::EnsemblReferenceLookup.sequence_list_missing_message('NCBITaxon:9606', '114', nil)
  end
end
