# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairVarCrossFieldValidatorTest < TestBaseWithoutFixtures
  LookupStub = Struct.new(
    :remote_available,
    :remote_organism,
    :gene_statuses,
    :genes_by_reference_index,
    keyword_init: true
  ) do
    def remote_available?
      remote_available
    end

    def remote_organism_for_tax_id(_tax_id)
      remote_organism
    end

    def gene_status_at_release(organism_id:, release:, symbol: nil, ensembl_id: nil)
      key = symbol || ensembl_id
      gene_statuses.fetch(key, :ok)
    end

    def gene_statuses_at_release(organism_id:, release:, ensembl_ids:)
      Array(ensembl_ids).each_with_object({}) do |ensembl_id, memo|
        key = normalize_ensembl_id(ensembl_id)
        memo[key] = gene_status_at_release(organism_id: organism_id, release: release, ensembl_id: key)
      end
    end

    ALLOWED_GENE_REFERENCES = %w[NCBITaxon:9606 NCBITaxon:10090 NCBITaxon:7159].freeze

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

    def preload_release_gene_names(**)
      nil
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
      }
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

  test 'gene feature_name defaults to var index when gene_name is absent in reference' do
    lookup = LookupStub.new(remote_available: true, remote_organism: Struct.new(:id).new(1), gene_statuses: {}, genes_by_reference_index: {})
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

end
