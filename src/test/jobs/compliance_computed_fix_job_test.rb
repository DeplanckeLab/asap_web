# frozen_string_literal: true

require_relative '../services/test_base_without_fixtures'
require 'minitest/mock'

# The fix form's "Compute from X and raw.X": feature_is_filtered computed by a script per loom file, in the background,
# then recorded (Annot archived as .bkp.N, new Annot, ComplianceMapping) and validated.
class ComplianceComputedFixJobTest < TestBaseWithoutFixtures
  FIELD = '/row_attrs/feature_is_filtered'

  def summary(set_true: 13, set_false: 0, n_true: 31)
    { 'field' => FIELD.delete_prefix('/'), 'n_genes' => 35_477, 'field_present' => true, 'raw_x_path' => '/matrix',
      'n_true' => n_true, 'n_set_true' => set_true, 'n_set_false' => set_false,
      'categories' => { 'False' => 35_477 - n_true, 'True' => n_true } }
  end

  def setup_project
    @project = create_test_project!(user_id: 1)
    @tmp = Dir.mktmpdir('computed-fix')
    # Project files sit under <user id>/<project key>/ (the Annot filepath is relative to it)
    @dir = File.join(@tmp, @project.user_id.to_s, @project.key)
    @main = File.join(@dir, 'parsing', 'output.loom')
    @variant = File.join(@dir, 'cell_filtering', 'output.loom')
    [@main, @variant].each do |path|
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, 'loom')
    end
  end

  def teardown
    ComplianceMapping.where(project_id: @project.id).delete_all if @project
    FileUtils.rm_rf(@tmp) if @tmp
  end

  # Runs the job with the runner answering per loom (a Hash, or an exception to raise); returns the runner calls,
  # the broadcasts and the validations queued.
  def run_job(answers)
    calls = []
    broadcasts = []
    validations = []
    runner = lambda do |loom, field:, archive_to: nil, **|
      calls << { loom: loom, field: field, archive_to: archive_to }
      answer = answers.fetch(loom)
      raise answer if answer.is_a?(Exception)

      answer
    end
    job = ComplianceComputedFixJob.new
    job.stub(:find_project_loom_files, [@main, @variant]) do
      Scfair::FeatureFilteredFixRunner.stub(:call, runner) do
        ScfairValidationJob.stub(:perform_later, ->(id) { validations << id }) do
          ActionCable.server.stub(:broadcast, ->(channel, payload) { broadcasts << [channel, payload] }) do
            job.perform(@project.id, FIELD, @main)
          end
        end
      end
    end
    { calls: calls, broadcasts: broadcasts.select { |c, _| c.start_with?('compliance_') }.map(&:last),
      validations: validations }
  end

  test 'computes every loom file from its own matrices, archives the previous Annot and validates' do
    setup_project
    previous = @project.annots.create!(name: FIELD, filepath: 'parsing/output.loom', label: 'feature_is_filtered', dim: 2,
                                       data_type_id: DataType.find_by(name: 'DISCRETE')&.id || 3, version_nber: 1,
                                       latest_version: true, user_id: @project.user_id)

    result = run_job(@main => summary, @variant => summary(set_true: 9))

    assert_equal [@main, @variant], result[:calls].map { |c| c[:loom] }
    assert_equal ["#{FIELD}.bkp.1"] * 2, result[:calls].map { |c| c[:archive_to] }, 'every file keeps its previous column'
    previous.reload
    assert_equal "#{FIELD}.bkp.1", previous.name
    refute previous.latest_version
    current = @project.annots.find_by(name: FIELD, latest_version: true)
    assert_equal 2, current.version_nber
    assert_equal 'parsing/output.loom', current.filepath
    assert_equal({ 'False' => 35_446, 'True' => 31 }, JSON.parse(current.categories_json))
    mapping = ComplianceMapping.find_by(project_id: @project.id, target_path: FIELD)
    assert_equal ['feature_is_filtered', 'compute_from_matrices'], [mapping.field_group_id, mapping.action_type]
    assert_equal [@project.id], result[:validations]
    assert @project.reload.being_validated
    assert_match(/feature_is_filtered: 13 genes set True \(31 of 35477 genes True\)\. Running validation/,
                 result[:broadcasts].last[:message])
  end

  test 'without an Annot the column is written in place and a first Annot is created' do
    setup_project
    result = run_job(@main => summary, @variant => summary)

    assert_equal [nil, nil], result[:calls].map { |c| c[:archive_to] }
    assert_equal 1, @project.annots.find_by(name: FIELD, latest_version: true).version_nber
  end

  test 'a failure on the validated loom records nothing and reports it' do
    setup_project
    result = run_job(@main => Scfair::FeatureFilteredFixRunner::Error.new('X (/layers/X) could not be read'),
                     @variant => summary)

    assert_equal [@main], result[:calls].map { |c| c[:loom] }, 'the variants are not written either'
    assert_nil @project.annots.find_by(name: FIELD)
    assert_empty ComplianceMapping.where(project_id: @project.id)
    assert_empty result[:validations]
    refute @project.reload.being_validated
    failed = result[:broadcasts].last
    assert_equal %w[failed computed_fix], [failed[:status], failed[:stage]]
    assert_equal 'Could not compute feature_is_filtered: X (/layers/X) could not be read', failed[:message]
  end

  test 'a failure on a variant is reported and the validated loom still recorded and validated' do
    setup_project
    result = run_job(@main => summary, @variant => Errno::EACCES.new('output.loom'))

    assert @project.annots.find_by(name: FIELD, latest_version: true)
    assert_equal [@project.id], result[:validations]
    assert_match(%r{\(1 of 2 files; failed: cell_filtering/output.loom: Permission denied}, result[:broadcasts].last[:message])
  end

  test 'only the fields of a compute_action field group are computed' do
    assert_equal({ FIELD => 'feature_is_filtered' }, ComplianceComputedFixJob.computable_fields)
  end
end
