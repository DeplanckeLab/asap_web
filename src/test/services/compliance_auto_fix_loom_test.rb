# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'
require 'open3'

# ComplianceAutoFix on a real loom (written in the asap_run container): the outdated label column is rewritten from
# its IDs through the fix form's write path (ComplianceFixApply), the previous values kept as .bkp.1, in the main loom
# and in its gene-filtered variant; the spike-in rows of feature_chromosome set to "na", genes unchanged.
class ComplianceAutoFixLoomTest < ActiveSupport::TestCase
  MAIN = 'parsing/output.loom'
  VARIANT = 'gene_filtering/1/output.loom'
  TERMS = { 'CL:1000334' => 'villus tip enterocyte', 'CL:0000236' => 'B cell' }.freeze

  setup do
    @user = register_for_test_cleanup(User.create!(email: "autofixloom_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    @project = create_test_project!(user_id: @user.id)
    @dir = Basic.project_user_dir(@project)
    [MAIN, VARIANT].each do |rel|
      FileUtils.mkdir_p((@dir + rel).dirname)
      write_loom!(@dir + rel)
      base = { project_id: @project.id, user_id: @user.id, filepath: rel, latest_version: true }
      run = register_for_test_cleanup(
        Run.create!(project_id: @project.id, step_id: Step.order(:id).first.id, status_id: 3, user_id: @user.id,
                    attrs_json: '{}', command_json: '{}')
      )
      register_for_test_cleanup(
        # The fix form finds the project's looms through their Fo records (find_project_loom_files).
        Fo.create!(project_id: @project.id, run_id: run.id, user_id: @user.id, filepath: rel, ext: 'loom'),
        Annot.create!(base.merge(name: '/matrix', dim: 3, nber_rows: 2, nber_cols: 3)),
        Annot.create!(base.merge(name: '/col_attrs/cell_type_ontology_term_id', dim: 1, nber_rows: 1, nber_cols: 3,
                                 version_nber: 1)),
        Annot.create!(base.merge(name: '/col_attrs/cell_type', dim: 1, nber_rows: 1, nber_cols: 3, version_nber: 1)),
        Annot.create!(base.merge(name: '/row_attrs/feature_chromosome', dim: 2, nber_rows: 2, nber_cols: 1,
                                 version_nber: 1))
      )
    end
  end

  teardown do
    FileUtils.rm_rf(@dir) if @dir
    Annot.where(project_id: @project.id).delete_all if @project
    if @project
      mappings = ComplianceMapping.where(project_id: @project.id)
      ComplianceTermReplacement.where(compliance_mapping_id: mappings.select(:id)).delete_all
      mappings.delete_all
    end
  end

  test 'the outdated label is rewritten from the IDs in every loom, the previous column kept as .bkp.1' do
    fixer = ComplianceAutoFix.new(@project)
    reports = [{ 'errors' => [{ 'field' => 'obs.label_pairs.cell_type_ontology_term_id', 'message' => 'mismatch' }] },
               { 'errors' => [] }]
    fixer.define_singleton_method(:validate!) { |_loom| reports.shift }
    term = ->(id) { TERMS[id] && Struct.new(:name).new(TERMS[id]) }

    result = CellOntologyTerm.stub(:active_original_by_identifier, term) { fixer.call }

    assert_equal 'fixed', result[:status], result.inspect
    assert_equal [['CL:1000334', 'enterocyte of epithelium of small intestine', 'villus tip enterocyte']],
                 result.dig(:plan, :labels, '/col_attrs/cell_type')
    [MAIN, VARIANT].each do |rel|
      assert_equal ['villus tip enterocyte', 'B cell', 'villus tip enterocyte'], column(@dir + rel, 'col_attrs/cell_type'), rel
      assert_equal ['enterocyte of epithelium of small intestine', 'B cell', 'enterocyte of epithelium of small intestine'],
                   column(@dir + rel, 'col_attrs/cell_type.bkp.1'), "#{rel}: previous values kept"
    end
    current = Annot.find_by(project_id: @project.id, filepath: MAIN, name: '/col_attrs/cell_type', latest_version: true)
    assert current, 'a new Annot for the rewritten column'
    assert Annot.exists?(project_id: @project.id, filepath: MAIN, name: '/col_attrs/cell_type.bkp.1', latest_version: false)
  end

  test 'the spike-in rows of feature_chromosome are set to na in every loom, the genes unchanged' do
    fixer = ComplianceAutoFix.new(@project)
    message = 'feature_chromosome must follow the schema: 1 of 2 features failed (ERCC-00002: spike-in ' \
              'feature_chromosome must be "na" (got "spike-in"))'
    reports = [{ 'errors' => [{ 'field' => 'var.cross_field.feature_chromosome', 'message' => message }] },
               { 'errors' => [] }]
    fixer.define_singleton_method(:validate!) { |_loom| reports.shift }
    # The labels already match their IDs: only the spike-ins change.
    current = { 'CL:1000334' => 'enterocyte of epithelium of small intestine', 'CL:0000236' => 'B cell' }
    term = ->(id) { current[id] && Struct.new(:name).new(current[id]) }

    result = CellOntologyTerm.stub(:active_original_by_identifier, term) { fixer.call }

    assert_equal 'fixed', result[:status], result.inspect
    assert_empty result.dig(:plan, :labels)
    assert_equal({ '/row_attrs/feature_chromosome' => { 'spike-in' => 1 } }, result.dig(:plan, :spike_ins))
    [MAIN, VARIANT].each do |rel|
      assert_equal %w[1 na], column(@dir + rel, 'row_attrs/feature_chromosome'), rel
      assert_equal %w[1 spike-in], column(@dir + rel, 'row_attrs/feature_chromosome.bkp.1'), "#{rel}: previous values kept"
      assert_equal %w[protein_coding ERCC], column(@dir + rel, 'row_attrs/feature_type'), "#{rel}: feature_type check passed"
    end
    mapping = ComplianceMapping.find_by(project_id: @project.id, target_path: '/row_attrs/feature_chromosome')
    assert_equal Scfair::SpikeInValues::ACTION, mapping&.action_type
  end

  test 'the fix form action rewrites a column without an Annot in place' do
    fixer = ComplianceAutoFix.new(@project)
    result = fixer.apply_compliance_fixes(@project, (@dir + MAIN).to_s,
                                          { '/row_attrs/feature_type' => { action: Scfair::SpikeInValues::ACTION } })

    assert_equal 'ok', result[:status], result.inspect
    assert_empty result[:errors]
    [MAIN, VARIANT].each do |rel|
      assert_equal %w[protein_coding synthetic], column(@dir + rel, 'row_attrs/feature_type'), rel
    end
  end

  test 'the spike-in action is refused on another field' do
    fixer = ComplianceAutoFix.new(@project)
    result = fixer.apply_compliance_fixes(@project, (@dir + MAIN).to_s,
                                          { '/row_attrs/Accession' => { action: Scfair::SpikeInValues::ACTION } })

    assert_equal 'nothing', result[:status]
    assert_match 'has no spike-in value', result[:errors].first[:message]
  end

  private

  def write_loom!(path)
    script = <<~PYTHON
      import h5py, numpy as np, sys
      s = h5py.string_dtype()
      with h5py.File(sys.argv[1], 'w') as f:
          f['matrix'] = np.ones((2, 3), dtype='float32')
          f.create_dataset('row_attrs/Accession', data=np.array(['ENSG1', 'ERCC-00002'], dtype=object), dtype=s)
          f.create_dataset('row_attrs/feature_biotype', data=np.array(['gene', 'spike-in'], dtype=object), dtype=s)
          f.create_dataset('row_attrs/feature_chromosome', data=np.array(['1', 'spike-in'], dtype=object), dtype=s)
          f.create_dataset('row_attrs/feature_type', data=np.array(['protein_coding', 'ERCC'], dtype=object), dtype=s)
          f.create_dataset('col_attrs/CellID', data=np.array(['c1', 'c2', 'c3'], dtype=object), dtype=s)
          f.create_dataset('col_attrs/cell_type_ontology_term_id',
                           data=np.array(['CL:1000334', 'CL:0000236', 'CL:1000334'], dtype=object), dtype=s)
          f.create_dataset('col_attrs/cell_type', data=np.array(
              ['enterocyte of epithelium of small intestine', 'B cell', 'enterocyte of epithelium of small intestine'],
              dtype=object), dtype=s)
          f.create_group('attrs')
    PYTHON
    _out, err, status = Open3.capture3('docker', 'exec', '-i', ENV.fetch('ASAP_RUN_CONTAINER'), 'python3', '-',
                                       path.to_s, stdin_data: script)
    raise "could not write test loom: #{err}" unless status.success?
  end

  def column(path, dataset)
    script = <<~PYTHON
      import h5py, json, sys
      with h5py.File(sys.argv[1], 'r', locking=False) as f:
          print(json.dumps([v.decode() if isinstance(v, bytes) else str(v) for v in f[sys.argv[2]][()]]))
    PYTHON
    out, err, status = Open3.capture3('docker', 'exec', '-i', ENV.fetch('ASAP_RUN_CONTAINER'), 'python3', '-',
                                      path.to_s, dataset, stdin_data: script)
    raise err unless status.success?

    JSON.parse(out.lines.last)
  end
end
