# frozen_string_literal: true

# Builds the DE text tables (de/<run>/annot_<id>/output.txt) read by the DE results tab, the Markers tab and gene
# enrichment. Moved out of ProjectsController#run_de_filter so that DeOutputTxtBuildJob builds them when a DE run
# finishes: built on the first visit of the DE tab, they kept its counts on "Refreshing" for 25 s or more.
class DeOutputTxtBuilder
  # Builds the missing or outdated tables of the given DE annots and of the completed runs' DE outputs; returns
  # Basic.de_table_rows_for_runs of those runs.
  def self.build!(project, annots, de_runs: nil)
    project_dir = Pathname.new(ENV.fetch('USER_DATA_DIR')) + project.user_id.to_s + project.key

    completed =
      if de_runs
        de_runs.select { |r| r.status_id == 3 }
      else
        Run.where(id: annots.map(&:run_id).uniq, status_id: 3).order(created_at: :desc).to_a
      end
    table_rows = Basic.de_table_rows_for_runs(completed)
    # Prefer full Annot rows from de_table_rows (include headers_json). Annot.light omits it.
    annots_union = (table_rows.filter_map { |r| r[:annot] } + annots).uniq(&:id)

    annots_union.each do |annot|
      Basic.de_hydrate_annot_headers_from_run_output_json!(annot, project_dir)
    end

    h_annots_by_loom_path = {}
    annots_to_do = annots_union.select do |annot|
      output_txt = Basic.de_annot_output_txt_path(project_dir, annot)
      Basic.de_output_txt_needs_rebuild?(output_txt, annot)
    end
    annots_to_do.each do |annot|
      h_annots_by_loom_path[annot.filepath] ||= []
      h_annots_by_loom_path[annot.filepath].push(annot)
    end

    h_ensembl_ids = {}
    h_ensembl_ids_by_loom_path = {}
    h_gene_names_by_loom_path = {}
    h_extra_vectors_by_loom_path = {}

    loom_paths = annots_to_do.map(&:filepath).uniq
    loom_paths.each do |loom_path|
      to_compute = h_annots_by_loom_path[loom_path].any? do |annot|
        output_file = Basic.de_annot_output_txt_path(project_dir, annot)
        Basic.de_output_txt_needs_rebuild?(output_file, annot)
      end

      next unless to_compute

      loom_file = project_dir + loom_path
      h_res = Basic.safe_parse_json(
        Basic.local_asap_jar_output('-T', 'ExtractMetadata', '-loom', loom_file, '-meta', '/row_attrs/Accession'), {}
      )
      if h_res['values']
        h_res['values'].each { |v| h_ensembl_ids[v] = 1 }
      end
      h_ensembl_ids_by_loom_path[loom_path] = h_res['values']

      h_res2 = Basic.safe_parse_json(
        Basic.local_asap_jar_output('-T', 'ExtractMetadata', '-loom', loom_file, '-meta', '/row_attrs/Gene'), {}
      )
      h_gene_names_by_loom_path[loom_path] = h_res2['values']
      # _StableID maps DE rows that carry stable_id; Original_Gene helps name-only fallback for older tables.
      h_extra_vectors_by_loom_path[loom_path] = Basic.de_loom_stable_and_original_vectors(loom_file)
    end

    h_genes = {}
    if annots_to_do.size > 0
      version = project.version
      h_env = Basic.safe_parse_json(version.env_json, {})
      res = Basic.sql_query2(:asap_data, h_env['asap_data_db_version'], 'genes', '', 'ensembl_id, organism_id, name, description, alt_names', "organism_id = #{project.organism_id}")
      res.select { |g| h_ensembl_ids[g.ensembl_id] }.each { |g| h_genes[g.ensembl_id] = g }
    end

    annots_to_do.select do |a|
      owner_run_id = Basic.de_attrs_de_output_matrix_match(a.name)&.first || a.run_id
      File.exist?(project_dir + 'de' + owner_run_id.to_s)
    end.each do |annot|
      loom_path = annot.filepath
      loom_file = project_dir + loom_path
      output_file = Basic.de_annot_output_txt_path(project_dir, annot)

      if File.exist?(output_file) && File.size(output_file).positive?
        next unless Basic.de_output_txt_needs_rebuild?(output_file, annot)
      end

      h_results = {}
      vals = nil
      attrs_via_h5py = false
      meta_name = annot.name.to_s
      meta_norm = meta_name.sub(/\Aattrs\//, '/attrs/')
      # v8 /attrs/ DE matrices: h5py is faster and returns the nested layout ExtractMetadata often skips.
      if meta_norm.start_with?('/attrs/')
        begin
          h_results = H5DataService.get_attrs_matrix_full_for_de_filter(loom_file.to_s, meta_norm, annot)
          vals = h_results['values']
          attrs_via_h5py = true
          Basic.de_ensure_annot_headers_json!(annot, Basic.de_usable_column_names(h_results['column_names']))
        rescue => e
          Rails.logger.error(
            "[DeOutputTxtBuilder] attrs_matrix_h5py_failed project_id=#{project.id} run_id=#{annot.run_id} annot_id=#{annot.id} " \
            "loom=#{loom_file} meta=#{annot.name} error=#{e.class}: #{e.message}"
          )
        end
      end

      unless vals.is_a?(Array) && vals[0].is_a?(Array)
        h_results = Basic.safe_parse_json(Basic.local_asap_jar_output('-T', 'ExtractMetadata', '--scientific', '-prec', '5', '-loom', loom_file, '-meta', annot.name).force_encoding(Encoding::ISO_8859_1).encode(Encoding::UTF_8), {})
        vals = h_results['values']
        attrs_via_h5py = false
        unless vals.is_a?(Array) && vals[0].is_a?(Array)
          if meta_norm.start_with?('/attrs/') && !attrs_via_h5py
            begin
              h_results = H5DataService.get_attrs_matrix_full_for_de_filter(loom_file.to_s, meta_norm, annot)
              vals = h_results['values']
              attrs_via_h5py = true
            rescue => e
              Rails.logger.error(
                "[DeOutputTxtBuilder] attrs_matrix_h5py_retry_failed project_id=#{project.id} run_id=#{annot.run_id} annot_id=#{annot.id} " \
                "loom=#{loom_file} meta=#{annot.name} error=#{e.class}: #{e.message}"
              )
            end
          end
        end
      end
      json_nr = h_results['nber_rows'].to_i
      json_nc = h_results['nber_cols'].to_i
      vals, de_orient_note = Basic.de_attrs_values_to_column_major(vals, json_nr, json_nc, annot)
      n_cols = vals.is_a?(Array) ? vals.size : 0
      headers_override = Basic.de_usable_column_names(h_results['column_names'])
      pack = Basic.de_metric_source_indices_for_extract_metadata(annot, n_cols, headers_override: headers_override)
      identity_idxs = Basic.de_identity_column_indices_for_extract_metadata(annot, n_cols, headers_override: headers_override)
      metric_idxs = pack[:indices]
      extra_metric_idxs = pack[:extra_indices] || []
      sort_col = pack[:sort_idx]

      ensembl_ids = h_ensembl_ids_by_loom_path[loom_path]
      gene_names = h_gene_names_by_loom_path[loom_path]
      extra_vectors = h_extra_vectors_by_loom_path[loom_path] || {}
      ensembl_to_idx = Basic.de_index_lookup_from_vector(ensembl_ids)
      gene_to_idx = Basic.de_unique_gene_name_lookup(gene_names, extra_vectors[:original_genes])
      stable_to_idx = Basic.de_stable_id_lookup_from_vector(extra_vectors[:stable_ids])
      loom_n = if ensembl_ids.is_a?(Array) && gene_names.is_a?(Array)
                 [ensembl_ids.size, gene_names.size].min
               elsif ensembl_ids.is_a?(Array)
                 ensembl_ids.size
               elsif gene_names.is_a?(Array)
                 gene_names.size
               else
                 0
               end

      sample_preview = nil
      FileUtils.mkdir_p(output_file.dirname)
      # Written aside, then renamed: the DE tab or the job building the same table never reads a partial file
      tmp_output = Pathname.new("#{output_file}.tmp#{SecureRandom.hex(6)}")
      File.open(tmp_output, 'w') do |f|
        if vals.is_a?(Array) && vals[sort_col].is_a?(Array) && vals[sort_col].size.positive?
          sort_series = vals[sort_col]
          n_matrix = sort_series.size
          n_use = if Basic.de_identity_columns_present?(identity_idxs)
                    n_matrix
                  elsif loom_n.positive? && n_matrix > loom_n
                    loom_n
                  else
                    n_matrix
                  end
          body = (0...n_use).to_a
            .select { |e| sort_series[e] }
            .sort { |a, b| sort_series[a].to_f <=> sort_series[b].to_f }
            .filter_map { |i|
              Basic.de_output_txt_line_for_matrix_row(
                i, vals, metric_idxs, identity_idxs,
                ensembl_ids, gene_names, h_genes,
                ensembl_to_idx, gene_to_idx, loom_n,
                extra_metric_idxs: extra_metric_idxs,
                stable_to_idx: stable_to_idx
              )
            }.join("\n")
          body = "#{body}\n" if body.present?
          f.write(body)
          sample_preview = body.lines.first&.chomp&.slice(0, 240)
        end
      end
      if Basic.de_identity_columns_present?(identity_idxs)
        File.write(Basic.de_output_txt_layout_path(output_file).to_s, "#{Basic::DE_OUTPUT_TXT_LAYOUT_IDENTITY}\n")
      end
      File.rename(tmp_output, output_file)

      Rails.logger.info(
        "[DeOutputTxtBuilder] wrote_de_output_txt project_id=#{project.id} run_id=#{annot.run_id} annot_id=#{annot.id} " \
        "attrs_h5py=#{attrs_via_h5py} orient=#{de_orient_note} n_cols=#{n_cols} metric_idxs=#{metric_idxs.inspect} extra_metric_idxs=#{extra_metric_idxs.inspect} sort_col=#{sort_col} " \
        "sample_line=#{sample_preview.inspect}"
      )
    ensure
      FileUtils.rm_f(tmp_output) if tmp_output
    end

    table_rows
  end
end
