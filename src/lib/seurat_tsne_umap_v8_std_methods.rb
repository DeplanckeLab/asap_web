# frozen_string_literal: true

require_relative "jackstraw_v8_std_methods"

# Updates ASAP release v8 Seurat t-SNE / UMAP StdMethods (tsne.v8.R, umap.v8.R).
module SeuratTsneUmapV8StdMethods
  VERSION_ID = 8

  NBER_PCS_EXPRESSIONS = {
    "default_expression" => JackstrawV8StdMethods::DOWNSTREAM_NBER_PCS_DEFAULT_EXPRESSION,
    "max_val_expression" => "min(#input_matrix.nber_rows|min, 200)"
  }.freeze

  NBER_PCS_ATTR = {
    "nber_pcs" => {
      "description" => JackstrawV8StdMethods::DOWNSTREAM_NBER_PCS_DESCRIPTION,
      "label" => "Number of PCs from PCA to use",
      "type" => "int",
      "min_val" => 2,
      "max_val" => 200,
      "widget" => "select",
      "not_null" => 1
    }.merge(NBER_PCS_EXPRESSIONS)
  }.freeze

  # Folded under "More parameters" in the Parameters card: almost every run keeps 2 dimensions.
  N_COMPONENTS_ATTR = {
    "n_components" => {
      "advanced" => true,
      "description" => "Number of embedding dimensions to compute.",
      "label" => "Number of dimensions",
      "type" => "int",
      "default" => 2,
      "min_val" => 2,
      "max_val" => 10,
      "widget" => "select",
      "not_null" => 1
    }
  }.freeze

  # t-SNE: Barnes-Hut (scikit-learn, Rtsne) supports at most 3 dimensions, and the FFT t-SNE asap_run uses from
  # 100,000 cells (tsne.v8.py / tsne.v8.R TSNE_FFT_MIN_CELLS) at most 2. #input_matrix.nber_cols is the cell count.
  TSNE_N_COMPONENTS_ATTR = {
    "n_components" => N_COMPONENTS_ATTR["n_components"].merge(
      "max_val" => 3,
      "max_val_expression" => "3-min(1,floor(#input_matrix.nber_cols|max/100000))"
    )
  }.freeze

  SEED_USE_ATTR = {
    "seed_use" => {
      "advanced" => true,
      "label" => "Random seed",
      "description" => "Random seed (seed.use).",
      "widget" => "textfield",
      "type" => "int",
      "default" => "42",
      "min_val" => 0
    }
  }.freeze

  DEFINITIONS = [
    {
      id: 348,
      name: "seurat",
      # Rows created before 6de7222c (5 July 2026) have the names this task used then.
      aliases: %w[seurat_tsne],
      short_label: "RunTSNE",
      label: "t-SNE [Seurat]",
      description: "t-SNE embedding with Seurat v5 RunTSNE on PCA cell embeddings.",
      link: '[<a href="https://satijalab.org/seurat/reference/runtsne">Reference</a>]',
      program: "Rscript --vanilla tsne.v8.R",
      output_meta: "/col_attrs/_tsne_\#{run_num}_\#{std_method_name}_\#{n_components}D",
      attrs: NBER_PCS_ATTR.merge(TSNE_N_COMPONENTS_ATTR).merge(SEED_USE_ATTR).merge(
        "perplexity" => {
          "label" => "Perplexity",
          "description" => "t-SNE perplexity (RunTSNE).",
          "widget" => "textfield",
          "type" => "float",
          "default" => "30",
          "min_val" => 1
        }
      ),
      param_attr_list: %w[perplexity seed_use],
      extra_opts: [
        { "opt" => "--perplexity", "param_key" => "perplexity" }
      ]
    },
    {
      id: 349,
      name: "seurat",
      aliases: %w[seurat_umap],
      short_label: "RunUMAP",
      label: "UMAP [Seurat]",
      description: "UMAP embedding with Seurat v5 RunUMAP (uwot) on PCA cell embeddings.",
      link: '[<a href="https://satijalab.org/seurat/reference/runumap">Reference</a>]',
      program: "Rscript --vanilla umap.v8.R",
      output_meta: "/col_attrs/_umap_\#{run_num}_\#{std_method_name}_\#{n_components}D",
      attrs: NBER_PCS_ATTR.merge(N_COMPONENTS_ATTR).merge(SEED_USE_ATTR).merge(
        "n_neighbors" => {
          "label" => "Number of neighbors",
          "description" => "Number of neighbors for the kNN graph (RunUMAP n.neighbors).",
          "widget" => "textfield",
          "type" => "int",
          "default" => "30",
          "min_val" => 2
        },
        "metric" => {
          "advanced" => true,
          "label" => "Distance metric",
          "description" => "Distance metric for the kNN graph (RunUMAP metric).",
          "widget" => "select",
          "default" => "cosine",
          "list" => [
            %w[Cosine cosine],
            %w[Euclidean euclidean],
            %w[Manhattan manhattan],
            %w[Pearson pearson]
          ]
        },
        "min_dist" => {
          "label" => "Minimum distance",
          "description" => "Minimum distance between points (RunUMAP min.dist).",
          "widget" => "textfield",
          "type" => "float",
          "default" => "0.3",
          "min_val" => 0,
          "max_val" => 1
        }
      ),
      param_attr_list: %w[n_neighbors metric min_dist seed_use],
      extra_opts: [
        { "opt" => "--n_neighbors", "param_key" => "n_neighbors" },
        { "opt" => "--metric", "param_key" => "metric" },
        { "opt" => "--min_dist", "param_key" => "min_dist" }
      ]
    }
  ].freeze

  class << self
    def upsert!
      summary = { updated: [], unchanged: [] }

      DEFINITIONS.each do |defn|
        record = StdMethod.find(defn[:id])
        raise "StdMethod id=#{defn[:id]} (#{defn[:short_label]}) not found" unless record
        names = [defn[:name], *defn[:aliases]]
        unless names.include?(record.name) && record.short_label == defn[:short_label]
          raise "Expected name=#{names.join(' or ')} short_label=#{defn[:short_label]}, " \
                "got name=#{record.name} short_label=#{record.short_label}"
        end

        attrs = build_attrs(defn, record: record)

        if std_method_changed?(record, attrs)
          record.update!(attrs)
          summary[:updated] << defn[:short_label]
        else
          summary[:unchanged] << defn[:short_label]
        end
      end

      summary
    end

    private

    def build_attrs(defn, record:)
      {
        label: defn[:label],
        short_label: defn[:short_label],
        description: defn[:description],
        link: defn[:link],
        attrs_json: JSON.pretty_generate(defn[:attrs]),
        attr_layout_json: attr_layout_json_for(defn),
        command_json: JSON.pretty_generate(command_json_for(defn)),
        output_json: record.output_json.presence || "{}"
      }
    end

    def attr_layout_json_for(defn)
      layout = [
        {
          "horiz_elements" => [
            {
              "type" => "card",
              "card-header" => "Input matrix",
              "container_class" => "col-md-6",
              "class" => "card h-100",
              "label_class" => "col-md-6",
              "attr_list" => %w[input_matrix nber_pcs]
            },
            {
              "type" => "card",
              "card-header" => "#{defn[:short_label]} parameters",
              "container_class" => "col-md-6",
              "class" => "card h-100",
              "label_class" => "col-md-6",
              "attr_list" => ["n_components"] + defn[:param_attr_list]
            }
          ]
        }
      ]
      JSON.pretty_generate(layout)
    end

    def command_json_for(defn)
      opts = [
        { "opt" => "-f", "param_key" => "input_matrix_filename" },
        { "opt" => "--input_meta", "param_key" => "input_matrix_dataset" },
        { "opt" => "--method", "param_key" => "std_method_short_label" },
        {
          "opt" => "--output_meta",
          "param_key" => "output_matrix_dataset",
          "value" => defn[:output_meta]
        },
        { "opt" => "-o", "param_key" => "output_dir" },
        { "opt" => "--n_dims", "param_key" => "nber_pcs" },
        { "opt" => "--n_components", "param_key" => "n_components" },
        { "opt" => "--seed_use", "param_key" => "seed_use" }
      ] + defn[:extra_opts]

      {
        "program" => defn[:program],
        "opts" => opts,
        "predict_params" => %w[nber_cols nber_rows std_method_name]
      }
    end

    def std_method_changed?(record, attrs)
      attrs.any? { |key, val| record.public_send(key).to_s != val.to_s }
    end
  end
end
