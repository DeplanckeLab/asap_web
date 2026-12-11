# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairUnsEnsemblValidatorTest < TestBaseWithoutFixtures
  test 'passes when release and database are valid' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        'uns/ensembl_release' => ['115'],
        'uns/ensembl_database' => ['Ensembl'],
        'uns/ensembl_assembly' => ['GRCh38.p14']
      },
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    release = result[:valid_checks].find { |entry| entry[:field] == 'uns.ensembl.release' }
    database = result[:valid_checks].find { |entry| entry[:field] == 'uns.ensembl.database' }
    assert_equal 'passed', release[:status]
    assert_equal 'passed', database[:status]
  end

  test 'fails on metadata path when ensembl_release is missing' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        'metadata/uns/columns' => %w[title schema_version ensembl_release ensembl_database],
        'uns/ensembl_release' => []
      },
      format: 'h5ad'
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'uns/ensembl_release' }
    assert_equal 'failed', check[:status]
    assert_equal 'Missing uns/ensembl_release metadata (required by schema)', check[:message]
    assert_nil check[:check_id]
  end

  test 'fails when ensembl_release column is absent from declared uns metadata' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        'metadata/uns/columns' => %w[title schema_version]
      },
      format: 'h5ad'
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'uns/ensembl_release' }
    assert_equal 'failed', check[:status]
    assert_equal 'Missing uns/ensembl_release metadata (required by schema)', check[:message]
  end

  test 'fails when ensembl_release is not an integer' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        'uns/ensembl_release' => ['r115'],
        'uns/ensembl_database' => ['Ensembl'],
        'uns/ensembl_assembly' => ['GRCh38.p14']
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:message].include?('integer') }
    assert_equal 'failed', result[:valid_checks].find { |entry| entry[:field] == 'uns.ensembl.release' }[:status]
  end

  test 'accepts a genebuild date with an assembly accession (new Ensembl platform)' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        'uns/ensembl_release' => ['2023_03'],
        'uns/ensembl_assembly' => ['GCA_000001405.29']
      },
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    assert_equal 'passed', result[:valid_checks].find { |entry| entry[:field] == 'uns.ensembl.release' }[:status]
    assert_equal 'passed', result[:valid_checks].find { |entry| entry[:field] == 'uns.ensembl.assembly' }[:status]

    gcf = Scfair::UnsEnsemblValidator.new(
      field_values: { '/attrs/ensembl_release' => ['2024_11'], '/attrs/ensembl_assembly' => ['GCF_000001635.27'] },
      format: 'loom'
    ).call
    assert_empty gcf[:errors]
  end

  test 'rejects a malformed genebuild date' do
    %w[2023_13 2023_3 23_03 2023-03].each do |release|
      result = Scfair::UnsEnsemblValidator.new(
        field_values: { 'uns/ensembl_release' => [release], 'uns/ensembl_assembly' => ['GCA_000001405.29'] },
        format: 'h5ad'
      ).call

      assert_equal 'failed', result[:valid_checks].find { |entry| entry[:field] == 'uns.ensembl.release' }[:status], release
    end
  end

  test 'requires an assembly accession with its version when ensembl_release is a genebuild date' do
    %w[GRCh38.p14 GCA_000001405 GCA_1405.29].each do |assembly|
      result = Scfair::UnsEnsemblValidator.new(
        field_values: { 'uns/ensembl_release' => ['2023_03'], 'uns/ensembl_assembly' => [assembly] },
        format: 'h5ad'
      ).call

      check = result[:valid_checks].find { |entry| entry[:field] == 'uns.ensembl.assembly' }
      assert_equal 'failed', check[:status], assembly
      assert_match(/GCA or GCF assembly accession with its version/, check[:message])
    end
  end

  test 'fails when ensembl_database is not allowed' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        'uns/ensembl_release' => ['110'],
        'uns/ensembl_database' => ['OtherDB'],
        'uns/ensembl_assembly' => ['GRCh38.p14']
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:message].include?('ensembl_database') }
  end

  test 'fails when ensembl_assembly is missing' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        'metadata/uns/columns' => %w[ensembl_release ensembl_database ensembl_assembly],
        'uns/ensembl_release' => ['110'],
        'uns/ensembl_database' => ['EnsemblMetazoa']
      },
      format: 'h5ad'
    ).call

    assembly = result[:valid_checks].find { |entry| entry[:field] == 'uns/ensembl_assembly' }
    assert_equal 'failed', assembly[:status]
    assert_equal 'Missing uns/ensembl_assembly metadata (required by schema)', assembly[:message]
  end

  test 'fails when ensembl_assembly column is absent from declared uns metadata' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        'metadata/uns/columns' => %w[ensembl_release ensembl_database],
        'uns/ensembl_release' => ['110'],
        'uns/ensembl_database' => ['Ensembl']
      },
      format: 'h5ad'
    ).call

    assembly = result[:valid_checks].find { |entry| entry[:field] == 'uns/ensembl_assembly' }
    assert_equal 'failed', assembly[:status]
  end

  test 'passes when ensembl_assembly is present' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        'uns/ensembl_release' => ['110'],
        'uns/ensembl_database' => ['EnsemblMetazoa'],
        'uns/ensembl_assembly' => ['GRCh38.p14']
      },
      format: 'h5ad'
    ).call

    assembly = result[:valid_checks].find { |entry| entry[:field] == 'uns.ensembl.assembly' }
    assert_equal 'passed', assembly[:status]
  end

  test 'fails when ensembl_assembly is present but empty' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        'metadata/uns/columns' => %w[ensembl_assembly ensembl_release ensembl_database],
        'uns/ensembl_release' => ['110'],
        'uns/ensembl_database' => ['Ensembl'],
        'uns/ensembl_assembly' => []
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:message].include?('ensembl_assembly') }
  end

  test 'uses loom field paths' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        '/attrs/ensembl_release' => ['99'],
        '/attrs/ensembl_database' => ['EnsemblCOVID-19'],
        '/attrs/ensembl_assembly' => ['ASM985889v3']
      },
      format: 'loom'
    ).call

    assert_empty result[:errors]
    assert_equal 'passed', result[:valid_checks].find { |entry| entry[:field] == 'uns.ensembl.database' }[:status]
  end

  test 'ensembl_database is optional (removed from the scFAIR schema)' do
    result = Scfair::UnsEnsemblValidator.new(
      field_values: {
        'uns/ensembl_release' => ['115'],
        'uns/ensembl_assembly' => ['GRCh38.p14']
      },
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    database = result[:valid_checks].find { |entry| entry[:field] == 'uns.ensembl.database' }
    assert_equal 'skipped', database[:status]
    refute_includes Scfair::Rules.required_uns_fields, 'ensembl_database'
    assert_includes Scfair::Rules.optional_uns_fields, 'ensembl_database'
  end

  # schema.md ensembl_release: the release number "as an int"; the genebuild date "YYYY_MM" "as a str". The stored
  # type comes from the extract ("<path>#type"); Loom /attrs datasets keep theirs and the H5AD export copies it.
  test 'a numbered release must be stored as an int' do
    _, int_check = release_check({ 'uns/ensembl_release' => ['115'], 'uns/ensembl_release#type' => ['integer'],
                                 'uns/ensembl_assembly' => ['GRCh38.p14'] })
    assert_equal 'passed', int_check[:status]

    result, str_check = release_check({ 'uns/ensembl_release' => ['115'], 'uns/ensembl_release#type' => ['string'],
                                      'uns/ensembl_assembly' => ['GRCh38.p14'] })
    assert_equal 'failed', str_check[:status]
    assert_equal 'ensembl_release must be stored as an int for a numbered Ensembl release (found "115" stored as a str; ' \
                 'only a genebuild date "YYYY_MM" is a str)', str_check[:message]
    assert_equal ['uns.ensembl.release'], result[:errors].map { |entry| entry[:field] }

    _, loom_check = release_check({ '/attrs/ensembl_release' => ['63'], '/attrs/ensembl_release#type' => ['string'],
                                    '/attrs/ensembl_assembly' => ['IRGSP-1.0'] }, format: 'loom')
    assert_equal 'failed', loom_check[:status]

    _, bool_check = release_check({ 'uns/ensembl_release' => ['115'], 'uns/ensembl_release#type' => ['boolean'],
                                  'uns/ensembl_assembly' => ['GRCh38.p14'] })
    assert_match(/stored as a bool/, bool_check[:message])

    # Without a recorded type (an older stored report) the value alone is checked.
    _, untyped_check = release_check({ 'uns/ensembl_release' => ['115'], 'uns/ensembl_assembly' => ['GRCh38.p14'] })
    assert_equal 'passed', untyped_check[:status]
  end

  test 'a genebuild date must be stored as a str' do
    values = { 'uns/ensembl_release' => ['2023_03'], 'uns/ensembl_assembly' => ['GCA_000001405.29'] }

    passed = Scfair::UnsEnsemblValidator.new(field_values: values.merge('uns/ensembl_release#type' => ['string']), format: 'h5ad').call
    assert_empty passed[:errors]

    failed = Scfair::UnsEnsemblValidator.new(field_values: values.merge('uns/ensembl_release#type' => ['boolean']), format: 'h5ad').call
    assert_equal ['ensembl_release must be stored as a str when it is a genebuild date "YYYY_MM" (found "2023_03" stored as a bool)'],
                 failed[:errors].map { |entry| entry[:message] }
  end

  test 'release_number? accepts digits only' do
    assert Scfair::UnsEnsemblValidator.release_number?('115')
    assert Scfair::UnsEnsemblValidator.release_number?(' 63 ')
    refute Scfair::UnsEnsemblValidator.release_number?('2023_03')
    refute Scfair::UnsEnsemblValidator.release_number?('r115')
  end

  private

  def release_check(values, format: 'h5ad')
    result = Scfair::UnsEnsemblValidator.new(field_values: values, format: format).call
    [result, result[:valid_checks].find { |entry| entry[:field] == 'uns.ensembl.release' }]
  end
end
