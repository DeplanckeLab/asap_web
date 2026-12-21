require "test_helper"
require "minitest/mock"
require "tmpdir"

# Power-law resource predictions fitted in Ruby (RunResourcePrediction), the benchmark points (PredBenchmarks) and the
# availability of a method for an input (Basic.method_availability).
class RunResourcePredictionTest < ActiveSupport::TestCase
  P = RunResourcePrediction

  def law(cells, genes, a: 2.0, b: 0.9, c: 0.3)
    a * (cells**b) * (genes**c)
  end

  test "fit recovers the exponents of a power law in cells and genes" do
    pts = [1_000, 5_000, 20_000, 100_000].product([10_000, 30_000]).map do |cells, genes|
      { nber_cols: cells, nber_rows: genes, y: law(cells, genes) }
    end
    m = P.fit(pts)
    assert_in_delta 0.9, m["log_nber_cols"], 1e-9
    assert_in_delta 0.3, m["log_nber_rows"], 1e-9
    assert_in_delta Math.log(2.0), m["intercept"], 1e-9
    assert_equal 100_000, m["max_nber_cols"]
    v, ex = P.evaluate(m, nber_rows: 20_000, nber_cols: 150_000)
    assert_in_delta law(150_000, 20_000), v, v * 1e-9
    refute ex, "1.5x the largest input is within the data"
    _v, ex = P.evaluate(m, nber_rows: 20_000, nber_cols: 250_000)
    assert ex, "2.5x the largest input is an extrapolation"
  end

  test "one gene count: cells only; fewer than 3 points or a single size: no model" do
    pts = [1_000, 10_000, 100_000].map { |c| { nber_cols: c, nber_rows: 30_000, y: 5.0 * c**0.5 } }
    m = P.fit(pts)
    assert_in_delta 0.5, m["log_nber_cols"], 1e-9
    assert_equal 0.0, m["log_nber_rows"]
    assert_nil P.fit(pts.first(2))
    assert_nil P.fit([1, 2, 3].map { |i| { nber_cols: 500, nber_rows: 30_000, y: i } })
    assert_nil P.fit(pts.map { |p| p.merge(y: 0) }), "non-positive values are not usable"
  end

  test "a negative exponent from noisy runs is set to 0" do
    pts = [[1_000, 50.0], [10_000, 40.0], [100_000, 30.0]].map { |c, y| { nber_cols: c, nber_rows: 30_000, y: y } }
    m = P.fit(pts)
    assert_equal 0.0, m["log_nber_cols"]
    assert_in_delta Math.exp(pts.sum { |p| Math.log(p[:y]) } / 3), Math.exp(m["intercept"]), 1e-9
  end

  test "write_models!, predict and limits" do
    Dir.mktmpdir do |dir|
      Basic.stub(:prediction_models_path_for_r, dir) do
        runs = [5_000, 50_000, 500_000].map do |c|
          { :id => 1, :t => 0.01 * c, :m => 200.0 * c, "nber_cols" => c, "nber_rows" => 30_000 }
        end
        stats = [{ std_method_id: 7, runs: runs }, { std_method_id: 8, runs: runs.first(1) }]
        summary = P.write_models!(8, stats)
        assert_equal 2, summary[:written]
        assert File.exist?(File.join(dir, "8", "model_7.t.json"))
        refute File.exist?(File.join(dir, "8", "model_8.t.json"))

        pred = P.predict(7, version_id: 8, nber_rows: 30_000, nber_cols: 1_000_000)
        assert_in_delta 10_000, pred.time_s, 1
        assert_in_delta 200_000_000, pred.ram_kb, 100
        refute pred.extrapolated?
        assert_nil P.predict(8, version_id: 8, nber_rows: 30_000, nber_cols: 1_000)

        msgs = P.limit_messages(pred)
        assert_equal 1, msgs.size
        assert_match(/Predicted RAM \(about 191 GB\) exceeds 100 GB/, msgs.first)

        far = P.predict(7, version_id: 8, nber_rows: 30_000, nber_cols: 2_000_000)
        assert far.ram_extrapolated
        assert_equal 1, P.limit_messages(far).size
        assert_empty P.limit_messages(far, tested_at_scale: true), "a guess beyond the data does not refuse a tested method"

        # a model that can no longer be fitted is removed, with the old R model of the same measure
        File.write(File.join(dir, "8", "model_7.m.rds"), "old")
        File.write(File.join(dir, "8", "model_9.m.rds"), "other method")
        summary = P.write_models!(8, [{ std_method_id: 7, runs: runs.first(2) }])
        assert_equal({ written: 0, removed: 2 }, summary)
        refute File.exist?(File.join(dir, "8", "model_7.t.json"))
        refute File.exist?(File.join(dir, "8", "model_7.m.rds"))
        assert File.exist?(File.join(dir, "8", "model_9.m.rds")), "methods not in the run stats are left alone"
        assert_nil P.predict(7, version_id: 8, nber_rows: 30_000, nber_cols: 1_000)
      end
    end
  end

  test "benchmark points: ok status only, matched by step and method name or alias" do
    data = { "cpus" => 16, "points" => [
      { "step" => "tsne", "method" => "seurat", "aliases" => ["seurat_tsne"], "nber_cols" => 5000, "nber_rows" => 30000, "t" => 12.5, "m_kb" => 900_000, "status" => "ok" },
      { "step" => "tsne", "method" => "seurat", "nber_cols" => 1_000_000, "nber_rows" => 30000, "t" => nil, "m_kb" => nil, "status" => "timeout" },
      { "step" => "umap", "method" => "seurat", "nber_cols" => 5000, "nber_rows" => 30000, "t" => 9.0, "status" => "ok" },
      { "step" => "umap", "method" => "seurat", "variant" => "other_input", "nber_cols" => 5000, "nber_rows" => 30000, "t" => 99.0, "status" => "ok" }
    ] }
    PredBenchmarks.stub(:data, data) do
      assert_equal 1, PredBenchmarks.points_for("tsne", "seurat").size
      assert_equal 1, PredBenchmarks.points_for("tsne", "seurat_tsne").size
      assert_empty PredBenchmarks.points_for("tsne", "scanpy")
      assert_equal 1, PredBenchmarks.points_for("umap", "seurat").size
      assert_empty PredBenchmarks.points_for(nil, "seurat")
    end
  end

  test "benchmark points: matched by the command when the method name is not the harness's" do
    pt = ->(step, method, match) { { "step" => step, "method" => method, "match" => match, "nber_cols" => 5000, "nber_rows" => 30000, "t" => 2.0, "m_kb" => 1_000, "status" => "ok" } }
    data = { "cpus" => 16, "points" => [
      pt.call("cell_filtering", "filter_cols", { "program" => "filter.v8.py", "filter_mode" => "FilterCols" }),
      pt.call("module_score", "seurat", { "program" => "ASAP.jar", "mode" => "ModuleScore" }),
      pt.call("scaling", "seurat", { "program" => "scaling.v8.R" }),
      pt.call("hvg", "vst", {})
    ] }
    # prod: cell filtering is "qc_plots", its Step or StdMethod holds the program and -T in opts
    qc_plots = { "program" => "python3 /srv/filter.v8.py", "opts" => [{ "opt" => "-T", "value" => "FilterCols" }, { "opt" => "-o", "param_key" => "output_dir" }] }
    PredBenchmarks.stub(:data, data) do
      assert_equal 1, PredBenchmarks.points_for("cell_filtering", "qc_plots", command: qc_plots).size
      assert_empty PredBenchmarks.points_for("cell_filtering", "qc_plots"), "no command: names only"
      rows = qc_plots.merge("opts" => [{ "opt" => "-T", "value" => "FilterRows" }])
      assert_empty PredBenchmarks.points_for("cell_filtering", "qc_plots", command: rows), "another -T mode"
      assert_empty PredBenchmarks.points_for("gene_filtering", "qc_plots", command: qc_plots), "another step"
      assert_empty PredBenchmarks.points_for("cell_filtering", "x", command: { "program" => "python3 /srv/old_filter.v8.py", "opts" => qc_plots["opts"] }),
                   "the program must be the script itself"
      jar = { "program" => "java -jar /srv/ASAP.jar -T ModuleScore" }
      assert_equal 1, PredBenchmarks.points_for("module_score", "ms", command: jar).size, "-T in the program string"
      assert_equal 1, PredBenchmarks.points_for("scaling", "seurat_v2", command: { "program" => "Rscript --vanilla scaling.v8.R" }).size
      assert_empty PredBenchmarks.points_for("scaling", "scanpy", command: { "program" => "python3.12 scaling.v8.py" })
      assert_empty PredBenchmarks.points_for("hvg", "other", command: { "program" => "Rscript hvg.v8.R" }), "an empty match never matches"
      assert_equal 1, PredBenchmarks.points_for("hvg", "vst", command: { "program" => "Rscript hvg.v8.R" }).size
      refute PredBenchmarks.command_match?({ "program" => "filter.v8.py", "unknown" => "x" }, qc_plots), "unknown condition"
    end
  end

  # ---- Basic.method_availability ------------------------------------------------------------------------------

  FakeMethod = Struct.new(:id, :name, :label, :obj_attrs_json, :step_id, keyword_init: true)
  FakeProject = Struct.new(:version_id, :nber_rows, keyword_init: true)

  def pred(t: 600, m: 4_000_000, t_ex: false, m_ex: false)
    P::Prediction.new(time_s: t, ram_kb: m, time_extrapolated: t_ex, ram_extrapolated: m_ex)
  end

  def availability(method, cols, prediction, tested: false)
    project = FakeProject.new(version_id: 8, nber_rows: 30_000)
    Basic.stub(:std_method_step, nil) do
      Basic.stub(:std_method_large_dataset_ok?, tested) do
        Basic.method_availability(method, project: project, nber_cols: cols, prediction: prediction)
      end
    end
  end

  test "small input: open unless the prediction breaks a limit" do
    m = FakeMethod.new(id: 1, name: "module_score", label: "Module score")
    assert availability(m, 50_000, nil)[:open]
    assert availability(m, 50_000, pred)[:open]
    r = availability(m, 50_000, pred(m: 130_000_000))
    refute r[:open]
    assert_equal :limits, r[:kind]
    assert_match(/about 124 GB of RAM \(limit 100 GB\)/, r[:reason])
    r = availability(m, 50_000, pred(t: 3 * 86_400))
    assert_match(/about 3.0 days \(limit 2 days\)/, r[:reason])
  end

  test "large input: tested methods open, untested ones only when their model covers the size" do
    m = FakeMethod.new(id: 1, name: "seurat_rc", label: "RC")
    assert availability(m, 900_000, pred, tested: true)[:open]
    assert availability(m, 900_000, pred(m_ex: true, m: 200_000_000), tested: true)[:open],
           "a tested method is not refused on a guess beyond the data"
    r = availability(m, 900_000, nil)
    refute r[:open]
    assert_equal :size, r[:kind]
    r = availability(m, 900_000, pred(t_ex: true))
    assert_equal :size, r[:kind], "a prediction beyond the data does not open an untested method"
    assert availability(m, 900_000, pred)[:open], "covered by its model and within the limits"
    r = availability(m, 900_000, pred(m: 150_000_000))
    assert_equal :limits, r[:kind]
  end

  test "methods closed for other reasons stay closed above the threshold" do
    m = FakeMethod.new(id: 1, name: "deseq2", label: "DESeq2")
    r = availability(m, 300_000, pred)
    refute r[:open]
    assert_equal :size, r[:kind]
    assert_match(/loads the whole matrix/, r[:reason])
    assert availability(m, 50_000, pred)[:open]
  end

  # ---- payload of the form's prediction (ProjectsController#upd_pred) -----------------------------------------

  def upd_pred_payload(pred, availability)
    controller = ProjectsController.new
    rendered = nil
    h_results = { "predicted_time" => pred.time_s || "NA", "predicted_ram" => pred.ram_kb || "NA" }
    controller.stub(:render, ->(**kw) { rendered = kw[:json] }) do
      controller.send(:render_upd_pred_payload, h_results, { "0" => "0s", "NA" => "?" },
                      { "NA" => "Not enough benchmarked data yet to make this prediction." }, pred, availability)
    end
    rendered
  end

  test "upd_pred payload: rough estimates marked, refusals from the availability" do
    open = { open: true, kind: nil, reason: nil, messages: [] }
    j = upd_pred_payload(pred(t: 7200, m: 4_000_000), open)
    refute j[:prevent_submit]
    refute_match(/≈/, j[:ram_display])
    assert_equal "", j[:ram_title]
    assert_equal 4_000_000, j[:predicted_ram]

    j = upd_pred_payload(pred(t: 7200, m: 4_000_000, m_ex: true), open)
    assert_match(/\A≈ /, j[:ram_display])
    assert_match(/rough estimate/, j[:ram_title])
    refute_match(/≈/, j[:time_display])

    closed = { open: false, kind: :limits, reason: "x", messages: ["Predicted RAM (about 124 GB) exceeds 100 GB"] }
    j = upd_pred_payload(pred(m: 130_000_000), closed)
    assert j[:prevent_submit]
    assert_equal closed[:messages], j[:prevent_messages]
    assert_equal "danger", j[:ram_severity]

    j = upd_pred_payload(P::Prediction.new(time_s: 60, ram_kb: nil), open)
    assert_equal "?", j[:ram_display]
    assert_nil j[:predicted_ram]
  end
end
