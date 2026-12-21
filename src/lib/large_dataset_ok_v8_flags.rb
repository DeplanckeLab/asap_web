# frozen_string_literal: true

require_relative 'filter_v8_python_std_methods'

# Marks v8 steps/methods that may run when the selected input matrix is at or above
# Basic.large_dataset_min_cells (ENV ASAP_LARGE_DATASET_MIN_CELLS).
#
# Step.attrs_json / StdMethod.obj_attrs_json key: Basic::LARGE_DATASET_OK_ATTR
#
# Tested at 1,074,610 cells x 30,000 genes (synthetic, 16 CPUs). Everything except cell_filtering, import_metadata,
# t_test_approx, UMAP [Seurat] and integration needs the asap_run v8.11 image rebuilt on 11 Dec 2026. Times and peak memory at 1.07M cells:
# - normalization: LogNormalize 28 min, CLR 20 min / 34 GiB, scanpy 12 min, SCTransform 43 min / 29 GiB (from 100,000
#   cells the NB model is fitted on 5,000 cells, Seurat's default); scaling: ScaleData 37 min / 55 GiB, scanpy 12 min.
# - hvg: every method under 6 min; pca_sc: scanpy 3 min (2,000 genes), Seurat 4 min (exact from 100,000 cells).
# - clustering: Seurat 22-36 min / 10-13 GB, scanpy 8-10 min / 14 GB; tsne (FFT t-SNE from 100,000 cells) 21-25 min;
#   UMAP scanpy 45 min, Seurat 30 min.
# - de wilcoxon / t-tests 2-5 min after a once-per-loom gene-chunked copy (3 min); markers 7 min; heatmap 30 s.
# - doublet_calling, per sample (required from 100,000 cells): scrublet 23 min / 8 GiB, DoubletFinder 2 h 03 / 44 GiB.
# - gene_filtering (filter.v8.py FilterRows) 62 min / 1 GB.
# - module_score (ASAP.jar ModuleScore, asap_run 11 Dec 2026): 10-11 min / 3-4 GB for 50-500 genes.
# - jackstraw (jackstraw.v8.py, asap_run v8.13; benchmark of 21 Dec 2026, 1,000,000 cells, 2,000 variable genes, 100
#   replicates, 16 CPUs): 55 s for 50 PCs, 63 s for 100, 70 s for 150, 84 s for 200, 19.2 GB each.
# - ge and marker_enrich read gene lists (DE results, marker tables) and the gene sets in the database, never the cell
#   matrix, so their cost does not depend on the number of cells.
# Not flagged: DESeq2 (kept in memory by decision), the legacy gene_filtering methods that run R/filtering.R (Brennecke
# hvg, m3drop: they load the whole matrix; superseded by the hvg step) and other steps not tested.
# Not concerned: integration. It makes a new project through the Parsing method `integration` (the Harmony / CCA /
# RPCA / scVI / Uncorrected choice is a project attribute, not a method row) and never goes through the size gate;
# Harmony took 79 min / 12 GB at 1.07M cells, and from January 2027 integration.v8.R runs CCA / RPCA above 50,000
# cells on a sketch of 5,000 cells per batch.
module LargeDatasetOkV8Flags
  VERSION_ID = 8
  STEP_NAMES = %w[cell_filtering import_metadata heatmap markers ge marker_enrich module_score].freeze
  STD_METHOD_SPECS = [
    # Every row of the step named method_name or one of its aliases is flagged: a step can hold an obsolete twin with
    # the same name or an older one. Until 21 Dec 2026 only the first row found was flagged, and on dev and prod that
    # was the obsolete one for LogNormalize (seurat_log 343 live, seurat 313 obsolete) and SLM (seurat_slm 369 live,
    # 372 obsolete).
    { step_name: 'normalization', method_name: 'seurat_log', aliases: %w[seurat] },
    { step_name: 'normalization', method_name: 'seurat_rc' },
    { step_name: 'normalization', method_name: 'seurat_clr' },
    { step_name: 'normalization', method_name: 'seurat_sct' },
    { step_name: 'normalization', method_name: 'scanpy' },
    { step_name: 'hvg', method_name: 'vst' },
    { step_name: 'hvg', method_name: 'dispersion' },
    { step_name: 'hvg', method_name: 'mvp' },
    { step_name: 'hvg', method_name: 'hvg_seurat' },
    { step_name: 'hvg', method_name: 'hvg_seurat_v3' },
    { step_name: 'hvg', method_name: 'hvg_cell_ranger' },
    # aliases: names of rows created before the reference_data tasks renamed these methods (4-5 July 2026).
    { step_name: 'pca_sc', method_name: 'pca', aliases: %w[scanpy] },
    { step_name: 'pca_sc', method_name: 'seurat' },
    { step_name: 'jackstraw', method_name: 'jackstraw' },
    { step_name: 'clustering', method_name: 'seurat_louvain' },
    { step_name: 'clustering', method_name: 'seurat_louvain_mlr' },
    { step_name: 'clustering', method_name: 'seurat_slm' },
    { step_name: 'clustering', method_name: 'seurat_leiden' },
    { step_name: 'clustering', method_name: 'scanpy_leiden' },
    { step_name: 'clustering', method_name: 'scanpy_louvain' },
    { step_name: 'tsne', method_name: 'scanpy' },
    { step_name: 'tsne', method_name: 'seurat', aliases: %w[seurat_tsne] },
    { step_name: 'umap', method_name: 'scanpy' },
    # umap.v8.R from asap_run 8.11 on (before, its unused FindNeighbors call failed above about 500k cells)
    { step_name: 'umap', method_name: 'seurat', aliases: %w[seurat_umap] },
    { step_name: 'de', method_name: 't_test_approx' },
    { step_name: 'de', method_name: 'wilcoxon' },
    { step_name: 'de', method_name: 't_test' },
    { step_name: 'de', method_name: 't_test_overestim_var' },
    { step_name: 'doublet_calling', method_name: 'doublet_finder' },
    { step_name: 'doublet_calling', method_name: 'scrublet' }
  ].freeze
  # Methods matched by the script their command runs (the Step command_json merged with the StdMethod's, as
  # ReqsController#create_runs does), where the method names are not defined in this repository.
  COMMAND_SPECS = [
    { step_name: 'scaling', program: /\bscaling\.v8\.(?:R|py)\b/ },
    { step_name: 'gene_filtering', program: %r{\bfilter\.v8\.py\b}, filter_mode: 'FilterRows' }
  ].freeze

  class << self
    def upsert!(version_id: VERSION_ID, docker_image_id: nil)
      docker_image = resolve_docker_image!(version_id, docker_image_id)
      summary = { updated: [], unchanged: [], missing: [] }

      STEP_NAMES.each do |step_name|
        step = Step.find_by(docker_image_id: docker_image.id, name: step_name)
        unless step
          summary[:missing] << "step:#{step_name}"
          next
        end

        attrs = Basic.safe_parse_json(step.attrs_json, {})
        if Basic.json_flag_true?(attrs[Basic::LARGE_DATASET_OK_ATTR])
          summary[:unchanged] << "step:#{step_name}##{step.id}"
          next
        end

        attrs = attrs.merge(Basic::LARGE_DATASET_OK_ATTR => true)
        step.update!(attrs_json: JSON.pretty_generate(attrs))
        summary[:updated] << "step:#{step_name}##{step.id}"
      end

      STD_METHOD_SPECS.each do |spec|
        step = Step.find_by(docker_image_id: docker_image.id, name: spec[:step_name])
        unless step
          summary[:missing] << "step:#{spec[:step_name]}"
          next
        end

        std_methods = std_methods_for_spec(docker_image, step, spec)
        if std_methods.empty?
          summary[:missing] << "std_method:#{spec[:step_name]}/#{spec[:method_name]}"
          next
        end

        std_methods.each { |sm| flag_std_method!(sm, summary) }
      end

      COMMAND_SPECS.each do |spec|
        step = Step.find_by(docker_image_id: docker_image.id, name: spec[:step_name])
        unless step
          summary[:missing] << "step:#{spec[:step_name]}"
          next
        end

        step_cmd = Basic.safe_parse_json(step.command_json, {})
        step_cmd = {} unless step_cmd.is_a?(Hash)
        matched = StdMethod.where(docker_image_id: docker_image.id, step_id: step.id).order(:id).select do |sm|
          method_cmd = Basic.safe_parse_json(sm.command_json, {})
          command_matches?(step_cmd.merge(method_cmd.is_a?(Hash) ? method_cmd : {}), spec)
        end
        summary[:missing] << "std_method:#{spec[:step_name]}/#{spec[:program].source}" if matched.empty?
        matched.each { |sm| flag_std_method!(sm, summary) }
      end

      summary
    end

    # Rows of the step named after the spec (method_name or an alias), live and obsolete, in id order.
    def std_methods_for_spec(docker_image, step, spec)
      StdMethod.where(docker_image_id: docker_image.id, step_id: step.id,
                      name: [spec[:method_name], *spec[:aliases]]).order(:id).to_a
    end

    private

    def flag_std_method!(std_method, summary)
      label = "std_method:#{std_method.name}##{std_method.id}"
      obj_attrs = Basic.safe_parse_json(std_method.obj_attrs_json, {})
      if Basic.json_flag_true?(obj_attrs[Basic::LARGE_DATASET_OK_ATTR])
        summary[:unchanged] << label
        return
      end

      obj_attrs = obj_attrs.merge(Basic::LARGE_DATASET_OK_ATTR => true)
      std_method.update!(obj_attrs_json: JSON.pretty_generate(obj_attrs))
      summary[:updated] << label
    end

    def command_matches?(h_cmd, spec)
      return false unless h_cmd["program"].to_s.match?(spec[:program])
      return true unless spec[:filter_mode]

      FilterV8PythonStdMethods.filter_mode(h_cmd) == spec[:filter_mode]
    end

    def resolve_docker_image!(version_id, docker_image_id)
      return DockerImage.find(docker_image_id) if docker_image_id.present?

      version = Version.find_by(id: version_id)
      raise "Version #{version_id} not found" unless version

      docker_image = Basic.get_asap_docker(version)
      raise "No ASAP docker image for version #{version_id}" unless docker_image

      docker_image
    end
  end
end
