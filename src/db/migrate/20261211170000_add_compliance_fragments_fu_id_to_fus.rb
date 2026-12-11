# frozen_string_literal: true

# The uploaded ATAC fragments file of a standalone file check, recorded on the dataset upload when the check is
# queued (ComplianceFileCheckQueueService). One fragments upload can serve several checks queued at the same time,
# so its compliance_task_id names only the newest; InterruptedJobRecovery re-queues a check with the fragments file
# recorded here.
class AddComplianceFragmentsFuIdToFus < ActiveRecord::Migration[8.1]
  def change
    add_column :fus, :compliance_fragments_fu_id, :integer, if_not_exists: true
  end
end
