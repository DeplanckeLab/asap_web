# frozen_string_literal: true

# Upserts the ASAP release v8 JackStraw step and its StdMethod, and holds what other code needs to know about it.
#
# JackStraw (Chung & Storey 2015, Bioinformatics 31:545, PMID 25336500) tests which principal components carry more
# signal than random: Seurat's JackStraw + ScoreJackStraw, run after RunPCA. asap_run's jackstraw.v8.py (from image
# v8.13) gives the same PC p-values as Seurat; it recomputes each replicate's PCA exactly from an update of X'X
# instead of over the cells (1,000,000 cells, 2,000 genes, 100 replicates, 16 CPUs: 55 s for 50 PCs, 84 s for 200,
# 19.2 GB).
#
# The form picks a PCA run (pca_sc output). The script reads that PCA's own inputs, which set_run resolves from the
# PCA run (pca_run_inputs): the scaled layer (--input_meta) and its variable genes (--features, left out when the
# PCA used all genes). As Seurat, JackStraw is not offered on SCTransform data, nor on a PCA whose input is not a
# scaled layer (pca_unavailable_reason).
#
# Downstream, the UMAP, t-SNE and clustering forms default their number of PCs to the leading significant PCs of the
# latest successful JackStraw run on the chosen PCA (leading_pcs_by_pca_annot, DOWNSTREAM_NBER_PCS_DEFAULT_EXPRESSION).
module JackstrawV8StdMethods
  VERSION_ID = 8
  STEP_NAME = "jackstraw"
  STD_METHOD_NAME = "jackstraw"
  PCA_STEP_NAME = "pca_sc"
  SCALING_STEP_NAME = "scaling"
  SCTRANSFORM_METHOD_NAMES = %w[seurat_sct].freeze
  SUCCESS_STATUS_ID = 3
  # The number-of-PCs fields of UMAP, t-SNE and clustering start at 2 PCs.
  MIN_DOWNSTREAM_PCS = 2

  # Default of "Number of PCs from PCA to use" in UMAP, t-SNE and clustering: the leading significant PCs of the
  # latest JackStraw run on the chosen PCA (input option field jackstraw_nber_pcs, see
  # projects/views/_attributes.html.erb), else 50, at most the PCs the PCA computed. "?50" is the value of a field the
  # selected options do not have (lib/attr_selection_expression.js).
  DOWNSTREAM_NBER_PCS_DEFAULT_EXPRESSION = "min(#input_matrix.jackstraw_nber_pcs|min?50, #input_matrix.nber_rows|min)"
  DOWNSTREAM_NBER_PCS_DESCRIPTION = "Number of principal components used as input, at most the number computed by " \
                                    "PCA. Default: the significant PCs found by JackStraw on this PCA when it was " \
                                    "run (the latest run), else 50."

  OUTPUT_PVALUES_DATASET = "/row_attrs/_jackstraw_\#{run_num}_\#{std_method_name}"
  OUTPUT_PC_DATASET = "/attrs/_jackstraw_\#{run_num}_\#{std_method_name}_pc"
  OUTPUT_QQ_DATASET = "/attrs/_jackstraw_\#{run_num}_\#{std_method_name}_qq"

  HELP_MANY_PCS = "Large and heterogeneous datasets have many significant PCs: about 50 for a typical dataset, " \
                  "100 to 150 for an atlas with hundreds of cell types."

  # Merged into step.command_json before the std_method command_json.
  STEP_COMMAND_JSON = {
    "host_name" => "localhost",
    "docker_image" => "asap_run",
    "async" => true
  }.freeze

  # The three datasets of jackstraw.v8.py, written into the PCA's Loom (finish_run registers them as annots, so that
  # deleting the run removes them from the Loom).
  STEP_OUTPUT_JSON = {
    "expected_outputs" => {
      "output_matrix" => {
        "types" => ["dataset", "mdata", "row_mdata", "numeric_mdata"],
        "filepath" => "\#{input_matrix_filename}",
        "dataset" => "\#{output_matrix_dataset}",
        "never_empty" => true
      },
      "output_pc_table" => {
        "types" => ["dataset", "mdata", "global_mdata"],
        "filepath" => "\#{input_matrix_filename}",
        "dataset" => "\#{output_pc_dataset}",
        "never_empty" => true
      },
      "output_qq_table" => {
        "types" => ["dataset", "mdata", "global_mdata"],
        "filepath" => "\#{input_matrix_filename}",
        "dataset" => "\#{output_qq_dataset}",
        "never_empty" => true
      },
      "output_json" => {
        "types" => ["json_file"],
        "filename" => "output.json",
        "never_empty" => true
      },
      "output_log" => {
        "types" => ["log_file"],
        "filename" => "output.log"
      },
      "exec_stdout" => {
        "types" => ["log_file"],
        "filename" => "exec.out"
      },
      "exec_stderr" => {
        "types" => ["log_file"],
        "filename" => "exec.err"
      }
    }
  }.freeze

  METHOD_ATTRS_JSON = {
    "input_matrix" => {
      "label" => "PCA",
      "description" => "PCA run to test. JackStraw reads the scaled matrix and the variable genes this PCA was " \
                       "computed from. PCA runs on SCTransform data or on a matrix that is not scaled are not " \
                       "offered (Seurat refuses JackStraw on SCTransform data).",
      "widget" => "input_data",
      "valid_types" => [["dataset"], ["col_mdata"], ["numeric_mdata"]],
      "source_steps" => [PCA_STEP_NAME],
      "req_data_structure" => "array",
      "constraints" => {},
      "min_nber_items" => 1,
      "max_nber_items" => 1
    },
    "nber_pcs" => {
      "label" => "Number of PCs to test",
      "description" => "Principal components tested, from PC 1 (Seurat's dims), at most the number computed by the " \
                       "PCA. #{HELP_MANY_PCS}",
      "type" => "int",
      "min_val" => 2,
      "max_val" => 200,
      "widget" => "select",
      "not_null" => 1,
      "default_expression" => "#input_matrix.nber_rows|min",
      "max_val_expression" => "min(#input_matrix.nber_rows|min, 200)",
      "requires" => ["input_matrix"]
    },
    "num_replicate" => {
      "advanced" => true,
      "label" => "Replicates",
      "description" => "Number of replicates, each with its own random permutation (Seurat's num.replicate).",
      "widget" => "textfield",
      "type" => "int",
      "default" => 100,
      "min_val" => 1
    },
    "prop_freq" => {
      "advanced" => true,
      "label" => "Fraction of genes permuted",
      "description" => "Fraction of the PCA's genes permuted in each replicate, at least 3 genes (Seurat's prop.freq).",
      "widget" => "textfield",
      "type" => "float",
      "default" => 0.01,
      "min_val" => 0,
      "max_val" => 1
    },
    "score_thresh" => {
      "advanced" => true,
      "label" => "Gene p-value threshold",
      "description" => "A gene counts for a PC when its empirical p-value is at most this value " \
                       "(ScoreJackStraw's score.thresh).",
      "widget" => "textfield",
      "type" => "float",
      "default" => 1e-05,
      "min_val" => 0,
      "max_val" => 1
    },
    "pc_thresh" => {
      "advanced" => true,
      "label" => "PC p-value threshold",
      "description" => "A PC is significant below this JackStraw p-value.",
      "widget" => "textfield",
      "type" => "float",
      "default" => 0.05,
      "min_val" => 0,
      "max_val" => 1
    },
    "seed" => {
      "advanced" => true,
      "label" => "Random seed",
      "description" => "Seed of the permutations (reproducibility).",
      "widget" => "textfield",
      "type" => "int",
      "default" => 42,
      "min_val" => 0
    }
  }.freeze

  STD_METHOD_COMMAND_JSON = {
    "program" => "python3.12 -u jackstraw.v8.py",
    "opts" => [
      { "opt" => "-loom", "param_key" => "input_matrix_filename" },
      # The PCA's own inputs, resolved from the PCA run by Basic.set_run (pca_run_inputs)
      { "opt" => "--input_meta", "param_key" => "pca_input_matrix_dataset" },
      { "opt" => "--features", "param_key" => "pca_variable_features_dataset", "omit_when_null" => true },
      { "opt" => "--output_meta", "param_key" => "output_matrix_dataset", "value" => OUTPUT_PVALUES_DATASET },
      { "opt" => "--output_pc_meta", "param_key" => "output_pc_dataset", "value" => OUTPUT_PC_DATASET },
      { "opt" => "--output_qq_meta", "param_key" => "output_qq_dataset", "value" => OUTPUT_QQ_DATASET },
      { "opt" => "--n_pcs", "param_key" => "nber_pcs" },
      { "opt" => "--num_replicate", "param_key" => "num_replicate" },
      { "opt" => "--prop_freq", "param_key" => "prop_freq" },
      { "opt" => "--score_thresh", "param_key" => "score_thresh" },
      { "opt" => "--pc_thresh", "param_key" => "pc_thresh" },
      { "opt" => "--seed", "param_key" => "seed" },
      { "opt" => "-o", "param_key" => "output_dir" }
    ],
    "predict_params" => %w[nber_cols nber_rows std_method_name]
  }.freeze

  SHOW_VIEW_JSON = [
    {
      "horiz_elements" => [
        { "id" => "card-params", "type" => "card", "class" => "h-100", "container_class" => "col-md-6" },
        { "id" => "card-downloads", "type" => "card", "class" => "h-100", "container_class" => "col-md-6" }
      ]
    },
    {
      "horiz_elements" => [
        { "id" => "card-results", "type" => "card", "class" => "h-100", "container_class" => "col-md-12" }
      ]
    },
    {
      "admin" => false,
      "horiz_elements" => [
        {
          "id" => "card-exec_stdout", "type" => "card", "class" => "h-100", "container_class" => "col-md-6",
          "output_name" => "exec_stdout", "title" => "Docker execution STDOUT", "partial" => "text_file_content",
          "admin" => true
        },
        {
          "id" => "card-exec_stderr", "type" => "card", "class" => "h-100", "container_class" => "col-md-6",
          "output_name" => "exec_stderr", "title" => "Docker execution STDERR", "partial" => "text_file_content",
          "admin" => true
        }
      ]
    }
  ].freeze

  ATTR_LAYOUT_JSON = [
    {
      "horiz_elements" => [
        {
          "type" => "card",
          "card-header" => "Input data",
          "container_class" => "col-md-6",
          "class" => "card h-100",
          "label_class" => "col-md-6",
          "attr_list" => %w[input_matrix]
        },
        {
          "type" => "card",
          "card-header" => "Parameters",
          "container_class" => "col-md-6",
          "class" => "card h-100",
          "label_class" => "col-md-6",
          "attr_list" => %w[nber_pcs num_replicate prop_freq score_thresh pc_thresh seed]
        }
      ]
    }
  ].freeze

  STEP_DESCRIPTION = "Which principal components of a PCA carry more signal than random (Seurat's JackStraw and " \
                     "ScoreJackStraw), to choose how many PCs UMAP, t-SNE and clustering use: their forms then " \
                     "start from the leading significant PCs. #{HELP_MANY_PCS}".freeze
  STD_METHOD_DESCRIPTION = "Seurat's JackStraw and ScoreJackStraw (Chung & Storey 2015), with the same PC p-values: " \
                           "each replicate permutes 1% of the PCA's genes across the cells and recomputes the PCA " \
                           "exactly. Runs on the scaled matrix and the variable genes of the chosen PCA; not on " \
                           "SCTransform data. #{HELP_MANY_PCS}".freeze

  class << self
    def upsert!(version_id: VERSION_ID, docker_image_id: nil)
      docker_image = resolve_docker_image!(version_id, docker_image_id)
      speed = Speed.find_by(id: 1) || Speed.first
      raise "No Speed row found" unless speed

      summary = { created: [], updated: [], unchanged: [], ranks_shifted: [] }
      step = ensure_step!(version_id, docker_image, summary)

      attrs = build_std_method_attrs(step: step, docker_image: docker_image, speed: speed)
      record = StdMethod.find_by(name: STD_METHOD_NAME, step_id: step.id, version_id: version_id)

      if record.nil?
        StdMethod.create!(attrs)
        summary[:created] << "std_method:#{STD_METHOD_NAME}"
      else
        # Keeps the keys set by other tasks (large_dataset_ok from asap:large_dataset_ok_v8_flags)
        attrs[:obj_attrs_json] = merged_json(record.obj_attrs_json, attrs[:obj_attrs_json])
        if std_method_changed?(record, attrs)
          record.update!(attrs)
          summary[:updated] << "std_method:#{STD_METHOD_NAME}##{record.id}"
        else
          summary[:unchanged] << "std_method:#{STD_METHOD_NAME}##{record.id}"
        end
      end

      summary
    end

    # The datasets the PCA run was computed from, for the JackStraw command: { input_dataset:, features_dataset: }.
    # The PCA's command line says what it ran on (--input_meta, and --features unless it used all genes); a run without
    # one falls back to its form values (input_matrix, variable_features_dataset).
    def pca_run_inputs(pca_run)
      opts = command_opts(pca_run)
      attrs = run_attrs(pca_run)
      input_sel = selection(attrs["input_matrix"])
      if opts.key?("--input_meta")
        { input_dataset: opts["--input_meta"].presence, features_dataset: opts["--features"].presence,
          input_selection: input_sel }
      else
        { input_dataset: selection_dataset(input_sel),
          features_dataset: selection_dataset(selection(attrs["variable_features_dataset"])),
          input_selection: input_sel }
      end
    end

    # Why JackStraw cannot run on this PCA run, or nil when it can. Seurat refuses JackStraw on SCTransform data
    # ("JackStraw cannot be run on SCTransform-normalized data"), and its permutations are made in the scaled matrix
    # the PCA used.
    def pca_unavailable_reason(pca_run)
      return "imported, so the scaled matrix it was computed from is unknown" unless pca_run

      inputs = pca_run_inputs(pca_run)
      return "the matrix it was computed from is unknown" if inputs[:input_dataset].blank?

      input_annot = input_annot_for(pca_run, inputs)
      input_run = Run.find_by(id: inputs.dig(:input_selection, "run_id")) || input_annot&.run
      if sctransform_lineage?(input_run)
        return "it was computed on SCTransform data, and JackStraw does not apply to SCTransform residuals " \
               "(Seurat refuses it too)"
      end
      unless scaled_input?(inputs[:input_dataset], input_annot, input_run)
        return "its input matrix is not scaled (Scaling step): JackStraw permutes the scaled genes the PCA used"
      end

      nil
    end

    # PCA outputs offered by the JackStraw form, and the others with the reason: [offered, [[annot, reason], ...]].
    def partition_pca_annots(annots, runs_by_id = {})
      runs = runs_by_id.dup
      missing = annots.map(&:run_id).compact.uniq - runs.keys
      Run.where(id: missing).each { |r| runs[r.id] = r } if missing.any?
      reasons = {}
      offered = []
      excluded = []
      annots.each do |annot|
        run = annot.imported ? nil : runs[annot.run_id]
        key = run&.id || "annot:#{annot.id}"
        reasons[key] = pca_unavailable_reason(run) unless reasons.key?(key)
        reasons[key] ? excluded << [annot, reasons[key]] : offered << annot
      end
      [offered, excluded]
    end

    # { PCA annot id => PCs } for the PCA outputs among annots that have a successful JackStraw run: the leading
    # significant PCs (n_leading_significant_pcs) of the latest such run, at most the PCs the PCA computed. Left out
    # when fewer than 2 PCs are significant in a row: the forms then keep their usual default.
    def leading_pcs_by_pca_annot(project, annots)
      annots = Array(annots).compact
      return {} if project.nil? || annots.empty?

      step_ids = Step.where(name: STEP_NAME).pluck(:id)
      return {} if step_ids.empty?

      by_id = annots.index_by(&:id)
      latest = {}
      Run.where(project_id: project.id, step_id: step_ids, status_id: SUCCESS_STATUS_ID).order(:id).each do |run|
        annot_id = selection(run_attrs(run)["input_matrix"])&.dig("annot_id").to_i
        latest[annot_id] = run if by_id.key?(annot_id)
      end

      latest.each_with_object({}) do |(annot_id, run), h|
        n = leading_pcs(read_output_json(project, run))
        next unless n

        pcs = by_id[annot_id].nber_rows.to_i
        n = [n, pcs].min if pcs.positive?
        h[annot_id] = n if n >= MIN_DOWNSTREAM_PCS
      end
    end

    # n_leading_significant_pcs of a JackStraw output.json (PCs before the first with p >= pc_thresh), else computed
    # from its pc_pvalues.
    def leading_pcs(h_res)
      js = h_res.is_a?(Hash) ? h_res["jackstraw"] : nil
      return nil unless js.is_a?(Hash)

      n = Integer(js["n_leading_significant_pcs"], exception: false) if js["n_leading_significant_pcs"]
      return n if n

      p = Array(js["pc_pvalues"]).map { |v| Float(v, exception: false) }
      return nil if p.empty? || p.any?(&:nil?)

      thresh = Float(h_res.dig("parameters", "pc_thresh") || 0.05, exception: false) || 0.05
      p.index { |v| v >= thresh } || p.size
    end

    def output_json_path(project, run)
      Pathname.new(ENV.fetch("USER_DATA_DIR")) + project.user_id.to_s + project.key + (run.step&.name || STEP_NAME) +
        run.id.to_s + "output.json"
    end

    def read_output_json(project, run)
      path = output_json_path(project, run)
      File.exist?(path) ? Basic.safe_parse_json(File.read(path), {}) : {}
    rescue StandardError
      {}
    end

    # A run attr holding an input_data selection (JSON string, object, or array of one), as a Hash
    def selection(value)
      v = value.is_a?(String) ? Basic.safe_parse_json(value, nil) : value
      v = v.first if v.is_a?(Array)
      v.is_a?(Hash) ? v : nil
    end

    private

    def run_attrs(run)
      h = Basic.safe_parse_json(run&.attrs_json, {})
      h.is_a?(Hash) ? h : {}
    end

    # The options of the run's command line, { "--flag" => value }
    def command_opts(run)
      h = Basic.safe_parse_json(run&.command_json, {})
      opts = h.is_a?(Hash) ? Array(h["opts"] || h[:opts]) : []
      opts.each_with_object({}) do |o, acc|
        next unless o.is_a?(Hash) && o["opt"].present?

        acc[o["opt"].to_s] = o["value"].to_s.strip
      end
    end

    def selection_dataset(sel)
      return nil unless sel

      (sel["annot_id"].present? && Annot.find_by(id: sel["annot_id"])&.name).presence || sel["output_dataset"].presence
    end

    def input_annot_for(pca_run, inputs)
      sel = inputs[:input_selection]
      annot = Annot.find_by(id: sel["annot_id"]) if sel && sel["annot_id"].present?
      annot = nil if annot && annot.name != inputs[:input_dataset]
      annot || Annot.where(project_id: pca_run.project_id, name: inputs[:input_dataset]).order(id: :desc).first
    end

    def sctransform_lineage?(input_run)
      return false unless input_run

      ids = input_run.lineage_run_ids.to_s.split(",").map(&:strip).reject(&:blank?).map(&:to_i) + [input_run.id]
      Run.joins(:std_method).where(id: ids.uniq, std_methods: { name: SCTRANSFORM_METHOD_NAMES }).exists?
    end

    def scaled_input?(dataset, input_annot, input_run)
      return false unless dataset.to_s.start_with?("/layers/")

      step_id = input_annot&.effective_source_step_id || input_run&.step_id
      Step.find_by(id: step_id)&.name == SCALING_STEP_NAME
    end

    # The version's asap_run image, as asap:large_dataset_ok_v8_flags resolves it (that task must find the step), else
    # the image tagged v<version>.
    def resolve_docker_image!(version_id, docker_image_id)
      return DockerImage.find(docker_image_id) if docker_image_id.present?

      version = Version.find_by(id: version_id)
      raise "Version #{version_id} not found" unless version

      image = Basic.get_asap_docker(version) || DockerImage.find_by(tag: "v#{version_id}")
      raise "No DockerImage found for version_id=#{version_id}" unless image

      image
    end

    def ensure_step!(version_id, docker_image, summary)
      step = Step.find_by(name: STEP_NAME, version_id: version_id, docker_image_id: docker_image.id)
      created = step.nil?
      step ||= Step.new(name: STEP_NAME, version_id: version_id, docker_image_id: docker_image.id)
      pca = Step.find_by(name: PCA_STEP_NAME, version_id: version_id, docker_image_id: docker_image.id)

      if created
        step.rank = rank_after_pca!(pca, docker_image, version_id, summary)
        step.group_name = pca&.group_name
        step.color = pca&.color
      end

      step.obj_name = STEP_NAME
      step.label = "JackStraw"
      step.tag = STEP_NAME
      step.description = STEP_DESCRIPTION
      step.multiple_runs = true
      step.is_std_step = true
      step.has_std_form = true
      step.has_std_view = true
      step.hidden = false
      step.admin = false
      step.method_attrs_json = JSON.pretty_generate(METHOD_ATTRS_JSON)
      step.command_json = JSON.pretty_generate(STEP_COMMAND_JSON)
      step.output_json = JSON.pretty_generate(STEP_OUTPUT_JSON)
      step.show_view_json = JSON.pretty_generate(SHOW_VIEW_JSON)
      # Single-cell projects, as PCA [Seurat]; other keys (large_dataset_ok, default_std_method...) are kept
      step_attrs = Basic.safe_parse_json(step.attrs_json.to_s, {})
      step_attrs = {} unless step_attrs.is_a?(Hash)
      new_step_attrs = step_attrs.merge("project_types" => ProjectType::SC_LIKE_TAGS)
      step.attrs_json = JSON.pretty_generate(new_step_attrs) if created || new_step_attrs != step_attrs

      if created
        step.save!
        summary[:created] << "step:#{STEP_NAME}##{step.id}"
      elsif step.changed?
        step.save!
        summary[:updated] << "step:#{STEP_NAME}##{step.id}"
      else
        summary[:unchanged] << "step:#{STEP_NAME}##{step.id}"
      end
      step
    end

    # Rank right after PCA. Steps are listed by rank, then name, and "jackstraw" sorts before most step names: when a
    # step already has the next rank, the steps after PCA move down by one to make room (their order is kept).
    def rank_after_pca!(pca, docker_image, version_id, summary)
      scope = Step.where(version_id: version_id, docker_image_id: docker_image.id).where.not(name: STEP_NAME)
      return scope.maximum(:rank).to_i + 1 unless pca&.rank

      target = pca.rank + 1
      if scope.where(rank: target).exists?
        scope.where("rank >= ?", target).order(rank: :desc, id: :desc).each do |s|
          s.update_columns(rank: s.rank + 1)
          summary[:ranks_shifted] << "step:#{s.name}##{s.id} #{s.rank - 1}->#{s.rank}"
        end
      end
      target
    end

    def build_std_method_attrs(step:, docker_image:, speed:)
      {
        name: STD_METHOD_NAME,
        label: "JackStraw [Seurat]",
        short_label: "JackStraw",
        description: STD_METHOD_DESCRIPTION,
        link: '[<a href="https://satijalab.org/seurat/reference/jackstraw">Reference</a>]',
        version_id: step.version_id,
        docker_image_id: docker_image.id,
        step_id: step.id,
        speed_id: speed.id,
        nber_cores: 1,
        obsolete: false,
        attrs_json: "{}",
        attr_layout_json: JSON.pretty_generate(ATTR_LAYOUT_JSON),
        obj_attrs_json: { "project_types" => ProjectType::SC_LIKE_TAGS, "handles_log" => false }.to_json,
        command_json: JSON.pretty_generate(STD_METHOD_COMMAND_JSON),
        output_json: JSON.pretty_generate(STEP_OUTPUT_JSON)
      }
    end

    # The keys of new_json set over those of current_json (kept when new_json does not have them). The current text is
    # returned when nothing changes, so that its formatting does not count as a change.
    def merged_json(current_json, new_json)
      current = Basic.safe_parse_json(current_json.to_s, {})
      current = {} unless current.is_a?(Hash)
      merged = current.merge(JSON.parse(new_json))
      merged == current ? current_json : JSON.pretty_generate(merged)
    end

    def std_method_changed?(record, attrs)
      %i[label description link speed_id command_json output_json attrs_json attr_layout_json obj_attrs_json
         short_label obsolete].any? do |key|
        current = record.public_send(key)
        if key == :obj_attrs_json
          Basic.safe_parse_json(current.to_s, {}) != Basic.safe_parse_json(attrs[key].to_s, {})
        else
          current.to_s != attrs[key].to_s
        end
      end
    end
  end
end
