# frozen_string_literal: true

# Upserts ASAP release v8 HVG StdMethod rows:
#   - R-based methods (vst, dispersion, mvp) using hvg.v8.R
#     with per-method CLI options exposed in attrs_json.
#   - Python-based methods (seurat, seurat_v3, cell_ranger) using hvg.v8.py.
module HvgV8StdMethods
  VERSION_ID = 8
  STEP_NAME = "hvg"

  INPUT_ONLY_LAYOUT = <<~JSON.strip
    [
    {
    "horiz_elements" :
    [
     {"type" : "card",
      "card-header" : "Input data",
      "container_class" : "col-md-12",
      "class" : "card h-100",
      "label_class" : "col-md-6",
      "attr_list" : ["input_matrix"]
     }
    ]
    }
    ]
  JSON

  SEURAT_SELECTION_METHOD = {
    "vst" => "vst",
    "dispersion" => "disp",
    "mvp" => "mvp"
  }.freeze

  R_PARAM_OPTS = {
    "n_top_genes" => "--n_top_genes",
    "loess_span" => "--loess_span",
    "clip_max" => "--clip_max",
    "mean_cutoff" => "--mean_cutoff",
    "dispersion_cutoff" => "--dispersion_cutoff"
  }.freeze

  OUTPUT_MATRIX_DATASET = '/row_attrs/#{step_tag}_#{std_method_name}'.freeze

  # hvg.v8.py options (Scanpy methods). Every flavor keeps exactly n_top_genes genes.
  PY_PARAM_OPTS = {
    "n_top_genes" => "--n_top_genes"
  }.freeze

  # Scanpy's seurat_v3 models raw counts: its input comes from the count matrices, not from normalization (the step's
  # input_matrix offers only normalization outputs). Merged over the step's input_matrix (Basic.get_std_method_attrs).
  COUNTS_INPUT_MATRIX = {
    "source_steps" => %w[parsing cell_filtering gene_filtering],
    "preferred_source_steps" => %w[gene_filtering cell_filtering parsing],
    "description" => "Raw counts (the parsed, cell-filtered or gene-filtered matrix): seurat_v3 models count data"
  }.freeze

  PARAM_DEFS = {
    "n_top_genes" => {
      "label" => "Number of top genes",
      "widget" => "textfield",
      "description" => "Number of top variable genes to select",
      "default" => 2000,
      "min_val" => 1
    },
    "loess_span" => {
      "advanced" => true,
      "label" => "Loess span",
      "widget" => "textfield",
      "description" => "Span of the loess fit of log(variance) on log(mean)",
      "default" => "0.3"
    },
    "clip_max" => {
      "advanced" => true,
      "label" => "Clip max",
      "widget" => "textfield",
      "description" => "After standardization, values above this are clipped. auto: square root of the number of cells (Seurat's default)",
      "default" => "auto"
    },
    # Mean var. plot only. Not folded: the two cutoffs decide which genes it keeps (n_top_genes only caps the count).
    "mean_cutoff" => {
      "label" => "Mean cutoff",
      "widget" => "textfield",
      "description" => "Min and max mean expression cutoffs as 'min,max' (e.g. '0.1,8')",
      "default" => "0.1,8"
    },
    "dispersion_cutoff" => {
      "label" => "Dispersion cutoff",
      "widget" => "textfield",
      "description" => "Min and max dispersion cutoffs as 'min,max' (e.g. '1,Inf')",
      "default" => "1,Inf"
    }
  }.freeze

  class << self
    def upsert!(version_id: VERSION_ID, docker_image_id: nil)
      docker_image = resolve_docker_image!(version_id, docker_image_id)
      step = Step.find_by!(name: STEP_NAME, version_id: version_id, docker_image_id: docker_image.id)
      speed = Speed.find_by(id: 1) || Speed.first
      raise "No Speed row found" unless speed

      summary = { created: [], updated: [], unchanged: [] }

      definitions.each do |defn|
        record = StdMethod.find_by(name: defn[:name], step_id: step.id, version_id: version_id)
        attrs = build_attrs(defn, step: step, docker_image: docker_image, speed: speed)

        if record.nil?
          StdMethod.create!(attrs)
          summary[:created] << defn[:name]
        elsif std_method_changed?(record, attrs)
          record.update!(attrs)
          summary[:updated] << defn[:name]
        else
          summary[:unchanged] << defn[:name]
        end
      end

      summary
    end

    def definitions
      r_methods + python_methods
    end

    private

    def r_methods
      [
        {
          name: "vst",
          label: "vst [Seurat]",
          description: "Identifies features (Highly Variable Genes, or HVG) that are outliers on a 'mean variability plot'." \
                       "<br/><b>vst</b>: First, fits a line to the relationship of log(variance) and log(mean) using local polynomial regression (loess). " \
                       "Then standardizes the feature values using the observed mean and expected variance (given by the fitted line). " \
                       "Feature variance is then calculated on the standardized values after clipping to a maximum (see Clip max).",
          link: '[<a href="https://satijalab.org/seurat/reference/findvariablefeatures">Reference</a>]',
          handles_log: false,
          project_types: %w[sc],
          r_params: %w[n_top_genes loess_span clip_max]
        },
        {
          name: "dispersion",
          label: "Dispersion [Seurat]",
          description: "Identifies features (Highly Variable Genes, or HVG) that are outliers on a 'mean variability plot'." \
                       "<br/><b>dispersion (disp)</b>: Selects the genes with the highest dispersion values.",
          link: '[<a href="https://satijalab.org/seurat/reference/findvariablefeatures">Reference</a>]',
          handles_log: false,
          project_types: %w[sc],
          # Seurat's DISP ranks by dispersion only: the mean and dispersion cutoffs do not apply.
          r_params: %w[n_top_genes]
        },
        {
          name: "mvp",
          label: "Mean var. plot [Seurat]",
          description: "Identifies features (Highly Variable Genes, or HVG) that are outliers on a 'mean variability plot'." \
                       "<br/><b>mean.var.plot (mvp)</b>: First, uses a function to calculate average expression (mean.function) " \
                       "and dispersion (dispersion.function) for each feature. Next, divides features into 20 bins " \
                       "bins based on their average expression, and calculates z-scores for dispersion within each bin. " \
                       "The purpose of this is to identify variable features while controlling for the strong relationship " \
                       "between variability and average expression. The genes kept are those within the mean and dispersion cutoffs, " \
                       "at most the number of top genes, ranked by dispersion.",
          link: '[<a href="https://satijalab.org/seurat/reference/findvariablefeatures">Reference</a>]',
          handles_log: false,
          project_types: %w[sc],
          # Seurat's MVP always uses 20 bins: it does not pass num.bin on to CalcDispersion.
          r_params: %w[n_top_genes mean_cutoff dispersion_cutoff]
        }
      ]
    end

    def python_methods
      [
        {
          name: "hvg_seurat",
          label: "Seurat [Scanpy]",
          description: "Scanpy highly_variable_genes with flavor='seurat'. " \
                       "Normalizes by mean and dispersion of each gene across cells, " \
                       "then bins genes by mean expression and selects those with the highest " \
                       "normalized dispersion in each bin.",
          link: '[<a href="https://scanpy.readthedocs.io/en/stable/generated/scanpy.pp.highly_variable_genes.html">Reference</a>]',
          program: "python3.12 hvg.v8.py",
          py_params: %w[n_top_genes],
          cli_method: "seurat",
          output_attr: OUTPUT_MATRIX_DATASET,
          handles_log: false,
          project_types: %w[sc]
        },
        {
          name: "hvg_seurat_v3",
          label: "Seurat v3 [Scanpy]",
          description: "Scanpy highly_variable_genes with flavor='seurat_v3'. " \
                       "Uses variance-stabilizing transformation on raw count data " \
                       "to select highly variable genes: its input is a count matrix, not a normalized one.",
          link: '[<a href="https://scanpy.readthedocs.io/en/stable/generated/scanpy.pp.highly_variable_genes.html">Reference</a>]',
          program: "python3.12 hvg.v8.py",
          py_params: %w[n_top_genes],
          cli_method: "seurat_v3",
          output_attr: OUTPUT_MATRIX_DATASET,
          input_matrix: COUNTS_INPUT_MATRIX,
          handles_log: false,
          project_types: %w[sc]
        },
        {
          name: "hvg_cell_ranger",
          label: "Cell Ranger [Scanpy]",
          description: "Scanpy highly_variable_genes with flavor='cell_ranger'. " \
                       "Implements the Cell Ranger method for selecting highly variable genes " \
                       "based on normalized dispersion.",
          link: '[<a href="https://scanpy.readthedocs.io/en/stable/generated/scanpy.pp.highly_variable_genes.html">Reference</a>]',
          program: "python3.12 hvg.v8.py",
          py_params: %w[n_top_genes],
          cli_method: "cell_ranger",
          output_attr: OUTPUT_MATRIX_DATASET,
          handles_log: false,
          project_types: %w[sc]
        }
      ]
    end

    def resolve_docker_image!(version_id, docker_image_id)
      if docker_image_id.present?
        return DockerImage.find(docker_image_id)
      end

      version = Version.find_by(id: version_id)
      tag = version ? "v#{version_id}" : nil
      image = DockerImage.find_by(tag: tag) if tag.present?
      image ||= DockerImage.where(version_id: version_id).order(:id).first
      raise "No DockerImage found for version_id=#{version_id}" unless image

      image
    end

    def build_attrs(defn, step:, docker_image:, speed:)
      {
        name: defn[:name],
        label: defn[:label],
        short_label: "",
        description: defn[:description],
        link: defn[:link],
        version_id: step.version_id,
        docker_image_id: docker_image.id,
        step_id: step.id,
        speed_id: speed.id,
        nber_cores: 1,
        obsolete: false,
        attrs_json: attrs_json_for(defn).to_json,
        attr_layout_json: attr_layout_json_for(defn),
        obj_attrs_json: {
          handles_log: defn[:handles_log],
          project_types: defn[:project_types]
        }.to_json,
        command_json: command_json_for(defn).to_json,
        output_json: "{}"
      }
    end

    def param_keys_for(defn)
      Array(defn[:r_params] || defn[:py_params])
    end

    def attrs_json_for(defn)
      h = {}
      h["input_matrix"] = defn[:input_matrix] if defn[:input_matrix]
      param_keys_for(defn).each { |k| h[k] = PARAM_DEFS.fetch(k) }
      h
    end

    def attr_layout_json_for(defn)
      param_keys = param_keys_for(defn)
      return INPUT_ONLY_LAYOUT unless param_keys.any?

      layout = [
        {
          "horiz_elements" => [
            {
              "type" => "card",
              "card-header" => "Input data",
              "container_class" => "col-md-12",
              "class" => "card h-100",
              "label_class" => "col-md-6",
              "attr_list" => ["input_matrix"]
            },
            {
              "type" => "card",
              "card-header" => "Parameters",
              "container_class" => "col-md-12",
              "class" => "card h-100",
              "label_class" => "col-md-6",
              "attr_list" => param_keys
            }
          ]
        }
      ]
      JSON.pretty_generate(layout)
    end

    def command_json_for(defn)
      if defn[:r_params]
        seurat_method = SEURAT_SELECTION_METHOD.fetch(defn[:name])
        opts = [
          { "opt" => "-f", "param_key" => "input_matrix_filename" },
          { "opt" => "--input_meta", "param_key" => "input_matrix_dataset" },
          {
            "opt" => "--output_meta",
            "param_key" => "output_matrix_dataset",
            "value" => OUTPUT_MATRIX_DATASET
          },
          { "opt" => "--method", "value" => seurat_method },
          { "opt" => "-o", "param_key" => "output_dir" }
        ]
        defn[:r_params].each do |param_key|
          opts << { "opt" => R_PARAM_OPTS.fetch(param_key), "param_key" => param_key }
        end
        {
          "program" => "Rscript --vanilla hvg.v8.R",
          "opts" => opts,
          "predict_params" => %w[nber_cols nber_rows std_method_name]
        }
      else
        {
          "program" => defn[:program],
          # -o: without it hvg.v8.py prints output.json to stdout (exec.out) and writes its plots next to the input Loom
          "opts" => [
            { "opt" => "-f", "param_key" => "input_matrix_filename" },
            { "opt" => "--input_meta", "param_key" => "input_matrix_dataset" },
            { "opt" => "--method", "value" => defn[:cli_method] },
            {
              "opt" => "--output_meta",
              "param_key" => "output_matrix_dataset",
              "value" => defn[:output_attr]
            },
            { "opt" => "-o", "param_key" => "output_dir" }
          ] + Array(defn[:py_params]).map { |k| { "opt" => PY_PARAM_OPTS.fetch(k), "param_key" => k } },
          "predict_params" => %w[nber_cols nber_rows std_method_name]
        }
      end
    end

    def std_method_changed?(record, attrs)
      %i[label description link speed_id command_json attrs_json attr_layout_json obj_attrs_json obsolete].any? do |key|
        record.public_send(key).to_s != attrs[key].to_s
      end
    end
  end
end
