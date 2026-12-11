# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairVarCrossFieldValidatorTest < TestBaseWithoutFixtures
  LookupStub = Struct.new(
    :remote_available,
    :remote_organism,
    :gene_statuses,
    :genes_by_reference_index,
    :organisms_by_tax_id,
    :annotations,
    :sequence_lists,
    :calls,
    keyword_init: true
  ) do
    def remote_available?
      remote_available
    end

    def remote_organism_for_tax_id(tax_id)
      return organisms_by_tax_id[tax_id] if organisms_by_tax_id

      remote_organism
    end

    def gene_status_at_release(organism_id:, release:, symbol: nil, ensembl_id: nil)
      key = symbol || ensembl_id
      gene_statuses.fetch(key, :ok)
    end

    def gene_statuses_at_release(organism_id:, release:, ensembl_ids:)
      calls&.push([:gene_statuses_at_release, organism_id, release, Array(ensembl_ids)])
      Array(ensembl_ids).each_with_object({}) do |ensembl_id, memo|
        key = normalize_ensembl_id(ensembl_id)
        memo[key] = gene_status_at_release(organism_id: organism_id, release: release, ensembl_id: key)
      end
    end

    ALLOWED_GENE_REFERENCES = %w[NCBITaxon:9606 NCBITaxon:10090 NCBITaxon:7159 NCBITaxon:2697049].freeze

    def known_gene_reference_taxon?(reference)
      ALLOWED_GENE_REFERENCES.include?(reference.to_s)
    end

    def allowed_feature_reference?(reference, biotype:)
      case biotype.to_s
      when 'spike-in'
        reference == Scfair::EnsemblReferenceLookup::SPIKE_IN_TAXON
      when 'gene'
        known_gene_reference_taxon?(reference)
      else
        false
      end
    end

    def feature_reference_taxa
      Scfair::Rules.feature_reference_taxa
    end

    def gene_for_reference_and_index(feature_reference, index_id)
      return nil unless remote_available?

      (genes_by_reference_index || {})[[feature_reference, index_id]]
    end

    def expected_feature_name(feature_reference:, index_id:, biotype:, release: nil)
      calls&.push([:expected_feature_name, feature_reference, index_id, release])
      index = index_id.to_s.strip
      return nil if index.blank?

      case biotype.to_s
      when 'spike-in'
        spike_in_feature_name_for_index(index)
      when 'gene'
        normalized_index = normalize_ensembl_id(index)
        return normalized_index unless remote_available?

        gene = gene_for_reference_and_index(feature_reference, index)
        gene&.name.presence || normalized_index
      end
    end

    def spike_in_feature_name_for_index(index_id)
      "#{index_id} (spike-in control)"
    end

    def spike_in_feature_name_format_valid?(value)
      value.to_s.match?(/\AERCC-\d+ \(spike-in control\)\z/i)
    end

    def normalize_ensembl_id(value)
      value.to_s.sub(/\.\d+\z/, '')
    end

    def preload_release_gene_names(**kwargs)
      calls&.push([:preload_release_gene_names, kwargs[:feature_reference], kwargs[:release], kwargs[:ensembl_ids]])
      nil
    end

    def gene_annotation_at_release(feature_reference:, ensembl_id:, release:)
      (annotations || {})[[feature_reference, ensembl_id, release]]
    end

    # sequence_lists: { assembly => { fasta name => { sequence => length } } }; nil assembly key matches any.
    def genome_sequences_at_release(organism_term:, release:, assembly: nil)
      calls&.push([:genome_sequences_at_release, organism_term, release, assembly])
      lists = sequence_lists || {}
      fasta, lengths = (lists[assembly] || lists[nil])&.first
      return nil unless fasta

      AsapData::EnsemblGenomeSequences::List.new(assembly: assembly, fasta: fasta, lengths: lengths)
    end
  end

  test 'passes when feature_reference matches schema taxa and organism' do
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {})
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[gene spike-in],
        'var/feature_reference#series' => ['NCBITaxon:9606', 'NCBITaxon:32630']
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.feature_reference' }
    assert_equal 'passed', check[:status]
    refute result[:errors].any? { |entry| entry[:field] == 'var.cross_field.feature_reference' }
  end

  test 'fails when gene feature_reference does not match organism' do
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {})
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[gene],
        'var/feature_reference#series' => ['NCBITaxon:10090']
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    error = result[:errors].find { |entry| entry[:field] == 'var.cross_field.feature_reference' }
    assert_not_nil error
    assert_match(/organism_ontology_term_id/, error[:message])
  end

  test 'passes when feature_name matches var index per schema' do
    lookup = LookupStub.new(
      remote_available: true,
      remote_organism: Struct.new(:id).new(1),
      gene_statuses: {},
      genes_by_reference_index: {
        ['NCBITaxon:9606', 'ENSG00000141510'] => Struct.new(:name).new('TP53')
      },
      annotations: { ['NCBITaxon:9606', 'ENSG00000141510', 114] => { biotype: 'protein_coding', chromosome: '17' } }
    )
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[gene spike-in],
        'var/feature_reference#series' => ['NCBITaxon:9606', 'NCBITaxon:32630'],
        'var/feature_name#series' => ['TP53', 'ERCC-00003 (spike-in control)'],
        'var/_index#series' => %w[ENSG00000141510 ERCC-00003]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.feature_name.index' }
    assert_equal 'passed', check[:status]
  end

  # Maintainer decision 8: a gene name ASAP can only compare with its current gene table (the gene tables of
  # the declared release are not loaded) is "not verified", a warning; a mismatch is still an error.
  test 'feature_name compared with the current gene names only is not verified' do
    lookup = LookupStub.new(
      remote_available: true,
      remote_organism: Struct.new(:id).new(1),
      gene_statuses: {},
      genes_by_reference_index: { ['NCBITaxon:9606', 'ENSG00000141510'] => Struct.new(:name).new('TP53') }
    )
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[gene spike-in],
        'var/feature_reference#series' => ['NCBITaxon:9606', 'NCBITaxon:32630'],
        'var/feature_name#series' => ['TP53', 'ERCC-00003 (spike-in control)'],
        'var/_index#series' => %w[ENSG00000141510 ERCC-00003]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.feature_name.index' }
    assert_equal 'warning', check[:status]
    assert_match(/1 gene name compared with ASAP's current gene names, not verified against Ensembl release 114/, check[:message])
    assert_empty result[:errors]
  end

  # A gene absent from release gene tables that ASAP did read gets its var.index ID as expected name: it was
  # checked against the release, so it does not count among the names compared with ASAP's current genes.
  test 'feature_name of a gene the read release tables do not name is verified, not counted as unverified' do
    lookup = LookupStub.new(remote_available: true, remote_organism: Struct.new(:id).new(1), gene_statuses: {},
                            genes_by_reference_index: {})
    lookup.define_singleton_method(:release_tables_read?) { |feature_reference:, ensembl_id:, release:| true }
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[gene],
        'var/feature_reference#series' => ['NCBITaxon:9606'],
        'var/feature_name#series' => ['ENSG00000141510'],
        'var/_index#series' => %w[ENSG00000141510]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.feature_name.index' }
    assert_equal 'passed', check[:status], check.inspect
    assert_empty result[:errors]
  end

  test 'a genebuild-date ensembl_release leaves the gene checks not verified' do
    lookup = LookupStub.new(remote_available: true, remote_organism: Struct.new(:id).new(1), gene_statuses: {})
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/ensembl_release' => ['2023_03'],
        'var/feature_biotype#series' => %w[gene],
        'var/feature_reference#series' => ['NCBITaxon:9606'],
        'var/feature_name#series' => %w[TP53],
        'var/feature_type#series' => %w[protein_coding],
        'var/feature_chromosome#series' => %w[17],
        'var/_index#series' => %w[ENSG00000141510]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    %w[feature_name.index feature_type feature_chromosome index.release].each do |name|
      check = result[:valid_checks].find { |entry| entry[:field] == "var.cross_field.#{name}" }
      assert_equal 'warning', check[:status], name
      assert_match(/ensembl_release "2023_03" is a genebuild date \(new Ensembl platform\); ASAP has no gene tables for it/, check[:message], name)
    end
    assert_empty result[:errors]
  end

  test 'var index identifiers are not verified when ASAP has no reference genes for the organism or no gene database' do
    field_values = {
      'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
      'uns/ensembl_release' => ['114'],
      'var/_index#series' => %w[ENSG00000141510]
    }
    no_organism = LookupStub.new(remote_available: true, remote_organism: nil, gene_statuses: {})
    check = Scfair::VarCrossFieldValidator.new(field_values: field_values, format: 'h5ad', lookup: no_organism).call[:valid_checks]
                                         .find { |entry| entry[:field] == 'var.cross_field.index.release' }
    assert_equal 'warning', check[:status]
    assert_match(/not verified: ASAP reference genes unavailable for NCBITaxon:9606/, check[:message])

    unavailable = LookupStub.new(remote_available: true, remote_organism: Struct.new(:id).new(1),
                                 gene_statuses: { 'ENSG00000141510' => :unavailable })
    check = Scfair::VarCrossFieldValidator.new(field_values: field_values, format: 'h5ad', lookup: unavailable).call[:valid_checks]
                                         .find { |entry| entry[:field] == 'var.cross_field.index.release' }
    assert_equal 'warning', check[:status]
    assert_match(/ASAP reference gene database unavailable/, check[:message])
  end

  test 'gene feature_name defaults to var index when gene_name is absent in reference' do
    # The gene is in the annotation of release 114 (without a name): the comparison is verified.
    lookup = LookupStub.new(remote_available: true, remote_organism: Struct.new(:id).new(1), gene_statuses: {}, genes_by_reference_index: {},
                            annotations: { ['NCBITaxon:9606', 'ENSG00000141510', 114] => { biotype: 'protein_coding', chromosome: '17' } })
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[gene],
        'var/feature_reference#series' => ['NCBITaxon:9606'],
        'var/feature_name#series' => %w[ENSG00000141510],
        'var/_index#series' => %w[ENSG00000141510]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.feature_name.index' }
    assert_equal 'passed', check[:status]
  end

  test 'fails when gene feature_name does not match expected gene_name or index' do
    lookup = LookupStub.new(
      remote_available: true,
      remote_organism: Struct.new(:id).new(1),
      gene_statuses: {},
      genes_by_reference_index: {
        ['NCBITaxon:9606', 'ENSG00000141510'] => Struct.new(:name).new('TP53')
      }
    )
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[gene],
        'var/feature_reference#series' => ['NCBITaxon:9606'],
        'var/feature_name#series' => %w[BRCA1],
        'var/_index#series' => %w[ENSG00000141510]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    error = result[:errors].find { |entry| entry[:field] == 'var.cross_field.feature_name.index' }
    assert_match(/1 of 1 feature failed/, error[:message])
    assert_match(/TP53/, error[:message])
  end

  test 'fails when spike-in feature_name does not match var index' do
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {})
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[spike-in],
        'var/feature_reference#series' => ['NCBITaxon:32630'],
        'var/feature_name#series' => %w[ERCC-00003],
        'var/_index#series' => %w[ERCC-00003]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    error = result[:errors].find { |entry| entry[:field] == 'var.cross_field.feature_name.index' }
    assert_match(/1 of 1 feature failed/, error[:message])
  end

  test 'skips ensembl-dependent checks when ensembl_release is missing' do
    lookup = LookupStub.new(
      remote_available: true,
      remote_organism: Struct.new(:id).new(1),
      gene_statuses: { 'ENSG00000141510' => :ok }
    )
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'var/feature_biotype#series' => %w[gene],
        'var/feature_reference#series' => ['NCBITaxon:9606'],
        'var/feature_name#series' => %w[TP53],
        'var/_index#series' => %w[ENSG00000141510]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    index_check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.index.release' }
    assert_equal 'skipped', index_check[:status]
    assert_match(/ensembl_release not set/, index_check[:message])

    feature_name_check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.feature_name.index' }
    assert_equal 'skipped', feature_name_check[:status]
    assert_match(/ensembl_release not set/, feature_name_check[:message])
    refute result[:errors].any? { |entry| entry[:field] == 'var.cross_field.feature_name.index' }
  end

  test 'uses declared ensembl_release for feature_name validation' do
    lookup = Class.new do
      def preload_release_gene_names(**)
        nil
      end

      def expected_feature_name(feature_reference:, index_id:, biotype:, release: nil)
        release == 114 ? 'NCMAP-DT' : 'RCAN3AS'
      end

      def gene_annotation_at_release(feature_reference:, ensembl_id:, release:)
        release == 114 ? { biotype: 'lncRNA', chromosome: '10' } : nil
      end

      def allowed_feature_reference?(reference, biotype:)
        true
      end

      def spike_in_feature_name_for_index(index_id)
        "#{index_id} (spike-in control)"
      end
    end.new

    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[gene],
        'var/feature_reference#series' => ['NCBITaxon:9606'],
        'var/feature_name#series' => ['NCMAP-DT'],
        'var/_index#series' => %w[ENSG00000286061]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.feature_name.index' }
    assert_equal 'passed', check[:status]
  end

  test 'validates var index against ensembl release' do
    lookup = LookupStub.new(
      remote_available: true,
      remote_organism: Struct.new(:id).new(1),
      gene_statuses: { 'ENSG00000141510' => :ok }
    )
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/ensembl_release' => ['114'],
        'var/_index#series' => %w[ENSG00000141510]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.index.release' }
    assert_equal 'passed', check[:status]
  end

  test 'release check reports genes not found in Ensembl once and checks export repeats as their base ID' do
    lookup = LookupStub.new(
      remote_available: true,
      remote_organism: Struct.new(:id).new(1),
      gene_statuses: { 'ENSG00000141510' => :ok }
    )
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/ensembl_release' => ['114'],
        'var/_index#series' => %w[ENSG00000141510 ENSG00000141510-1 __unknown __unknown-1 __unknown-2]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.index.release' }
    assert_equal 'failed', check[:status]
    assert_match(/3 of 5 features failed/, check[:message])
    assert_match(/3 genes not found in Ensembl \(__unknown\)/, check[:message])
    refute_match(/__unknown-1 \(not in ASAP genes\)/, check[:message])
    refute_match(/ENSG00000141510-1/, check[:message])
  end

  test 'raw.var must match var and carry the required feature columns' do
    raw_key = Scfair::FieldValuesFromExtract::RAW_KEY
    good_columns = %w[feature_biotype feature_length feature_name feature_reference feature_type feature_chromosome]
    run = lambda do |raw|
      Scfair::VarCrossFieldValidator.new(field_values: { raw_key => raw }, format: 'h5ad', lookup: Object.new).call
    end
    raw_check = ->(result) { result[:valid_checks].find { |c| c[:field] == 'var.cross_field.raw_var' } }

    ok = run.call('present' => true, 'x_present' => true, 'var' => { 'column_names' => good_columns, 'n_vars' => 2, 'index_matches_var' => true })
    assert_equal 'passed', raw_check.call(ok)[:status]

    bad = run.call('present' => true, 'x_present' => true,
                   'var' => { 'column_names' => %w[feature_is_filtered feature_biotype], 'n_vars' => 2, 'index_matches_var' => false })
    message = raw_check.call(bad)[:message]
    assert_includes message, 'raw.var index MUST be identical to the var index'
    assert_includes message, 'feature_is_filtered MUST NOT be present in raw.var'
    assert_includes message, 'raw.var is missing required columns: feature_length'
  end

  test 'feature_is_filtered must be False everywhere without a raw matrix' do
    raw_key = Scfair::FieldValuesFromExtract::RAW_KEY
    run = lambda do |series|
      values = { raw_key => { 'present' => false }, 'var/feature_is_filtered#series' => series }
      result = Scfair::VarCrossFieldValidator.new(field_values: values, format: 'h5ad', lookup: Object.new).call
      result[:valid_checks].find { |c| c[:field] == 'var.cross_field.feature_is_filtered' }
    end

    assert_equal 'passed', run.call(%w[False False])[:status]
    assert_match(/1 of 2 are True/, run.call(%w[False True])[:message])
  end


  test 'release check of a loom with a gene policy leaves the genes not found in Ensembl out' do
    lookup = LookupStub.new(
      remote_available: true,
      remote_organism: Struct.new(:id).new(1),
      gene_statuses: { 'ENSG00000141510' => :ok }
    )
    field_values = {
      Scfair::Rules.field_path('loom', :uns, 'organism_ontology_term_id') => ['NCBITaxon:9606'],
      Scfair::Rules.field_path('loom', :uns, 'ensembl_release') => ['114'],
      "#{Scfair::Rules.var_index_file_path('loom')}#series" => %w[ENSG00000141510 ENSG00000141510 __unknown __unknown]
    }
    check_for = lambda do |policy|
      Scfair::VarCrossFieldValidator.new(field_values: field_values, format: 'loom', lookup: lookup, gene_policy: policy)
                                    .call[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.index.release' }
    end

    without = check_for.call(nil)
    assert_equal 'failed', without[:status]
    assert_match(/2 genes not found in Ensembl \(__unknown\); choose "Genes sharing an Ensembl ID"/, without[:message])

    with = check_for.call('keep_first')
    assert_equal 'passed', with[:status]
    assert_match(/2 genes not found in Ensembl, left out of the scFAIR H5AD/, with[:message])
  end

  # V1: genes from SARS-CoV-2 (schema.md var index and feature_reference)
  test 'gene feature_reference may be SARS-CoV-2 besides the dataset organism' do
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {})
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'var/feature_biotype#series' => %w[gene gene],
        'var/feature_reference#series' => ['NCBITaxon:9606', 'NCBITaxon:2697049']
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    assert_equal 'passed', result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.feature_reference' }[:status]
  end

  test 'SARS-CoV-2 genes are looked up in the SARS-CoV-2 annotation, not at the organism ensembl_release' do
    human = Struct.new(:id).new(1)
    covid = Struct.new(:id).new(2)
    calls = []
    lookup = LookupStub.new(
      remote_available: true, gene_statuses: {}, calls: calls,
      organisms_by_tax_id: { 9606 => human, 2697049 => covid }
    )
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[gene gene],
        'var/feature_reference#series' => ['NCBITaxon:9606', 'NCBITaxon:2697049'],
        'var/feature_name#series' => %w[TP53 ORF1ab],
        'var/_index#series' => %w[ENSG00000141510 ENSSASG00005000002]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    status_calls = calls.select { |call| call.first == :gene_statuses_at_release }
    assert_includes status_calls, [:gene_statuses_at_release, 1, 114, %w[ENSG00000141510]]
    assert_includes status_calls, [:gene_statuses_at_release, 2, 101, %w[ENSSASG00005000002]]
    assert_includes calls, [:expected_feature_name, 'NCBITaxon:2697049', 'ENSSASG00005000002', 101]
    assert_includes calls, [:preload_release_gene_names, 'NCBITaxon:2697049', 101, %w[ENSSASG00005000002]]
    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.index.release' }
    assert_equal 'passed', check[:status]
    assert_match(/1 SARS-CoV-2 gene checked in the SARS-CoV-2 annotation \(release 101\)/, check[:message])
  end

  test 'SARS-CoV-2 genes are reported as not verified when ASAP has no SARS-CoV-2 annotation' do
    lookup = LookupStub.new(
      remote_available: true, gene_statuses: {},
      organisms_by_tax_id: { 9606 => Struct.new(:id).new(1) }
    )
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[gene gene],
        'var/feature_reference#series' => ['NCBITaxon:9606', 'NCBITaxon:2697049'],
        'var/_index#series' => %w[ENSG00000141510 ENSSASG00005000002]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.index.release' }
    assert_equal 'warning', check[:status]
    assert_match(/1 SARS-CoV-2 gene not verified \(no SARS-CoV-2 annotation in ASAP\)/, check[:message])
  end

  # V3: feature_type and feature_chromosome (schema.md)
  test 'spike-in features need feature_type synthetic and feature_chromosome na' do
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {})
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[spike-in spike-in],
        'var/feature_reference#series' => ['NCBITaxon:32630', 'NCBITaxon:32630'],
        'var/feature_type#series' => %w[synthetic protein_coding],
        'var/feature_chromosome#series' => %w[na MT],
        'var/_index#series' => %w[ERCC-00002 ERCC-00003]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    type_error = result[:errors].find { |entry| entry[:field] == 'var.cross_field.feature_type' }
    assert_match(/1 of 2 feature failed.*ERCC-00003: spike-in feature_type must be "synthetic" \(got "protein_coding"\)/, type_error[:message])
    chromosome_error = result[:errors].find { |entry| entry[:field] == 'var.cross_field.feature_chromosome' }
    assert_match(/ERCC-00003: spike-in feature_chromosome must be "na" \(got "MT"\)/, chromosome_error[:message])
  end

  test 'gene feature_type and feature_chromosome follow the annotation of ensembl_release' do
    annotations = {
      ['NCBITaxon:9606', 'ENSG00000141510', 114] => { biotype: 'protein_coding', chromosome: '17' },
      ['NCBITaxon:9606', 'ENSG00000198888', 114] => { biotype: 'protein_coding', chromosome: 'MT' },
      ['NCBITaxon:9606', 'ENSG00000230021', 114] => { biotype: 'lncRNA', chromosome: '1' }
    }
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {}, annotations: annotations)
    run = lambda do |types, chromosomes|
      Scfair::VarCrossFieldValidator.new(
        field_values: {
          'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
          'uns/ensembl_release' => ['114'],
          'var/feature_biotype#series' => %w[gene gene gene gene],
          'var/feature_reference#series' => ['NCBITaxon:9606'] * 4,
          'var/feature_type#series' => types,
          'var/feature_chromosome#series' => chromosomes,
          'var/_index#series' => %w[ENSG00000141510 ENSG00000198888 ENSG00000230021 ENSG00000999999]
        },
        format: 'h5ad',
        lookup: lookup
      ).call
    end

    ok = run.call(%w[protein_coding protein_coding lncRNA unknown_type], %w[17 MT 1 Z])
    type_check = ok[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.feature_type' }
    assert_equal 'warning', type_check[:status]
    assert_match(/3 genes checked\); 1 gene feature not verified/, type_check[:message])

    bad = run.call(%w[protein_coding protein_coding lincRNA x], %w[chr17 chrM 1 Z])
    assert_match(/ENSG00000230021: feature_type must be "lncRNA" \(got "lincRNA"\)/,
                 bad[:errors].find { |entry| entry[:field] == 'var.cross_field.feature_type' }[:message])
    chromosome_error = bad[:errors].find { |entry| entry[:field] == 'var.cross_field.feature_chromosome' }
    assert_match(/2 of 3 features failed/, chromosome_error[:message])
    assert_match(/ENSG00000141510: feature_chromosome must be "17" \(got "chr17"\)/, chromosome_error[:message])
  end

  test 'a chr prefix of the Ensembl sequence name may be removed in feature_chromosome' do
    assert Scfair::VarCrossFieldValidator.sequence_name_match?('Un', 'chrUn')
    assert Scfair::VarCrossFieldValidator.sequence_name_match?('chrUn', 'chrUn')
    refute Scfair::VarCrossFieldValidator.sequence_name_match?('chr1', '1')
  end

  test 'gene feature_type is not verified when the annotation release is not available' do
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {})
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        'uns/ensembl_release' => ['114'],
        'var/feature_biotype#series' => %w[gene],
        'var/feature_reference#series' => ['NCBITaxon:9606'],
        'var/feature_type#series' => %w[protein_coding],
        'var/_index#series' => %w[ENSG00000141510]
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.feature_type' }
    assert_equal 'warning', check[:status]
    assert_match(/gene tables of the annotation release not available in ASAP/, check[:message])
  end

  test 'Loom feature_name checks pair the var index stored as row_attrs Accession' do
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {})
    result = Scfair::VarCrossFieldValidator.new(
      field_values: {
        '/attrs/ensembl_release' => ['114'],
        '/row_attrs/feature_biotype#series' => %w[spike-in],
        '/row_attrs/feature_reference#series' => ['NCBITaxon:32630'],
        '/row_attrs/feature_name#series' => %w[ERCC-00003],
        '/row_attrs/Accession#series' => %w[ERCC-00003]
      },
      format: 'loom',
      lookup: lookup
    ).call

    assert_match(/1 of 1 feature failed/, result[:errors].find { |entry| entry[:field] == 'var.cross_field.feature_name.index' }[:message])
  end

  # A1: var for ATAC features (schema_atac.md)
  def atac_field_values(index, chromosomes: nil)
    {
      'obs/assay_ontology_term_id' => %w[EFO:0010891],
      'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
      'uns/ensembl_release' => ['114'],
      'var/_index#series' => index,
      'var/feature_biotype#series' => ['peak'] * index.size,
      'var/feature_chromosome#series' => chromosomes || index.map { |id| id.split(':').first }
    }
  end

  test 'ATAC var index must be CHROM:START-END and the gene checks are skipped' do
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {})
    ok = Scfair::VarCrossFieldValidator.new(field_values: atac_field_values(%w[1:9768-10660 MT:0-16569]), format: 'h5ad', lookup: lookup).call

    # Decision 8: without the sequence list of the declared release, names and lengths are not verified (a warning)
    index_check = ok[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.atac.index' }
    assert_equal 'warning', index_check[:status]
    assert_match(/CHROM names and END not verified: ASAP holds no Ensembl genome sequence list for NCBITaxon:9606, ensembl_release 114/, index_check[:message])
    assert_equal 'skipped', ok[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.index.release' }[:status]
    assert_equal 'skipped', ok[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.feature_reference' }[:status]
    assert_empty ok[:errors]

    bad = Scfair::VarCrossFieldValidator.new(
      field_values: atac_field_values(%w[1:10660-9768 1:09768-10660 ENSG00000141510 1:5-5]), format: 'h5ad', lookup: lookup
    ).call
    message = bad[:errors].find { |entry| entry[:field] == 'var.cross_field.atac.index' }[:message]
    assert_match(/4 of 4 features failed/, message)
    assert_match(/1:10660-9768: END must be greater than START/, message)
    assert_match(/1:09768-10660: not CHROM:START-END/, message)
  end

  test 'ATAC var index CHROM and END are checked against the assembly sequences when ASAP has them' do
    calls = []
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {}, calls: calls,
                            sequence_lists: { 'GRCh38.p14' => { 'Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz' =>
                                                                 { '1' => 248_956_422, 'MT' => 16_569 } } })
    values = atac_field_values(%w[1:9768-10660 chr1:9768-10660 MT:100-16570 MT:0-16569 KI270728.1:0-10])
               .merge('uns/ensembl_assembly' => ['GRCh38.p14'])
    result = Scfair::VarCrossFieldValidator.new(field_values: values, format: 'h5ad', lookup: lookup).call

    assert_includes calls, [:genome_sequences_at_release, 'NCBITaxon:9606', 114, 'GRCh38.p14']
    message = result[:errors].find { |entry| entry[:field] == 'var.cross_field.atac.index' }[:message]
    assert_match(/3 of 5 features failed/, message)
    assert_match(/CHROM a sequence name of Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz and END at most its length/, message)
    assert_match(/chr1:9768-10660: chr1 is not a sequence name of the assembly/, message)
    assert_match(/MT:100-16570: END exceeds the length of MT \(16569\)/, message)

    ok = Scfair::VarCrossFieldValidator.new(
      field_values: atac_field_values(%w[1:9768-10660 MT:0-16569]).merge('uns/ensembl_assembly' => ['GRCh38.p14']),
      format: 'h5ad', lookup: lookup
    ).call
    check = ok[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.atac.index' }
    assert_equal 'passed', check[:status]
    assert_match(/checked against the sequences of Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz \(Ensembl release 114\)/, check[:message])
  end

  test 'ATAC var index names are not verified for a genebuild-date release' do
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {},
                            sequence_lists: { nil => { 'x.fa.gz' => { '1' => 100 } } })
    values = atac_field_values(%w[1:10-20]).merge('uns/ensembl_release' => ['2024_05'])
    result = Scfair::VarCrossFieldValidator.new(field_values: values, format: 'h5ad', lookup: lookup).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.atac.index' }
    assert_equal 'warning', check[:status]
    assert_match(/ensembl_release 2024_05/, check[:message])
  end

  test 'ATAC feature_chromosome must be the CHROM part of the index' do
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {})
    result = Scfair::VarCrossFieldValidator.new(
      field_values: atac_field_values(%w[1:9768-10660 MT:0-100], chromosomes: %w[1 chrM]), format: 'h5ad', lookup: lookup
    ).call

    message = result[:errors].find { |entry| entry[:field] == 'var.cross_field.atac.feature_chromosome' }[:message]
    assert_match(/1 of 2 feature failed.*MT:0-100: feature_chromosome must be "MT" \(got "chrM"\)/, message)
  end

  test 'ATAC raw.var needs only feature_biotype and feature_chromosome' do
    raw_key = Scfair::FieldValuesFromExtract::RAW_KEY
    values = atac_field_values(%w[1:9768-10660]).merge(
      raw_key => { 'present' => true, 'x_present' => true,
                   'var' => { 'column_names' => %w[feature_biotype feature_chromosome], 'n_vars' => 1, 'index_matches_var' => true } }
    )
    lookup = LookupStub.new(remote_available: false, remote_organism: nil, gene_statuses: {})
    result = Scfair::VarCrossFieldValidator.new(field_values: values, format: 'h5ad', lookup: lookup).call

    assert_equal 'passed', result[:valid_checks].find { |entry| entry[:field] == 'var.cross_field.raw_var' }[:status]
  end
end
