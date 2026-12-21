# frozen_string_literal: true

require 'json'
require 'fileutils'

# Training data and models of the resource predictions, shared by `rake build_pred_models` and the nightly
# PredModelsRefreshJob. Per version with an asap_run image:
# - run_stats!: Basic.get_run_stats (successful runs plus the benchmark points of lib/pred_benchmarks.json), written to
#   <PROD_DATA_DIR>/run_stats/<version_id>.json; also the data of the Method scalability page (MethodScalability).
# - json_models!: run_stats! and the JSON power-law models read by the website (RunResourcePrediction.write_models!).
# - r_models!: the R fallback models, by `docker run` of the image (rake only: the website container may not reach the
#   Docker daemon at night, and the JSON models are the ones used).
# Dev and production share PROD_DATA_DIR (/data/asap/pred_models): only production writes it.
module PredModelsBuilder
  # Nightly refresh switch: set only in production's .env (PENDING_PRODUCTION_MIGRATION step 27).
  REFRESH_FLAG = 'ASAP_PRED_MODELS_REFRESH'

  module_function

  def refresh_enabled?
    %w[1 true yes].include?(ENV[REFRESH_FLAG].to_s.strip.downcase)
  end

  def run_stats_root
    File.join(Basic.prediction_data_root_mount, 'run_stats')
  end

  def run_stats_path(version_id)
    File.join(run_stats_root, "#{version_id}.json")
  end

  # [[version, asap_run DockerImage]] of the versions that have models (id > 4, as before), skipping (and reporting
  # through log) those without an asap_run image.
  def versions_with_image(log: nil)
    Version.where('id > 4').order(:id).filter_map do |v|
      image = Basic.get_asap_docker(v)
      log&.call("Version #{v.id}: no asap_run docker image, skipping") unless image
      image && [v, image]
    end
  end

  # Writes run_stats/<version_id>.json (temporary file, then rename: a reader never sees half a file). Returns
  # [run stats list, path].
  def run_stats!(version)
    list = Basic.get_run_stats(version)
    FileUtils.mkdir_p(run_stats_root)
    path = run_stats_path(version.id)
    tmp = "#{path}.tmp#{Process.pid}"
    File.write(tmp, list.to_json)
    File.rename(tmp, path)
    [list, path]
  end

  # Run stats and JSON models of one version. Returns { run_stats_path:, written:, removed:, benchmark_points: }.
  def json_models!(version)
    list, path = run_stats!(version)
    summary = RunResourcePrediction.write_models!(version.id, list)
    n_bench = list.sum { |e| Array(e[:runs]).count { |r| r[:id] == 'benchmark' } }
    summary.merge(run_stats_path: path, benchmark_points: n_bench)
  end

  def json_summary_line(summary)
    "JSON models: #{summary[:written]} written, #{summary[:removed]} removed (#{summary[:benchmark_points]} benchmark points)"
  end

  # The R fallback models of one version, from its run stats file. Raises when the container fails.
  def r_models!(version, image, run_stats_path, log: nil)
    models_dir = RunResourcePrediction.models_dir(version.id)
    FileUtils.mkdir_p(models_dir)
    # Do not mount over /srv: prediction.tool.2.R ships in the asap_run image WORKDIR (/srv).
    cmd_str = "docker run --entrypoint '/bin/sh' --rm #{Basic.prediction_docker_volume_mount_arg} #{image.runtime_ref} " \
              "-c \"Rscript prediction.tool.2.R build #{models_dir} #{run_stats_path}\""
    log&.call(cmd_str)
    system(cmd_str) || raise("build_pred_models failed for version #{version.id}")
  end
end
