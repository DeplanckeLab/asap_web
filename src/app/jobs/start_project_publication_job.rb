# frozen_string_literal: true

# Prepares a publication started from the UI: input SHA256, H5AD export submission, then the
# same continuation as after an export (scFAIR H5AD validation, finalize). Also re-enqueued by
# InterruptedJobRecovery, which is safe because preparation reuses existing export runs.
class StartProjectPublicationJob < ApplicationJob
  queue_as :default

  def perform(project_id, user_id = nil)
    project = Project.find_by(id: project_id)
    unless project
      Rails.logger.error("[StartProjectPublicationJob] Project##{project_id} not found")
      return
    end

    unless project.publishing?
      Rails.logger.info("[StartProjectPublicationJob] skip project=#{project.key}: not being_published")
      return
    end

    ProjectPublicationService.prepare!(project, user_id: user_id, logger: Rails.logger)
  rescue StandardError => e
    Rails.logger.error("[StartProjectPublicationJob] project_id=#{project_id} #{e.class}: #{e.message}")
    Rails.logger.error(e.backtrace.join("\n")) if e.backtrace
    project&.abort_publishing!(reason: "Publication failed: #{e.message}") if project&.publishing?
  end
end
