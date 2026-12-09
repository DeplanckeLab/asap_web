# frozen_string_literal: true

# Current step of an in-flight publication (step, progress 0-100, message, current/total),
# shown as a progress bar on the project settings page. Cleared when publication ends.
class AddPublicationProgressToProjects < ActiveRecord::Migration[8.1]
  def change
    add_column :projects, :publication_progress, :jsonb
  end
end
