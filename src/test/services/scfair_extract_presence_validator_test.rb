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
end
