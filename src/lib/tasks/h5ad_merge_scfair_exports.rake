# frozen_string_literal: true

# One H5AD export per loom (output.h5ad): folds the former second export (*.scfair.h5ad) into it.
#
# Per loom with an output.scfair.h5ad, keeps the file the single export should be now:
# - the loom needs a gene choice (Basic.h5ad_gene_choice_needed?) and the project saved one keeping one row per
#   Ensembl ID: the scFAIR file when its run used that choice;
# - the loom needs none: both files hold the same genes, so the newer one.
# A scFAIR file kept replaces output.h5ad and its run is pointed at output.h5ad (attrs output_h5ad_abs, gene_policy;
# a later plain run is pointed at output.h5ad.superseded); otherwise the scFAIR file is deleted. Archived projects
# are listed, not changed (their S3 copy stays as it is).
#
#   bin/rake h5ad:merge_scfair_exports            # dry run
#   APPLY=1 bin/rake h5ad:merge_scfair_exports    # apply
#   ONLY=<project key> ...                        # one project
namespace :h5ad do
  desc 'Fold *.scfair.h5ad exports into output.h5ad (dry run unless APPLY=1)'
  task merge_scfair_exports: :environment do
    apply = ENV['APPLY'] == '1'
    _image, step, _std_method = Basic.export_h5ad_step_and_std_method
    abort 'export_h5ad step not configured' unless step

    scfair_runs = Run.where(step_id: step.id).where("attrs_json LIKE '%scfair.h5ad%'").order(:id).to_a
    by_project = scfair_runs.group_by(&:project_id)
    projects = Project.where(id: by_project.keys).index_by(&:id)
    projects = projects.select { |_id, p| p.key == ENV['ONLY'] } if ENV['ONLY'].present?
    puts "#{apply ? 'APPLY' : 'DRY RUN'}: #{projects.size} project(s) with scFAIR export runs"

    counts = Hash.new(0)
    projects.each_value do |project|
      unless project.archive_status_id.to_i == 1
        puts "#{project.key}: archived (status #{project.archive_status_id}), skipped"
        counts[:archived] += 1
        next
      end

      dir = Basic.project_user_dir(project)
      chosen = CompliancePipeline.project_gene_policy(project)
      by_loom = by_project[project.id].group_by { |r| Basic.safe_parse_json(r.attrs_json, {})['input_loom'].to_s }
      by_loom.each do |loom_rel, runs|
        next if loom_rel.blank?

        scfair_abs = dir + loom_rel.sub(/\.loom\z/i, '.scfair.h5ad')
        plain_rel = Basic.h5ad_rel_path_for_loom(loom_rel)
        plain_abs = dir + plain_rel
        next unless scfair_abs.exist?

        scfair_run = runs.select { |r| r.status_id.to_i == 3 }.max_by(&:id)
        plain_run = Basic.latest_h5ad_export_run(project, loom_rel)
        scfair_policy = scfair_run && Basic.safe_parse_json(scfair_run.attrs_json, {})['scfair_genes'].to_s.presence
        needed = Basic.h5ad_gene_choice_needed?(project, loom_rel)

        keep_scfair =
          if scfair_run.nil?
            false
          elsif needed
            Scfair::GenePolicy.reduces?(chosen) && scfair_policy == chosen
          else
            !plain_abs.exist? || plain_run.nil? || plain_run.status_id.to_i != 3 || scfair_run.id > plain_run.id
          end

        label = "#{project.key} #{loom_rel}: scfair run #{scfair_run&.id || '-'} (#{scfair_policy || '-'}), " \
                "plain run #{plain_run&.id || '-'}, choice needed=#{needed}, saved=#{chosen || '-'}"
        if keep_scfair
          puts "#{label} -> output.scfair.h5ad becomes #{plain_rel}"
          counts[:promoted] += 1
          next unless apply

          File.rename(scfair_abs, plain_abs)
          attrs = Basic.safe_parse_json(scfair_run.attrs_json, {})
          attrs['output_h5ad_abs'] = plain_abs.to_s
          attrs['gene_policy'] = scfair_policy
          scfair_run.update_columns(attrs_json: attrs.to_json)
          # A later plain run no longer describes output.h5ad: point it elsewhere so latest_h5ad_export_run skips it.
          Run.where(project_id: project.id, step_id: step.id).where('id > ?', scfair_run.id).find_each do |r|
            a = Basic.safe_parse_json(r.attrs_json, {})
            next unless a['input_loom'].to_s == loom_rel && a['output_h5ad_abs'].to_s == plain_abs.to_s

            a['output_h5ad_abs'] = "#{plain_abs}.superseded"
            r.update_columns(attrs_json: a.to_json)
          end
        else
          puts "#{label} -> output.scfair.h5ad deleted (#{plain_rel} kept)"
          counts[:deleted] += 1
          File.delete(scfair_abs) if apply
        end
      end
    end
    puts "#{apply ? 'Done' : 'Would do'}: #{counts[:promoted]} promoted, #{counts[:deleted]} deleted, " \
         "#{counts[:archived]} archived project(s) skipped"
  end
end
