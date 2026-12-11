# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'

class ScfairVarMetadataValidatorTest < TestBaseWithoutFixtures
  REQUIRED_COLUMNS = %w[
    feature_is_filtered
    feature_biotype
    feature_length
    feature_name
    feature_reference
    feature_type
    feature_chromosome
  ].freeze

  test 'fails when required var columns are missing' do
    result = Scfair::VarMetadataValidator.new(
      field_values: {
        'metadata/var/columns' => %w[feature_name]
      },
      format: 'h5ad'
    ).call

    chromosome = result[:valid_checks].find { |entry| entry[:field] == 'var/feature_chromosome' }
    assert_equal 'failed', chromosome[:status]
    assert_equal 'Missing var/feature_chromosome metadata (required by schema)', chromosome[:message]

    feature_name = result[:valid_checks].find { |entry| entry[:field] == 'var/feature_name' }
    assert_equal 'passed', feature_name[:status]
    refute result[:valid_checks].any? { |entry| entry[:field] == 'var.required.presence' }
  end

  test 'passes when all required columns are present with valid values' do
    # NCBITaxon:9606 is allowed through its Vertebrata lineage, read from ncbi_taxonomy_nodes,
    # which the test database does not contain.
    human_lineage = NcbiTaxonomyLineageResolver.new(cache: { 9606 => [9606, 7742, 33208, 2759, 131567, 1] })
    result = NcbiTaxonomyLineageResolver.stub(:shared, human_lineage) do
      Scfair::VarMetadataValidator.new(
        field_values: {
          'metadata/var/columns' => REQUIRED_COLUMNS,
          'var/feature_is_filtered' => %w[false],
          'var/feature_biotype' => %w[gene],
          'var/feature_length' => %w[1200],
          'var/feature_name' => %w[GENE1],
          'var/feature_reference' => %w[NCBITaxon:9606],
          'var/feature_type' => %w[protein_coding],
          'var/feature_chromosome' => %w[1]
        },
        format: 'h5ad'
      ).call
    end

    assert_empty result[:errors]
    REQUIRED_COLUMNS.each do |column|
      check = result[:valid_checks].find { |entry| entry[:field] == "var/#{column}" }
      assert_equal 'passed', check[:status], "expected var/#{column} to pass"
    end
  end

  # The lineage of a gene feature_reference needs the NCBI taxonomy: without it, not verified (a warning); with it,
  # a term outside Metazoa and Viridiplantae (E. coli) fails.
  test 'feature_reference lineage is not verified without the NCBI taxonomy, and fails outside the clades with it' do
    lineage = lambda do |available|
      resolver = Object.new
      resolver.define_singleton_method(:taxonomy_available?) { available }
      resolver.define_singleton_method(:descendant_of?) { |_tax_id, _root| false }
      resolver
    end
    validate = lambda do |available|
      NcbiTaxonomyLineageResolver.stub(:shared, lineage.call(available)) do
        Scfair::VarMetadataValidator.new(
          field_values: { 'metadata/var/columns' => REQUIRED_COLUMNS, 'var/feature_biotype' => %w[gene],
                          'var/feature_reference' => %w[NCBITaxon:562] },
          format: 'h5ad'
        ).call
      end
    end

    result = validate.call(false)
    check = result[:valid_checks].find { |entry| entry[:field] == 'var/feature_reference' && entry[:check_id] != 'var.required' }
    assert_equal 'warning', check[:status], check.inspect
    assert_match(/lineage not verified for NCBITaxon:562 \(NCBI taxonomy not loaded in ASAP\)/, check[:message])
    refute result[:errors].any? { |entry| entry[:field] == 'var/feature_reference' }

    result = validate.call(true)
    error = result[:errors].find { |entry| entry[:field] == 'var/feature_reference' }
    assert_match(/must use an allowed NCBITaxon lineage .*found: NCBITaxon:562/, error[:message])
  end

  test 'fails on invalid feature_biotype' do
    result = Scfair::VarMetadataValidator.new(
      field_values: {
        'metadata/var/columns' => REQUIRED_COLUMNS,
        'var/feature_biotype' => %w[unknown]
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:message].include?('feature_biotype') }
  end

  test 'uses loom row_attrs paths' do
    result = Scfair::VarMetadataValidator.new(
      field_values: {
        'metadata/var/columns' => REQUIRED_COLUMNS,
        '/row_attrs/feature_biotype' => %w[spike-in],
        '/row_attrs/feature_is_filtered' => %w[false],
        '/row_attrs/feature_length' => %w[500],
        '/row_attrs/feature_name' => %w[ERCC-00003 (spike-in control)],
        '/row_attrs/feature_reference' => %w[NCBITaxon:32630],
        '/row_attrs/feature_type' => %w[synthetic],
        '/row_attrs/feature_chromosome' => %w[na]
      },
      format: 'loom'
    ).call

    assert_empty result[:errors]
  end

  test 'feature_length accepts 0 (uint) and rejects non-integers' do
    run = lambda do |values|
      Scfair::VarMetadataValidator.new(
        field_values: { 'metadata/var/columns' => %w[feature_length], 'var/feature_length' => values },
        format: 'h5ad'
      ).call[:valid_checks].find { |entry| entry[:field] == 'var/feature_length' && entry[:message] != 'Found var/feature_length metadata' }
    end

    assert_equal 'passed', run.call(%w[0 1200])[:status]
    assert_match(/unsigned integer \(found: -5, 12.5\)/, run.call(%w[-5 12.5])[:message])
  end

  test 'ATAC features need only feature_is_filtered, feature_biotype and feature_chromosome' do
    result = Scfair::VarMetadataValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => %w[EFO:0010891],
        'metadata/var/columns' => %w[feature_is_filtered feature_biotype feature_chromosome feature_name feature_length],
        'var/feature_is_filtered' => %w[False],
        'var/feature_biotype' => %w[peak],
        'var/feature_chromosome' => %w[1 MT],
        # MAY be present; the gene rules do not apply to them
        'var/feature_name' => %w[TP53],
        'var/feature_length' => %w[-1]
      },
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    refute result[:valid_checks].any? { |entry| entry[:field] == 'var/feature_reference' }
  end

  test 'ATAC feature_biotype is peak or tile, one value per dataset' do
    run = lambda do |values|
      Scfair::VarMetadataValidator.new(
        field_values: {
          '/col_attrs/assay_ontology_term_id' => %w[EFO:0030007],
          'metadata/var/columns' => %w[feature_is_filtered feature_biotype feature_chromosome],
          '/row_attrs/feature_biotype' => values
        },
        format: 'loom'
      ).call[:errors].find { |entry| entry[:field] == '/row_attrs/feature_biotype' }
    end

    assert_nil run.call(%w[tile])
    assert_match(/must be one of: peak, tile \(found: gene\)/, run.call(%w[gene])[:message])
    assert_match(/same for all ATAC features/, run.call(%w[peak tile])[:message])
  end

  test 'gene datasets still require every core var column' do
    result = Scfair::VarMetadataValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => %w[EFO:0030059],
        'metadata/var/columns' => %w[feature_is_filtered feature_biotype feature_chromosome]
      },
      format: 'h5ad'
    ).call

    assert_equal 'failed', result[:valid_checks].find { |entry| entry[:field] == 'var/feature_name' }[:status]
  end
end
