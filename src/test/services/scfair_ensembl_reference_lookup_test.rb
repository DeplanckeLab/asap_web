# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'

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

  test 'sequence_list_missing_message names the organism, release, assembly and the rake task' do
    assert_equal 'ASAP holds no Ensembl genome sequence list for NCBITaxon:9606, ensembl_release 114, ' \
                 'ensembl_assembly not set (rake asap_data:load_genome_sequences)',
                 Scfair::EnsemblReferenceLookup.sequence_list_missing_message('NCBITaxon:9606', '114', nil)
  end
end
