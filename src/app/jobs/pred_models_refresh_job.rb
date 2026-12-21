# frozen_string_literal: true

# Nightly refresh (config/recurring.yml, production) of the prediction training data and JSON models, with the same
# code as `rake build_pred_models` (PredModelsBuilder), but not the R fallback models (they need `docker run`). Runs only
# when ASAP_PRED_MODELS_REFRESH=1: dev shares the models folder with production and must never write it. Also warms
# the cache of the Method scalability page.
class PredModelsRefreshJob < ApplicationJob
  queue_as :default

  def perform
    unless PredModelsBuilder.refresh_enabled?
      Rails.logger.info("[PredModelsRefreshJob] #{PredModelsBuilder::REFRESH_FLAG} is not set: nothing done")
      return nil
    end

    results = {}
    PredModelsBuilder.versions_with_image(log: ->(msg) { Rails.logger.info("[PredModelsRefreshJob] #{msg}") }).each do |v, _image|
      summary = PredModelsBuilder.json_models!(v)
      results[v.id] = summary.except(:run_stats_path)
      Rails.logger.info("[PredModelsRefreshJob] version #{v.id}: #{PredModelsBuilder.json_summary_line(summary)}")
    rescue StandardError => e
      # One version failing (e.g. a disk error) must not stop the others.
      Rails.logger.error("[PredModelsRefreshJob] version #{v.id}: #{e.class}: #{e.message}")
      results[v.id] = { error: e.message }
    end
    warm_scalability_cache
    results
  end

  private

  def warm_scalability_cache
    MethodScalability.for_version(Version.latest_active)
  rescue StandardError => e
    Rails.logger.error("[PredModelsRefreshJob] scalability page data: #{e.class}: #{e.message}")
  end
end
