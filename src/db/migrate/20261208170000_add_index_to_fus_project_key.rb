# frozen_string_literal: true

# Guest uploads are looked up by sandbox key (fu_scope_for_current_actor), and every new guest
# session checks that its key is unused (Project.generate_unique_sandbox_key).
class AddIndexToFusProjectKey < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :fus, :project_key, algorithm: :concurrently, if_not_exists: true
  end
end
