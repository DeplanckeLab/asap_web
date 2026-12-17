require "test_helper"
require "minitest/mock"
require "tmpdir"

# The cell filtering QC file (parsing/compressed_zip_annot.json) is built once from five ExtractMetadata calls and
# reused while it is newer than parsing/output.loom.
class CellFilteringQcCacheTest < ActiveSupport::TestCase
  METAS = {
    "/col_attrs/_Depth" => [70_000, 1_500_000, 12],
    "/col_attrs/_Detected_Genes" => [3_000, 65_535, 5],
    "/col_attrs/_Mitochondrial_Content" => [12.3, 0.0, 99.9],
    "/col_attrs/_Ribosomal_Content" => [40.0, 2.5, 7.1],
    "/col_attrs/_Protein_Coding_Content" => [80.0, 91.2, 100.0]
  }.freeze

  setup do
    @dir = Dir.mktmpdir("cf_qc")
    @loom = Pathname.new(@dir) + "output.loom"
    @qc = Pathname.new(@dir) + "compressed_zip_annot.json"
    File.write(@loom, "x")
    @controller = ProjectsController.new
    @controller.instance_variable_set(:@h_float, { "mito" => 1, "ribo" => 1, "protein_coding" => 1 })
    @calls = 0
  end

  teardown { FileUtils.remove_entry(@dir) }

  def fake_capture(fail_meta: nil)
    lambda do |*cmd|
      @calls += 1
      meta = cmd[cmd.index("-meta") + 1]
      ok = meta != fail_meta
      status = Struct.new(:ok) { def success? = ok }.new(ok)
      [ok ? { "values" => METAS.fetch(meta) }.to_json : "", ok ? "" : "boom", status]
    end
  end

  def decode(h, key)
    entry = h.fetch(key)
    raw = Zlib::Inflate.inflate(Base64.strict_decode64(entry["values"]))
    raw.unpack(entry["bytes"] == 4 ? "V*" : "v*")
  end

  test "builds the file once, 32 bits only for metrics above 65,535, percentages x10, and reuses it" do
    json = Open3.stub(:capture3, fake_capture) { @controller.send(:cell_filtering_qc_json, @loom, @qc) }
    assert_equal 5, @calls
    h = JSON.parse(json)
    assert_equal 2, h["format"]
    assert_equal [70_000, 1_500_000, 12], decode(h, "depth"), "depth above 65,535 must not wrap"
    assert_equal [3_000, 65_535, 5], decode(h, "detected_genes")
    assert_equal 2, h["detected_genes"]["bytes"]
    assert_equal [123, 0, 999], decode(h, "mito")
    assert_equal 4, h["depth"]["bytes"]
    assert_equal 2, h["mito"]["bytes"]
    assert File.exist?(@qc)
    assert_equal json, File.read(@qc)

    again = Open3.stub(:capture3, fake_capture) { @controller.send(:cell_filtering_qc_json, @loom, @qc) }
    assert_equal 5, @calls, "a valid cache file must not be rebuilt"
    assert_equal json, again
  end

  test "rebuilds when parsing/output.loom is newer or the file has the old format" do
    Open3.stub(:capture3, fake_capture) { @controller.send(:cell_filtering_qc_json, @loom, @qc) }
    File.utime(Time.now + 60, Time.now + 60, @loom)
    Open3.stub(:capture3, fake_capture) { @controller.send(:cell_filtering_qc_json, @loom, @qc) }
    assert_equal 10, @calls

    File.write(@qc, { "depth" => { "values" => "abc" } }.to_json)
    File.utime(Time.now + 120, Time.now + 120, @qc)
    Open3.stub(:capture3, fake_capture) { @controller.send(:cell_filtering_qc_json, @loom, @qc) }
    assert_equal 15, @calls
    assert JSON.parse(File.read(@qc))["format"] == 2
  end

  test "a failed metric is shown but not cached, so the next visit retries" do
    json = Open3.stub(:capture3, fake_capture(fail_meta: "/col_attrs/_Ribosomal_Content")) do
      @controller.send(:cell_filtering_qc_json, @loom, @qc)
    end
    h = JSON.parse(json)
    assert_equal %w[depth detected_genes mito protein_coding format].sort, h.keys.sort
    refute File.exist?(@qc)
    assert_empty Dir.children(@dir).grep(/\.tmp/)
  end

  test "stored discarded indices are read from attrs or the write_in_file JSON" do
    step = Step.new(name: "cell_filtering", multiple_runs: false)
    @controller.instance_variable_set(:@step, step)
    project_dir = Pathname.new(@dir)
    run = Run.new(attrs_json: { "discarded_cols" => { "discarded_cols" => ["3", 5] }.to_json }.to_json)
    assert_equal [3, 5], @controller.send(:cell_filtering_stored_discarded_indices, run, project_dir)

    FileUtils.mkdir_p(project_dir + "cell_filtering")
    File.write(project_dir + "cell_filtering" + "discarded_cols.json", { "discarded_cols" => [7, 8] }.to_json)
    run = Run.new(attrs_json: { "discarded_cols" => "0123abcdef" }.to_json)
    assert_equal [7, 8], @controller.send(:cell_filtering_stored_discarded_indices, run, project_dir)

    run = Run.new(attrs_json: { "manually_discarded_cols" => { "manually_discarded_cols" => [1] }.to_json }.to_json)
    assert_equal [1], @controller.send(:cell_filtering_stored_discarded_indices, run, project_dir)
    assert_equal [], @controller.send(:cell_filtering_stored_discarded_indices, Run.new(attrs_json: "{}"), project_dir)
  end
end
