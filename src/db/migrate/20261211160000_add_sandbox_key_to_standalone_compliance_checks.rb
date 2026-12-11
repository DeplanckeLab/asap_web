# frozen_string_literal: true

# A lookup by file name (GET /compliance/checks?filename=) returns only the asker's own checks: a signed-in user's
# (user_id), or for a guest the checks run in the same browser session, recorded here as its sandbox key
# (session[:sandbox], stored on the guest's upload as fus.project_key). The upload of a URL check is deleted after
# the check, so the key is kept on the check itself. Existing guest checks get the key of their upload when it is
# still there.
class AddSandboxKeyToStandaloneComplianceChecks < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_column :standalone_compliance_checks, :sandbox_key, :string, if_not_exists: true
    add_index :standalone_compliance_checks, :sandbox_key, algorithm: :concurrently, if_not_exists: true
    execute <<~SQL.squish
      UPDATE standalone_compliance_checks AS c
      SET sandbox_key = f.project_key
      FROM fus AS f
      WHERE c.fu_id = f.id AND c.user_id IS NULL AND f.user_id IS NULL
        AND c.sandbox_key IS NULL AND f.project_key IS NOT NULL AND f.project_key <> ''
    SQL
  end

  def down
    remove_index :standalone_compliance_checks, :sandbox_key, if_exists: true
    remove_column :standalone_compliance_checks, :sandbox_key, if_exists: true
  end
end
