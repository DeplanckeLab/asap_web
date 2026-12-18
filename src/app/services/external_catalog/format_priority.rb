# frozen_string_literal: true

module ExternalCatalog
  # Shared format-selection rules for catalog imports.
  module FormatPriority
    # GEO single-cell / nucleus expression matrices (first match wins per GSE).
    # Extensions are matched case-insensitively; compound suffixes listed longest-first.
    GEO_SC_EXTENSIONS = [
      ['.loom', :loom],
      ['.h5ad.gz', :h5ad],
      ['.h5ad', :h5ad],
      ['.rds.gz', :rds],
      ['.rdata.gz', :rds],
      ['.rds', :rds],
      ['.rdata', :rds],
      ['.mtx.gz', :mtx],
      ['.mtx', :mtx]
    ].freeze

    GEO_SC_PRIORITY = %i[loom h5ad rds mtx].freeze

    # GEO bulk expression matrices (first match wins per GSE).
    # HT-seq series_matrix files are SOFT metadata with an empty expression table
    # (importer SkipEntry); do not catalog them. Prefer deposited count/TPM tables,
    # then packaged archives.
    GEO_BULK_PRIORITY = %i[counts_table archive_table].freeze

    module_function

    def geo_sc_kind_for_filename(filename)
      name = filename.to_s.downcase
      GEO_SC_EXTENSIONS.each do |suffix, kind|
        return kind if name.end_with?(suffix)
      end
      nil
    end

    # Among candidate filenames, pick the best SC matrix by GEO_SC_PRIORITY.
    # Returns [filename, kind] or nil.
    def pick_geo_sc_file(filenames)
      ranked = Array(filenames).filter_map do |name|
        kind = geo_sc_kind_for_filename(name)
        next unless kind

        [GEO_SC_PRIORITY.index(kind), name, kind]
      end
      return nil if ranked.empty?

      ranked.min_by { |rank, name, _| [rank, name.to_s] }.then { |_rank, name, kind| [name, kind] }
    end

    # Role of a GEO/suppl filename for a 10x MTX triplet (:matrix, :barcodes, :features) or nil.
    def mtx_companion_role(filename)
      bare = filename.to_s.sub(/\.gz\z/i, '')
      base = File.basename(bare).downcase
      return :matrix if base.end_with?('.mtx')
      return :barcodes if base.match?(/\A(.*[\._-])?barcodes?\.(tsv|csv)\z/)
      return :features if base.match?(/\A(.*[\._-])?(features?|genes)\.(tsv|csv)\z/)

      nil
    end

    # Shared stem used to pair prefixed GEO MTX sidecars (e.g. GSM1_matrix.mtx.gz).
    def mtx_companion_stem(filename)
      bare = File.basename(filename.to_s.sub(/\.gz\z/i, ''))
      case mtx_companion_role(filename)
      when :matrix
        bare.sub(/[\._-]?matrix\.mtx\z/i, '').sub(/\.mtx\z/i, '')
      when :barcodes
        bare.sub(/[\._-]?barcodes?\.(tsv|csv)\z/i, '')
      when :features
        bare.sub(/[\._-]?(features?|genes)\.(tsv|csv)\z/i, '')
      else
        bare
      end.downcase
    end

    # Among +filenames+, find barcodes + features companions for +mtx_filename+.
    # Prefers the same stem/prefix as the matrix. Returns { barcodes:, features: } or nil.
    def find_mtx_companions(filenames, mtx_filename)
      names = Array(filenames).map(&:to_s)
      mtx = mtx_filename.to_s
      return nil if mtx.blank? || mtx_companion_role(mtx) != :matrix

      by_role = names.group_by { |n| mtx_companion_role(n) }
      barcodes = Array(by_role[:barcodes])
      features = Array(by_role[:features])
      return nil if barcodes.empty? || features.empty?

      stem = mtx_companion_stem(mtx)
      barcode = barcodes.find { |n| mtx_companion_stem(n) == stem } ||
                barcodes.find { |n| mtx_companion_stem(n).empty? } ||
                barcodes.min
      feature = features.find { |n| mtx_companion_stem(n) == stem } ||
                features.find { |n| mtx_companion_stem(n).empty? } ||
                features.min
      return nil if barcode.blank? || feature.blank?

      { barcodes: barcode, features: feature }
    end

    def geo_bulk_series_matrix?(filename)
      filename.to_s.downcase.include?('series_matrix') && filename.to_s.downcase.end_with?('.txt.gz', '.txt')
    end

    def geo_bulk_counts_table?(filename)
      name = filename.to_s.downcase
      return false if geo_bulk_series_matrix?(name)
      return false if geo_sc_kind_for_filename(name)

      name.match?(/\.(tsv|csv|txt)(\.gz)?\z/) &&
        name.match?(/count|tpm|fpkm|rpkm|expression|norm/i)
    end

    def geo_bulk_archive?(filename)
      name = filename.to_s.downcase
      name.end_with?('.tar', '.tar.gz', '.tgz', '.zip') && !name.end_with?('.fastq.tar')
    end

    def pick_geo_bulk_file(filenames)
      names = Array(filenames)

      counts = names.find { |n| geo_bulk_counts_table?(n) }
      return [counts, :counts_table] if counts

      archive = names.find { |n| geo_bulk_archive?(n) }
      return [archive, :archive_table] if archive

      nil
    end
  end
end
