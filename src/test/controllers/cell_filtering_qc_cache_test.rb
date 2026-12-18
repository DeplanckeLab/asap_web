require "test_helper"
require "minitest/mock"
require "tmpdir"

# The cell filtering QC file (parsing/compressed_zip_annot.json) is built from one ExtractMetadata call per metric and
# reused while it is newer than parsing/output.loom; a metric that fails is retried, and kept out until it is read.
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

  # fail_meta fails fail_times times (nil: always), then succeeds; @metas_called lists every metric extracted.
  def fake_capture(fail_meta: nil, fail_times: nil)
    @metas_called ||= []
    failures = 0
    lambda do |*cmd|
      @calls += 1
      meta = cmd[cmd.index("-meta") + 1]
      @metas_called << meta
      ok = true
      if meta == fail_meta && (fail_times.nil? || failures < fail_times)
        failures += 1
        ok = false
      end
      status = Struct.new(:ok) { def success? = ok; def exitstatus = ok ? 0 : 1 }.new(ok)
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

  test "a metric failing once in the parallel calls is retried on its own and the file is complete" do
    json = Open3.stub(:capture3, fake_capture(fail_meta: "/col_attrs/_Depth", fail_times: 1)) do
      @controller.send(:cell_filtering_qc_json, @loom, @qc)
    end
    assert_equal 6, @calls, "5 parallel calls and 1 retry"
    assert_equal [70_000, 1_500_000, 12], decode(JSON.parse(json), "depth")
    assert_equal json, File.read(@qc)
  end

  test "a metric still failing is left out, the others are kept, and only it is extracted at the next visit" do
    failing = fake_capture(fail_meta: "/col_attrs/_Ribosomal_Content")
    json = Open3.stub(:capture3, failing) { @controller.send(:cell_filtering_qc_json, @loom, @qc) }
    h = JSON.parse(json)
    assert_equal %w[depth detected_genes format mito protein_coding], h.keys.sort
    assert_equal 6, @calls
    assert_equal json, File.read(@qc), "the metrics read are cached"
    assert json.start_with?('{"format":2')
    assert_empty Dir.children(@dir).grep(/\.tmp/)

    @metas_called = []
    json2 = Open3.stub(:capture3, fake_capture) { @controller.send(:cell_filtering_qc_json, @loom, @qc) }
    assert_equal ["/col_attrs/_Ribosomal_Content"], @metas_called
    assert_equal [400, 25, 71], decode(JSON.parse(json2), "ribo")
    assert_equal %w[depth ribo mito detected_genes protein_coding], JSON.parse(File.read(@qc)).keys - ["format"]

    @metas_called = []
    Open3.stub(:capture3, fake_capture) { @controller.send(:cell_filtering_qc_json, @loom, @qc) }
    assert_empty @metas_called, "a complete file is not rebuilt"
  end

  test "nothing read: no file and nil" do
    always = lambda do |*_cmd|
      @calls += 1
      ["", "boom", Struct.new(:x) { def success? = false; def exitstatus = 1 }.new(0)]
    end
    assert_nil Open3.stub(:capture3, always) { @controller.send(:cell_filtering_qc_json, @loom, @qc) }
    assert_equal 10, @calls
    refute File.exist?(@qc)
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
