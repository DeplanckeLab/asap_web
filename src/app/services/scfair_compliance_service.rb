class ScfairComplianceService
  # gene_policy: the project's choice for genes sharing an Ensembl ID (Scfair::GenePolicy), for its loom check.
  # fragments_path: the ATAC fragments file given to a standalone file check (nil when none was given).
  def initialize(file_path:, schema_id:, logger: Rails.logger, project_compliance: false, remote_db: nil,
                 gene_policy: nil, fragments_path: nil, &progress_cb)
    @file_path = file_path
    @schema_id = schema_id
    @logger = logger
    @project_compliance = project_compliance
    @remote_db = remote_db
    @gene_policy = gene_policy
    @fragments_path = fragments_path
    @progress_cb = progress_cb
  end

  def validate
    Scfair::ComplianceValidationCore.call(
      file_path: @file_path,
      schema_id: @schema_id,
      logger: @logger,
      progress_cb: @progress_cb,
      project_compliance: @project_compliance,
      remote_db: @remote_db,
      gene_policy: @gene_policy,
      fragments_path: @fragments_path
    )
  end
end
