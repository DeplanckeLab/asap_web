# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# Nightly refresh of the prediction models (config/recurring.yml): JSON models only, and only where
# ASAP_PRED_MODELS_REFRESH is set (production; dev shares the models folder).
class PredModelsRefreshJobTest < ActiveJob::TestCase
  setup { @prev = ENV[PredModelsBuilder::REFRESH_FLAG] }
  teardown { @prev.nil? ? ENV.delete(PredModelsBuilder::REFRESH_FLAG) : ENV[PredModelsBuilder::REFRESH_FLAG] = @prev }

  def forbidden(name)
    ->(*) { flunk "#{name} called without #{PredModelsBuilder::REFRESH_FLAG}" }
  end

  test 'does nothing without the flag' do
    [nil, '', '0', 'false'].each do |value|
      value.nil? ? ENV.delete(PredModelsBuilder::REFRESH_FLAG) : ENV[PredModelsBuilder::REFRESH_FLAG] = value
      PredModelsBuilder.stub(:versions_with_image, forbidden('versions_with_image')) do
        PredModelsBuilder.stub(:json_models!, forbidden('json_models!')) do
          Basic.stub(:get_run_stats, forbidden('get_run_stats')) do
            assert_nil PredModelsRefreshJob.perform_now
          end
        end
      end
    end
  end

  test 'with the flag: run stats and JSON models of each version, never the R models' do
    ENV[PredModelsBuilder::REFRESH_FLAG] = '1'
    v1 = Version.new(id: 901)
    v2 = Version.new(id: 902)
    done = []
    json = lambda do |v|
      raise 'disk full' if v.id == 902

      done << v.id
      { written: 4, removed: 0, benchmark_points: 7, run_stats_path: "/x/#{v.id}.json" }
    end
    PredModelsBuilder.stub(:versions_with_image, [[v1, :image], [v2, :image]]) do
      PredModelsBuilder.stub(:json_models!, json) do
        PredModelsBuilder.stub(:r_models!, forbidden('r_models!')) do
          MethodScalability.stub(:for_version, nil) do
            result = PredModelsRefreshJob.perform_now
            assert_equal [901], done
            assert_equal({ written: 4, removed: 0, benchmark_points: 7 }, result[901])
            assert_equal({ error: 'disk full' }, result[902], 'one version failing does not stop the others')
          end
        end
      end
    end
  end

  test 'declared for production only, every night' do
    config = YAML.safe_load(ERB.new(File.read(Rails.root.join('config/recurring.yml'))).result, aliases: true)
    task = config.dig('production', 'refresh_pred_models')
    assert_equal 'PredModelsRefreshJob', task['class']
    assert_nil config.dig('development', 'refresh_pred_models'), 'dev shares the models folder: never scheduled there'
    recurring = SolidQueue::RecurringTask.from_configuration('refresh_pred_models', **task.symbolize_keys)
    assert recurring.valid?, recurring.errors.full_messages.to_sentence
    assert_equal '17 3 * * *', Fugit.parse(task['schedule']).to_cron_s
  end
end
