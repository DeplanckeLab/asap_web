# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

class ProjectPublicationServiceTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @tmp_root = Dir.mktmpdir('project_publication')
    @prev_user_data_dir = ENV['USER_DATA_DIR']
    ENV['USER_DATA_DIR'] = @tmp_root

    @user = register_for_test_cleanup(
      User.create!(email: "pub_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @project = create_test_project!(user_id: @user.id, input_filename: 'input_file.loom', public: false)
    @project_dir = Pathname.new(@tmp_root) + @user.id.to_s + @project.key
    FileUtils.mkdir_p(@project_dir + 'parsing')
    @loom_rel = 'parsing/output.loom'
    File.write(@project_dir + @loom_rel, 'loom-bytes')
    File.write(@project_dir + 'parsing/output.h5ad', 'h5ad-bytes')
    FileUtils.touch(@project_dir + 'parsing/output.h5ad', mtime: Time.now + 2)

    register_for_test_cleanup(
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        name: '/matrix',
        dim: 3,
        filepath: @loom_rel,
        nber_rows: 10,
        nber_cols: 5
      )
    )
    # The test loom is no HDF5 file: its gene IDs are given here (unique by default: no gene choice).
    @gene_index = { 'n_genes' => 3, 'n_repeated_ids' => 0, 'n_repeated_rows' => 0, 'n_unknown' => 0 }
    test_case = self
    @original_loom_gene_index = Basic.method(:loom_gene_index)
    Basic.define_singleton_method(:loom_gene_index) { |_project, _loom_rel| test_case.instance_variable_get(:@gene_index) }
  end

  teardown do
    Basic.define_singleton_method(:loom_gene_index, @original_loom_gene_index) if @original_loom_gene_index
    ENV['USER_DATA_DIR'] = @prev_user_data_dir
    FileUtils.rm_rf(@tmp_root) if @tmp_root && File.exist?(@tmp_root)
  end

  test 'start only marks the project as publishing and enqueues the preparation job' do
    @project.stub(:can_be_public?, [true, nil]) do
      Basic.stub(:ensure_h5ad_exports_for_project, ->(*) { flunk 'exports must not start in the request' }) do
        assert_enqueued_with(job: StartProjectPublicationJob, args: [@project.id, @user.id]) do
          result = ProjectPublicationService.start!(@project, user_id: @user.id, logger: Rails.logger)
          assert_equal 'started', result[:status]
        end
      end
    end
    @project.reload
    assert @project.publishing?
    refute @project.public?
  end

  test 'prepare finalizes when h5ads are already ready and valid' do
    @project.start_publishing!
    Basic.stub(:ensure_h5ad_exports_for_project, lambda { |*_args|
      [{ loom_rel: @loom_rel, run: nil, h5ad_status: 'ready', error: nil }]
    }) do
      Basic.stub(:anndata_mapping_needs_update?, false) do
        fake_result = Struct.new(:valid?, :errors, :warnings).new(true, [], [])
        Basic.stub(:h5ad_export_status, 'ready') do
          Basic.stub(:latest_h5ad_export_run, nil) do
            CompliancePipeline.stub(:validate_project_h5ad, fake_result) do
              ExternalCatalogCandidate.stub(:sync_catalog_links_for_public_project!, ->(*) {}) do
                result = ProjectPublicationService.prepare!(@project, user_id: @user.id, logger: Rails.logger)
                assert_equal 'finalized', result[:status]
                @project.reload
                assert @project.public?
                refute @project.publishing?
                assert_nil @project.publication_error
                assert @project.public_id.present?
                assert @project.public_at.present?
              end
            end
          end
        end
      end
    end
  end

  test 'prepare leaves being_published when exports are still pending' do
    @project.start_publishing!
    Basic.stub(:ensure_h5ad_exports_for_project, lambda { |*_args|
      [{ loom_rel: @loom_rel, run: nil, h5ad_status: 'pending', error: nil }]
    }) do
      Basic.stub(:h5ad_export_status, 'pending') do
        result = ProjectPublicationService.prepare!(@project, user_id: @user.id, logger: Rails.logger)
        assert_equal 'waiting', result[:status]
        @project.reload
        refute @project.public?
        assert @project.publishing?
      end
    end
  end

  test 'prepare aborts with the reason when an export cannot be started' do
    @project.start_publishing!
    Basic.stub(:ensure_h5ad_exports_for_project, lambda { |*_args|
      [{ loom_rel: @loom_rel, run: nil, h5ad_status: 'missing', error: 'Project version is required to start export_h5ad' }]
    }) do
      result = ProjectPublicationService.prepare!(@project, user_id: @user.id, logger: Rails.logger)
      assert_equal 'aborted', result[:status]
    end
    @project.reload
    refute @project.publishing?
    assert_match(/parsing\/output.loom: Project version is required/, @project.publication_error)
  end

  # A public H5AD must be scFAIR-compliant: with genes sharing an Ensembl ID, keeping every row (or no choice) stops
  # the publication before any export.
  test 'prepare aborts when a loom needs a gene choice keeping one row per Ensembl ID' do
    @gene_index = { 'n_genes' => 5, 'n_repeated_ids' => 1, 'n_repeated_rows' => 2, 'n_unknown' => 0 }
    [nil, 'keep_all'].each do |policy|
      @project.update!(scfair_gene_policy: policy)
      @project.start_publishing!
      Basic.stub(:ensure_h5ad_exports_for_project, ->(*) { flunk 'must not export' }) do
        assert_equal 'aborted', ProjectPublicationService.prepare!(@project, user_id: @user.id, logger: Rails.logger)[:status]
      end
      assert_match(/keeping every row is not scFAIR-compliant/, @project.reload.publication_error)
    end

    @project.update!(scfair_gene_policy: 'sum')
    @project.start_publishing!
    Basic.stub(:ensure_h5ad_exports_for_project, ->(*_args, **_kw) { [{ loom_rel: @loom_rel, h5ad_status: 'pending' }] }) do
      Basic.stub(:h5ad_export_status, 'pending') do
        assert_equal 'waiting', ProjectPublicationService.prepare!(@project, user_id: @user.id, logger: Rails.logger)[:status]
      end
    end
  end

  test 'prepare is a no-op when the project is no longer being published' do
    Basic.stub(:ensure_h5ad_exports_for_project, ->(*) { flunk 'must not export' }) do
      assert_equal 'noop', ProjectPublicationService.prepare!(@project, logger: Rails.logger)[:status]
    end
  end

  test 'prepare reports the checksum and export steps' do
    @project.start_publishing!
    steps = []
    recorder = lambda do |step:, progress:, message:, current: nil, total: nil|
      steps << [step, progress.round, current, total]
      true
    end
    @project.stub(:report_publication_progress!, recorder) do
      Project.stub(:find, @project) do
        InputFileSha256.stub(:ensure_for_project!, 'abc') do
          Basic.stub(:ensure_h5ad_exports_for_project, lambda { |*_args|
            [{ loom_rel: @loom_rel, run: nil, h5ad_status: 'pending', error: nil }]
          }) do
            Basic.stub(:h5ad_export_status, 'pending') do
              service = ProjectPublicationService.new(@project, user_id: @user.id, logger: Rails.logger)
              @project.stub(:reload, @project) do
                assert_equal 'waiting', service.prepare![:status]
              end
            end
          end
        end
      end
    end

    assert_equal [['checksum', 5, nil, nil], ['export', 10, nil, nil], ['export', 10, 0, 1]], steps
  end

  test 'validation progress maps the validator callbacks into the validation range' do
    @project.start_publishing!
    reported = []
    recorder = lambda do |step:, progress:, message:, current: nil, total: nil|
      reported << [step, progress.round, message]
      true
    end
    fake_result = Struct.new(:valid?, :errors, :warnings).new(true, [], [])
    validator = lambda do |*_args, **_kwargs, &cb|
      cb.call(stage: 'extract', message: 'Extracting metadata from file', progress: 50)
      fake_result
    end

    @project.stub(:report_publication_progress!, recorder) do
      Basic.stub(:h5ad_export_status, 'ready') do
        Basic.stub(:latest_h5ad_export_run, nil) do
          CompliancePipeline.stub(:validate_project_h5ad, validator) do
            ExternalCatalogCandidate.stub(:sync_catalog_links_for_public_project!, ->(*) {}) do
              service = ProjectPublicationService.new(@project, user_id: @user.id, logger: Rails.logger)
              @project.stub(:reload, @project) do
                assert_equal 'finalized', service.continue![:status]
              end
            end
          end
        end
      end
    end

    assert_equal ['validation', 60, 'Validating the H5AD file against scFAIR'], reported[0]
    # Throttled: the 50% callback arrives within a second of the first validation update.
    refute reported.any? { |step, progress, _| step == 'validation' && progress == 78 }
    assert_equal ['publish', 98, 'Making the project public'], reported.last
  end

  test 'continue aborts when h5ad validation fails' do
    @project.start_publishing!
    fake_result = Struct.new(:valid?, :errors, :warnings).new(
      false,
      [{ field: '/uns/title', message: 'missing' }],
      []
    )

    Basic.stub(:h5ad_export_status, 'ready') do
      Basic.stub(:latest_h5ad_export_run, nil) do
        CompliancePipeline.stub(:validate_project_h5ad, fake_result) do
          result = ProjectPublicationService.continue!(@project, logger: Rails.logger)
          assert_equal 'aborted', result[:status]
          @project.reload
          refute @project.public?
          refute @project.publishing?
          assert_match(/scFAIR H5AD validation failed/, @project.publication_error)
        end
      end
    end
  end

  test 'cancel clears being_published without making public' do
    @project.start_publishing!
    result = ProjectPublicationService.cancel!(@project, logger: Rails.logger)
    assert_equal 'cancelled', result[:status]
    @project.reload
    refute @project.public?
    refute @project.publishing?
    assert_nil @project.publication_error
  end

  test 'start raises when compliance blocks publishing' do
    @project.stub(:can_be_public?, [false, 'Need validation']) do
      err = assert_raises(ProjectPublicationService::Error) do
        ProjectPublicationService.start!(@project, user_id: @user.id, logger: Rails.logger)
      end
      assert_match(/Need validation/, err.message)
      @project.reload
      refute @project.publishing?
      refute @project.public?
    end
  end
end
