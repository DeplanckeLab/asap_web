# frozen_string_literal: true

# A standalone check submitted by a user is private (its owner and admins). Its owner can create a share link,
# /compliance/shared/:share_token, that anyone holding it can open (read-only, dataset URLs hidden); revoking it
# clears the token.
class AddShareTokenToStandaloneComplianceChecks < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_column :standalone_compliance_checks, :share_token, :string, if_not_exists: true
    add_index :standalone_compliance_checks, :share_token, unique: true, algorithm: :concurrently, if_not_exists: true
  end
end
