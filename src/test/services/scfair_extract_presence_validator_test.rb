# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairExtractPresenceValidatorTest < TestBaseWithoutFixtures
  def var_presence_errors(field_values)
    Scfair::ExtractPresenceValidator.new(field_values: field_values, format: 'h5ad').call[:errors]
                                   .map { |entry| entry[:field] }
                                   .select { |field| field.start_with?('var/') }
  end

  test 'ATAC features (unpaired scATAC-seq) require only the atac schema var columns' do
    values = {
      'obs/assay_ontology_term_id' => %w[EFO:0010891],
      'var/feature_is_filtered' => %w[False],
      'var/feature_biotype' => %w[peak],
      'var/feature_chromosome' => %w[1]
    }

    assert_empty var_presence_errors(values)
  end

  test 'gene datasets require every core var column' do
    values = {
      'obs/assay_ontology_term_id' => %w[EFO:0030059],
      'var/feature_is_filtered' => %w[False],
      'var/feature_biotype' => %w[gene],
      'var/feature_chromosome' => %w[1]
    }

    assert_equal %w[var/feature_length var/feature_name var/feature_reference var/feature_type], var_presence_errors(values).sort
  end

  test 'enum values match exactly; a case-only difference says what was expected' do
    values = {
      'obs/suspension_type' => %w[Cell nucleus],
      'obs/tissue_type' => ['tissue', 'Cell line', 'blood']
    }
    errors = Scfair::ExtractPresenceValidator.new(field_values: values, format: 'h5ad').call[:errors]
    suspension = errors.find { |entry| entry[:field] == 'obs/suspension_type' }
    tissue = errors.find { |entry| entry[:field] == 'obs/tissue_type' }

    assert_equal 'invalid_value_case', suspension[:code]
    assert_includes suspension[:message], "found 'Cell', expected 'cell'"
    assert_equal 'invalid_value', tissue[:code]
    assert_includes tissue[:message], "'Cell line', 'blood'"
    assert_includes tissue[:message], 'Allowed (exact, case-sensitive): tissue, organoid, cell line, primary cell culture'
  end
end
