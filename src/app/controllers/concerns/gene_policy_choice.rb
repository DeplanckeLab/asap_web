# frozen_string_literal: true

# The gene choice of a project's H5AD export (Scfair::GenePolicy, projects.scfair_gene_policy), shared by the three
# places an export starts: the Loom/H5AD downloads window, the compliance page and publication.
module GenePolicyChoice
  extend ActiveSupport::Concern

  included do
    helper_method :can_choose_gene_policy?, :gene_policy_payload if respond_to?(:helper_method)
  end

  # The owner or an editor chooses; for a public project only an admin (its published H5AD must stay as it is).
  def can_choose_gene_policy?(project)
    editable?(project) && (!project.public? || admin?)
  end

  # Saves the choice; a changed choice re-validates the loom (its gene ID checks pass only with a policy keeping
  # one row per Ensembl ID) when the project went through compliance. Returns whether it changed.
  def save_project_gene_policy!(project, policy)
    return false if project.scfair_gene_policy == policy

    revalidate = !project.publishing? && project.compliance_validation_run?
    project.update!(scfair_gene_policy: policy, being_validated: revalidate || project.being_validated)
    ScfairValidationJob.perform_later(project.id) if revalidate
    true
  end

  # What the downloads window needs to offer the choice.
  def gene_policy_payload(project, publishing: false)
    selectable = Scfair::GenePolicy.selectable(project, publishing: publishing)
    {
      chosen: CompliancePipeline.project_gene_policy(project),
      default: Scfair::GenePolicy::DEFAULT,
      can_choose: can_choose_gene_policy?(project),
      # Every policy, for the one an existing export used (KEEP_ALL is never offered once public).
      labels: Scfair::GenePolicy::POLICIES.transform_values { |info| info[:label] },
      policies: Scfair::GenePolicy::POLICIES.filter_map do |key, info|
        next unless selectable.include?(key)

        { key: key, label: info[:label], description: info[:description],
          compliant: Scfair::GenePolicy.reduces?(key) }
      end
    }
  end
end
