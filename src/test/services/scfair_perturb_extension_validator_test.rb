# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require_relative 'perturb_test_helpers'

class ScfairPerturbExtensionValidatorTest < TestBaseWithoutFixtures
  include PerturbTestHelpers

  UNS = 'uns/genetic_perturbations'

  def validate(field_values)
    Scfair::PerturbExtensionValidator.new(field_values: field_values, format: 'h5ad').call
  end

  def messages(result, field)
    result[:errors].select { |entry| entry[:field] == field }.map { |entry| entry[:message] }
  end

  def with_entry(field_values, id, role:)
    field_values.merge(
      "#{UNS}/#{id}/role" => [role],
      "#{UNS}/#{id}/protospacer_sequence" => ['ACGTACGTACGTACGTACGT'],
      "#{UNS}/#{id}/protospacer_adjacent_motif" => ["3' NGG"]
    )
  end

  test 'accepts na for some cells alongside perturbed cells' do
    values = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_id' => %w[guide_a na],
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen', 'no perturbations']
    )

    result = validate(values)

    assert_empty messages(result, 'extension.perturb.obs.id')
    assert_empty messages(result, 'extension.perturb.strategy')
  end

  test 'rejects na for every cell' do
    values = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_id' => ['na'],
      'obs/genetic_perturbation_strategy' => ['no perturbations']
    )

    assert_includes messages(validate(values), 'extension.perturb.obs.id'),
                    'genetic_perturbation_id must not be "na" for all observations'
  end

  test 'requires no perturbations strategy when some ids are na' do
    values = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_id' => %w[guide_a na],
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen']
    )

    assert_match(/must be "no perturbations"/, messages(validate(values), 'extension.perturb.strategy').join)
  end

  test 'rejects no perturbations strategy when no id is na' do
    values = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen', 'no perturbations']
    )

    assert_match(/only for observations whose genetic_perturbation_id is "na"/,
                 messages(validate(values), 'extension.perturb.strategy').join)
  end

  test 'accepts control cells alongside targeting cells' do
    values = with_entry(perturb_field_values(format: 'h5ad'), 'guide_c', role: 'control').merge(
      'obs/genetic_perturbation_id' => %w[guide_a guide_c],
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen', 'control']
    )

    assert_empty messages(validate(values), 'extension.perturb.obs.id')
  end

  test 'rejects control strategy when no referenced entry has role control' do
    values = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen', 'control']
    )

    assert_match(/no referenced genetic_perturbations entry has role "control"/,
                 messages(validate(values), 'extension.perturb.obs.id').join)
  end

  test 'skips region format when only the array marker is known' do
    values = perturb_field_values(format: 'h5ad').merge(
      "#{UNS}/guide_a/derived_genomic_regions" => ['__array__']
    )

    refute messages(validate(values), 'extension.perturb.uns').any? { |m| m.include?('invalid region format') }
  end

  test 'checks region format when values are extracted' do
    values = perturb_field_values(format: 'h5ad').merge(
      "#{UNS}/guide_a/derived_genomic_regions" => ['1:100-120(+)', 'bad-region']
    )

    region_errors = messages(validate(values), 'extension.perturb.uns').select { |m| m.include?('invalid region format') }
    assert_equal 1, region_errors.size
    assert_includes region_errors.first, 'bad-region'
  end
end
