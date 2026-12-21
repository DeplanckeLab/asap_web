desc '####################### Build prediction model'
task build_pred_models: :environment do
  puts 'Executing...'
  log = ->(msg) { puts msg }

  # Same code as the nightly PredModelsRefreshJob (run stats and JSON models), then the R fallback models.
  PredModelsBuilder.versions_with_image(log: log).each do |v, asap_docker_image|
    puts "Version #{v.id}..."
    # JSON models read by the app (RunResourcePrediction: no container per prediction); the R models below are the
    # fallback for a method without a JSON model.
    summary = PredModelsBuilder.json_models!(v)
    puts "  #{PredModelsBuilder.json_summary_line(summary)}"
    PredModelsBuilder.r_models!(v, asap_docker_image, summary[:run_stats_path], log: log)
  end
end
