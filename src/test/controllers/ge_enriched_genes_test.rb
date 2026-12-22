# frozen_string_literal: true

require 'test_helper'
require 'fileutils'
require 'tmpdir'
require 'ostruct'

# Gene set details of a GE result mark the genes the GE run kept from its DE input ("Enriched in related DE"). The GE
# run writes them to tmp/<run user_id>_<de run>_<fc>_<fdr>_filtered_ids.json; the details used to look for the file
# under the viewer's DE-filter key (u<id> / g<crc>), so no gene was ever marked.
class GeEnrichedGenesTest < ActiveSupport::TestCase
  # DE text table columns: 0 _StableID, 1 Ensembl ID, ..., 5 log2 FC, ..., 7 FDR
  DE_ROWS = [
    %w[11 ENSG11 x x x 2.0 x 0.001], # up: |FC| 4 >= 2, FDR <= 0.05
    %w[12 ENSG12 x x x -1.5 x 0.01], # down: FC 1/2.8
    %w[13 ENSG13 x x x 0.5 x 0.001], # |FC| 1.4 < 2: dropped
    %w[14 ENSG14 x x x 3.0 x 0.2],   # FDR > 0.05: dropped
    %w[15 ENSG15 x x x NA x NA]      # NA: dropped
  ].freeze

  def with_project_dir
    Dir.mktmpdir('ge_enriched') do |dir|
      base = Pathname.new(dir)
      de_txt = base + 'de' + '77' + 'output.txt'
      FileUtils.mkdir_p(de_txt.dirname)
      File.write(de_txt, DE_ROWS.map { |r| r.join("\t") }.join("\n") + "\n")
      yield base, de_txt
    end
  end

  def filtered_ids(ge_run, attrs, base, de_txt)
    ProjectsController.new.send(:ge_run_filtered_gene_ids, ge_run, attrs, 77, base, de_txt)
  end

  test 'the details read the file the GE run wrote, named after the run user, not the viewer' do
    with_project_dir do |base, de_txt|
      attrs = { 'fc_cutoff' => '2', 'fdr_cutoff' => '0.05' }
      written = Basic.write_ge_filtered_ids_json!(project_dir: base, user_id: 5, input_de_run_id: 77,
                                                  fdr_cutoff: '0.05', fc_cutoff: '2', input_de: nil)
      assert_equal '5_77_2_0.05_filtered_ids.json', File.basename(written)
      # the file is the source: a value only it holds shows that it was read
      File.write(written, JSON.generate({ 'up' => [11, 99], 'down' => [12] }))

      h = filtered_ids(OpenStruct.new(user_id: 5), attrs, base, de_txt)
      assert_equal [11, 99], h['up']
      assert_equal [12], h['down']
    end
  end

  test 'without the file, the GE rule is applied to the DE table with the run cutoffs' do
    with_project_dir do |base, de_txt|
      h = filtered_ids(OpenStruct.new(user_id: 5), { 'fc_cutoff' => '2', 'fdr_cutoff' => '0.05' }, base, de_txt)
      assert_equal [11], h['up']
      assert_equal [12], h['down']

      h = filtered_ids(OpenStruct.new(user_id: 5), { 'fc_cutoff' => '1', 'fdr_cutoff' => '0.5' }, base, de_txt)
      assert_equal [11, 13, 14], h['up']
      assert_equal [12], h['down']
    end
  end

  test 'nothing is marked without cutoffs or DE table' do
    with_project_dir do |base, de_txt|
      assert_equal({}, filtered_ids(OpenStruct.new(user_id: 5), {}, base, de_txt))
      assert_equal({}, filtered_ids(OpenStruct.new(user_id: 5), { 'fc_cutoff' => '2', 'fdr_cutoff' => '0.05' },
                                    base, base + 'missing.txt'))
    end
  end

  test 'the writer keeps the same rule on the DE table' do
    with_project_dir do |base, de_txt|
      written = Basic.write_ge_filtered_ids_json!(project_dir: base, user_id: 5, input_de_run_id: 77,
                                                  fdr_cutoff: '0.05', fc_cutoff: '2', input_de: nil)
      assert File.exist?(de_txt)
      assert_equal({ 'down' => [12], 'up' => [11] }, JSON.parse(File.read(written)))
    end
  end
end
