# frozen_string_literal: true

# Builds the DE text tables of a DE run when it finishes (Basic.finish_run), so the DE results tab does not build them
# on its first visit. One build at a time per project: each one reads the project's genes and Loom gene vectors.
class DeOutputTxtBuildJob < ApplicationJob
  queue_as :default

  limits_concurrency to: 1, key: ->(project_id, _run_id) { "de-output-txt-#{project_id}" }, duration: 1.hour

  def perform(project_id, run_id)
    run = Run.find_by(id: run_id, project_id: project_id)
    return unless run && run.status_id == 3 && run.project

    DeOutputTxtBuilder.build!(run.project, Annot.where(run_id: run.id).to_a, de_runs: [run])
  rescue StandardError => e
    Rails.logger.error("[DeOutputTxtBuildJob] run=#{run_id} #{e.class}: #{e.message}")
  end
end
