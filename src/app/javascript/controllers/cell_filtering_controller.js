import { Controller } from "@hotwired/stimulus"
import { applyCspNonce } from "lib/csp_nonce"

// Points drawn per plot trace; the filter and counts use every cell.
const MAX_PLOT_POINTS = 50000
const CUTOFF_DEBOUNCE_MS = 250
const LITTLE_ENDIAN = new Uint8Array(new Uint16Array([1]).buffer)[0] === 1

export default class extends Controller {
  static values = {
    hData: Object,
    hFloat: Object,
    listP: Array,
    nberCells: Number,
    readOnly: Boolean,
    discardedCols: Array,
    parsingRunId: Number,
    outputAttrName: String,
    outputFilename: String
  }

  static targets = ["result", "filtered", "plot", "matrixDatasetSelect", "matrixDatasetHidden", "inputMatrixHidden", "submitButton", "submitSpinner"]

  isFilterEnabled(disableBtn) {
    return disableBtn && disableBtn.classList.contains("bg-white") && disableBtn.classList.contains("text-red-700");
  }

  connect() {
    this.isRecomputing = false;
    this.lastDiscardedCount = 0;
    this.toggleSubmitSpinner(false);
    this._cancelled = false;

    // AJAX panel loaders may insert this controller before nearby scripts run.
    // Kick script loading once, then wait for QC data + pako + Plotly together.
    this._loadNearbyScripts();
    this._ensureDependenciesAndInitialize();

    this.boundResizePlot = this.resizePlot.bind(this);
    window.addEventListener("resize", this.boundResizePlot);
  }

  disconnect() {
    this._cancelled = true;
    clearTimeout(this._cutoffTimer);
    if (this.boundResizePlot) {
      window.removeEventListener("resize", this.boundResizePlot);
    }
  }

  _collectNearbyScripts() {
    const scripts = [];
    const seen = new Set();

    const addScript = (script) => {
      if (!script || seen.has(script)) return;
      seen.add(script);
      scripts.push(script);
    };

    this.element.querySelectorAll("script").forEach(addScript);

    let parent = this.element.parentElement;
    if (parent) {
      parent.querySelectorAll("script").forEach((script) => {
        // Scripts that precede this controller in document order.
        if (this.element.compareDocumentPosition(script) & Node.DOCUMENT_POSITION_PRECEDING) {
          addScript(script);
        }
      });
    }

    let prevSibling = this.element.previousElementSibling;
    while (prevSibling) {
      if (prevSibling.tagName === "SCRIPT") addScript(prevSibling);
      prevSibling = prevSibling.previousElementSibling;
    }

    return scripts;
  }

  _loadNearbyScripts() {
    this._collectNearbyScripts().forEach((script) => {
      try {
        if (script.src) {
          const src = script.src;
          if (src.includes("plotly") && typeof Plotly !== "undefined") return;
          if (src.includes("pako") && typeof pako !== "undefined") return;
          if (document.querySelector(`script[data-cell-filtering-loaded-src="${src}"]`)) return;

          const newScript = applyCspNonce(document.createElement("script"));
          newScript.src = src;
          newScript.setAttribute("data-cell-filtering-loaded-src", src);
          document.head.appendChild(newScript);
        } else if (typeof window.cellFilteringData === "undefined" || !window.cellFilteringData || !window.cellFilteringData.hData) {
          const newScript = applyCspNonce(document.createElement("script"));
          newScript.textContent = script.textContent;
          document.head.appendChild(newScript);
          document.head.removeChild(newScript);
        }
      } catch (e) {
        console.error("cell-filtering: failed to load nearby script", e);
      }
    });
  }

  _dependenciesReady() {
    const hasData = typeof window.cellFilteringData !== "undefined" &&
      window.cellFilteringData &&
      window.cellFilteringData.hData &&
      Object.keys(window.cellFilteringData.hData).length > 0;
    const hasPako = typeof pako !== "undefined";
    const hasPlotly = typeof Plotly !== "undefined";
    return { hasData, hasPako, hasPlotly, ready: hasData && hasPako && hasPlotly };
  }

  _ensureDependenciesAndInitialize(attempt = 0) {
    if (this._cancelled) return;

    const status = this._dependenciesReady();
    if (status.ready) {
      this.initialize();
      return;
    }

    if (attempt === 0 || attempt % 10 === 0) {
      console.log("cell-filtering: waiting for dependencies", status, `attempt ${attempt + 1}`);
    }

    if (attempt >= 100) {
      console.error("cell-filtering: dependencies not ready after waiting", status);
      this.updateCounts(0, 0);
      if (!status.hasData) this.showPlotMessage("The QC values could not be read for this dataset. Reload the page to try again.");
      return;
    }

    // Retry loading nearby scripts a few times in case AJAX injects them late.
    if (attempt > 0 && attempt < 20 && attempt % 5 === 0) {
      this._loadNearbyScripts();
    }

    setTimeout(() => this._ensureDependenciesAndInitialize(attempt + 1), 100);
  }
  
  initialize() {
    this.updateInputMatrixPayload()

    // Get data from window object (set by script tag in the view)
    if (typeof window.cellFilteringData === 'undefined' || !window.cellFilteringData || !window.cellFilteringData.hData) {
      console.error("cell-filtering: window.cellFilteringData not found");
      this.updateCounts(0, 0);
      return;
    }
    const d = window.cellFilteringData;
    if (!this.loadData(d.hData, d.hFloat, d.listP, d.nberCells)) return;

    // Read-only mode for results pages: use persisted discarded cells from run attrs
    // and render plots without relying on editable form fields.
    if (this.readOnlyValue) {
      const n = this.nCells();
      const discarded = new Uint8Array(n);
      let count = 0;
      (Array.isArray(this.discardedColsValue) ? this.discardedColsValue : []).forEach((idx) => {
        const i = parseInt(idx, 10);
        if (i >= 0 && i < n && !discarded[i]) { discarded[i] = 1; count++; }
      });
      this.discarded = discarded;
      this.discardedCount = count;
      this.updateCounts(Math.max(0, this.nber_cells - count), count);
      this.plot(1);
      return;
    }

    // Editable form mode (changeCutoff draws the selected plot)
    this.changeCutoff(false);
  }

  initializeWithData(hData, hFloat, listP, nberCells) {
    if (!this.loadData(hData, hFloat, listP, nberCells)) return;
    this.changeCutoff(false);
  }

  loadData(hData, hFloat, listP, nberCells) {
    const metricKeys = Object.keys(hData || {}).filter((k) => hData[k] && typeof hData[k] === 'object');
    if (metricKeys.length === 0) {
      console.error("cell-filtering: no QC data available");
      this.updateCounts(0, 0);
      this.showPlotMessage("The QC values could not be read for this dataset. Reload the page to try again.");
      return false;
    }
    this.h_data = hData;
    this.h_float = hFloat || {};
    this.list_p = listP || [];
    this.nber_cells = nberCells || 0;
    this.discarded = new Uint8Array(0);
    this.discardedCount = 0;
    this._depthOrder = null;
    this._shuffledOrder = null;
    this.decompressData(metricKeys);
    return true;
  }

  // Cells in the QC data: the length of any metric that was read (the server leaves out a metric it could not read).
  nCells() {
    const entry = Object.values(this.h_data || {}).find((e) => e && e.values && typeof e.values !== 'string');
    return entry ? entry.values.length : (this.nber_cells || 0);
  }

  // Each metric arrives as base64 of deflated little-endian unsigned ints: 2 bytes (older files, and percentages
  // stored x10) or 4 bytes (counts, "bytes": 4). Decoded once into typed arrays.
  decompressData(metricKeys) {
    const h_float = this.h_float || {};
    metricKeys.forEach((k) => {
      const entry = this.h_data[k];
      if (!entry || entry.values === undefined || entry.values === null) return;
      try {
        if (typeof entry.values === 'string') {
          const bytes = entry.bytes === 4 ? 4 : 2;
          entry.values = this.decodeValues(this.uncompress(entry.values), bytes, h_float[k] == 1);
        } else if (!Array.isArray(entry.values) && !ArrayBuffer.isView(entry.values)) {
          console.warn("cell-filtering: unknown values type for", k, typeof entry.values);
        }
      } catch (e) {
        console.error("cell-filtering: error decoding", k, e);
      }
    });
  }

  uncompress(base64data) {
    try {
      if (typeof pako === 'undefined') {
        console.error("pako library is not loaded. Please include pako.min.js");
        return new Uint8Array(0);
      }
      if (!base64data || typeof base64data !== 'string') {
        console.error("Invalid base64data:", typeof base64data);
        return new Uint8Array(0);
      }
      let cleanBase64 = base64data.trim();
      if ((cleanBase64.startsWith('"') && cleanBase64.endsWith('"')) ||
          (cleanBase64.startsWith("'") && cleanBase64.endsWith("'"))) {
        cleanBase64 = cleanBase64.slice(1, -1);
      }
      cleanBase64 = cleanBase64.replace(/\s/g, '');
      if (!/^[A-Za-z0-9+/=]*$/.test(cleanBase64)) {
        console.error("Invalid base64 characters in string");
        return new Uint8Array(0);
      }
      const bin = atob(cleanBase64);
      const len = bin.length;
      const compressed = new Uint8Array(len);
      for (let i = 0; i < len; i++) compressed[i] = bin.charCodeAt(i);
      return pako.inflate(compressed);
    } catch (e) {
      console.error("Error in uncompress:", e, "length:", base64data ? base64data.length : 0);
      return new Uint8Array(0);
    }
  }

  decodeValues(u8, bytes, isFloat) {
    const n = Math.floor(u8.length / bytes);
    let raw;
    if (LITTLE_ENDIAN) {
      const buf = (u8.byteOffset % bytes === 0) ? u8 : u8.slice();
      raw = bytes === 4 ? new Uint32Array(buf.buffer, buf.byteOffset, n) : new Uint16Array(buf.buffer, buf.byteOffset, n);
    } else {
      const dv = new DataView(u8.buffer, u8.byteOffset, u8.length);
      raw = bytes === 4 ? new Uint32Array(n) : new Uint16Array(n);
      for (let i = 0; i < n; i++) raw[i] = bytes === 4 ? dv.getUint32(i * 4, true) : dv.getUint16(i * 2, true);
    }
    if (!isFloat) return raw;
    const out = new Float64Array(n);
    for (let i = 0; i < n; i++) out[i] = raw[i] / 10;
    return out;
  }

  changeCutoff(update_manually_discarded) {
    this.beginRecompute();
    try {
      const n = this.nCells();
      if (n === 0) {
        console.error("changeCutoff: Data not available");
        this.updateCounts(0, 0);
        return;
      }

      const discarded = new Uint8Array(n);

      // Metadata composition (single or multi-annot set operations)
      const list_manually_discarded = [];
      this.getMetadataDiscardedIndices().forEach((idx) => {
        const i = Number(idx);
        if (Number.isInteger(i) && i >= 0 && i < n && !discarded[i]) {
          discarded[i] = 1;
          list_manually_discarded.push(i);
        }
      });
      list_manually_discarded.sort((a, b) => a - b);

      // QC thresholds: "lower" discards cells at or below the value, "greater" at or above it.
      const missingMetrics = [];
      (this.list_p || []).forEach((p) => {
        if (p.type !== 'lower' && p.type !== 'greater') return;
        if (!this.isFilterEnabled(document.getElementById('disable-btn-' + p.name))) return;
        const metric = this.h_data[p.name];
        if (!metric || !metric.values) { missingMetrics.push(p.label || p.name); return; }
        const input = document.getElementById(p.name + '_value');
        const threshold = parseFloat(input ? input.value : '');
        if (Number.isNaN(threshold)) return;
        const values = metric.values;
        const len = Math.min(values.length, n);
        if (p.type === 'lower') {
          for (let j = 0; j < len; j++) if (values[j] <= threshold) discarded[j] = 1;
        } else {
          for (let j = 0; j < len; j++) if (values[j] >= threshold) discarded[j] = 1;
        }
      });

      this.missingThresholdMetrics = missingMetrics;
      const list_discarded = [];
      for (let i = 0; i < n; i++) if (discarded[i]) list_discarded.push(i);
      this.discarded = discarded;
      this.discardedCount = list_discarded.length;
      const kept_count = this.nber_cells - list_discarded.length;

      // Update hidden fields
      const discardedColsInput = document.getElementById('attrs_discarded_cols');
      if (discardedColsInput) {
        discardedColsInput.value = JSON.stringify({ discarded_cols: list_discarded });
      }
      const manuallyDiscardedInput = document.getElementById('attrs_manually_discarded_cols');
      if (manuallyDiscardedInput) {
        manuallyDiscardedInput.value = JSON.stringify({ manually_discarded_cols: list_manually_discarded });
      }
      const nberManuallyDiscardedInput = document.getElementById('attrs_nber_manually_discarded_cols');
      if (nberManuallyDiscardedInput) {
        nberManuallyDiscardedInput.value = list_manually_discarded.length;
      }

      this.updateCounts(kept_count, list_discarded.length);

      const plotSelect = document.getElementById('sel_plot');
      this.plot(plotSelect ? (parseInt(plotSelect.value) || 1) : 1);
    } finally {
      this.endRecompute();
    }
  }

  updateCounts(kept, discarded) {
    this.lastDiscardedCount = discarded;
    if (this.hasResultTarget) {
      this.resultTarget.innerHTML = `${kept.toLocaleString()}`;
    }
    if (this.hasFilteredTarget) {
      this.filteredTarget.innerHTML = `${discarded.toLocaleString()}`;
    }
    if (this.hasSubmitButtonTarget) {
      if (this.isRecomputing) {
        this.setSubmitButtonState(true, "Recomputing...", "Recomputing filters...");
      } else {
        this.applySubmitAvailability();
      }
    }
  }

  setSubmitButtonState(disabled, titleText = "") {
    if (!this.hasSubmitButtonTarget) return;
    this.submitButtonTarget.disabled = disabled;
    this.submitButtonTarget.classList.toggle("opacity-50", disabled);
    this.submitButtonTarget.classList.toggle("cursor-not-allowed", disabled);
    this.submitButtonTarget.classList.toggle("cursor-pointer", !disabled);
    this.submitButtonTarget.title = titleText;
  }

  toggleSubmitSpinner(show) {
    if (!this.hasSubmitSpinnerTarget) return;
    this.submitSpinnerTarget.classList.toggle("hidden", !show);
  }

  beginRecompute() {
    this.isRecomputing = true;
    this.toggleSubmitSpinner(true);
    this.setSubmitButtonState(true, "Recomputing filters...");
  }

  endRecompute() {
    this.isRecomputing = false;
    this.toggleSubmitSpinner(false);
    this.applySubmitAvailability();
  }

  applySubmitAvailability() {
    if (!this.hasSubmitButtonTarget) return;
    const missing = this.missingThresholdMetrics || [];
    if (missing.length > 0) {
      this.setSubmitButtonState(true, `The QC values of ${missing.join(', ')} could not be read: reload the page to try again.`);
      return;
    }
    const disabled = this.lastDiscardedCount <= 0;
    this.setSubmitButtonState(disabled, disabled ? "At least one discarded cell is required." : "");
  }

  // Plots draw at most MAX_PLOT_POINTS points per trace (Plotly slows down past that); the filter itself and the
  // counts always use every cell.
  isDiscarded(i) {
    return this.discarded && this.discarded[i] === 1;
  }

  depthOrder() {
    if (!this._depthOrder) {
      const vals = this.h_data.depth.values;
      const order = new Uint32Array(vals.length);
      for (let i = 0; i < order.length; i++) order[i] = i;
      order.sort((a, b) => vals[b] - vals[a]);
      this._depthOrder = order;
    }
    return this._depthOrder;
  }

  // A fixed pseudo-random order of the cells (seeded), so the cells drawn stay the same between redraws.
  shuffledOrder() {
    if (!this._shuffledOrder) {
      const n = this.nCells();
      const order = new Uint32Array(n);
      for (let i = 0; i < n; i++) order[i] = i;
      let seed = 42;
      const rand = () => {
        seed = (seed + 0x6D2B79F5) | 0;
        let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
      };
      for (let i = n - 1; i > 0; i--) {
        const j = Math.floor(rand() * (i + 1));
        const tmp = order[i]; order[i] = order[j]; order[j] = tmp;
      }
      this._shuffledOrder = order;
    }
    return this._shuffledOrder;
  }

  // Indices of the cells of a group ('all', 'kept', 'discarded'): all of them up to MAX_PLOT_POINTS, else a random
  // subset of that size.
  groupIndices(group) {
    const n = this.nCells();
    const want = group === 'all' ? () => true : (group === 'kept' ? (i) => !this.isDiscarded(i) : (i) => this.isDiscarded(i));
    const size = group === 'all' ? n : (group === 'kept' ? n - this.discardedCount : this.discardedCount);
    const out = [];
    if (size <= MAX_PLOT_POINTS) {
      for (let i = 0; i < n; i++) if (want(i)) out.push(i);
    } else {
      const order = this.shuffledOrder();
      for (let k = 0; k < n && out.length < MAX_PLOT_POINTS; k++) if (want(order[k])) out.push(order[k]);
    }
    return { idx: out, sampled: size > MAX_PLOT_POINTS };
  }

  // Ranks (0-based) for the ordered-depth curve: all of them, or about MAX_PLOT_POINTS spaced evenly on the log axis.
  depthRanks(n) {
    const ranks = [];
    if (n <= MAX_PLOT_POINTS) {
      for (let r = 0; r < n; r++) ranks.push(r);
      return ranks;
    }
    const ratio = Math.pow(n, 1 / (MAX_PLOT_POINTS - 1));
    let x = 1;
    let last = -1;
    for (let k = 0; k < MAX_PLOT_POINTS; k++) {
      const r = Math.min(n - 1, Math.round(x) - 1);
      if (r > last) { ranks.push(r); last = r; }
      x *= ratio;
    }
    if (last !== n - 1) ranks.push(n - 1);
    return ranks;
  }

  sampledTitle(title, sampled) {
    if (!sampled) return title;
    return `${title}<br><sub>At most ${MAX_PLOT_POINTS.toLocaleString()} random cells drawn per group, of ${this.nCells().toLocaleString()}</sub>`;
  }

  violinTraces(metric) {
    const vals = this.h_data[metric] && this.h_data[metric].values;
    if (!vals) return { traces: [], sampled: false };
    const groups = [['all', 'All', 'blue'], ['kept', 'Kept', 'red'], ['discarded', 'Discarded', '#CCCCCC']];
    let sampled = false;
    const traces = groups.map(([group, name, color]) => {
      const g = this.groupIndices(group);
      sampled = sampled || g.sampled;
      return { y: g.idx.map((i) => vals[i]), name, marker: { color }, type: 'violin' };
    });
    return { traces, sampled };
  }

  scatterTraces(xMetric, yMetric) {
    const xv = this.h_data[xMetric] && this.h_data[xMetric].values;
    const yv = this.h_data[yMetric] && this.h_data[yMetric].values;
    if (!xv || !yv) return { traces: [], sampled: false };
    let sampled = false;
    const traces = [['kept', 'Kept', 'red'], ['discarded', 'Discarded', '#CCCCCC']].map(([group, name, color]) => {
      const g = this.groupIndices(group);
      sampled = sampled || g.sampled;
      return { x: g.idx.map((i) => xv[i]), y: g.idx.map((i) => yv[i]), name, marker: { color }, mode: 'markers', type: 'scattergl' };
    });
    return { traces, sampled };
  }

  plot(plot_i) {
    if (typeof Plotly === 'undefined') {
      console.error("Plotly is not loaded");
      return;
    }
    if (!this.h_data) return;

    let traces = [];
    let layout = {};
    const violin = (metric, title) => {
      const r = this.violinTraces(metric);
      traces = r.traces;
      layout = { title: this.sampledTitle(title, r.sampled), yaxis: { zeroline: false }, hovermode: "closest" };
    };
    const scatter = (xMetric, yMetric, title, xTitle, yTitle) => {
      const r = this.scatterTraces(xMetric, yMetric);
      traces = r.traces;
      layout = { title: this.sampledTitle(title, r.sampled), xaxis: { title: xTitle }, yaxis: { title: yTitle }, hovermode: "closest" };
    };

    if (plot_i == 1 && this.h_data.depth && this.h_data.depth.values) {
      const vals = this.h_data.depth.values;
      const order = this.depthOrder();
      const ranks = this.depthRanks(vals.length);
      traces.push({
        x: ranks.map((r) => r + 1),
        y: ranks.map((r) => vals[order[r]]),
        marker: { color: ranks.map((r) => (this.isDiscarded(order[r]) ? '#CCCCCC' : 'red')) },
        legendgroup: 'group',
        mode: 'lines+markers',
        type: 'scattergl'
      });
      const title = ranks.length < vals.length
        ? `Ordered depth by cell<br><sub>${ranks.length.toLocaleString()} of ${vals.length.toLocaleString()} cells drawn, evenly spaced on the log axis</sub>`
        : 'Ordered depth by cell';
      layout = {
        title,
        xaxis: { title: 'Cell barcodes', type: 'log' },
        yaxis: { title: 'UMI counts', type: 'log' },
        hovermode: "closest"
      };
    } else if (plot_i == 2) {
      violin('detected_genes', 'Detected genes');
    } else if (plot_i == 3) {
      violin('depth', 'Depth');
    } else if (plot_i == 4) {
      violin('protein_coding', 'Percent protein-coding genes');
    } else if (plot_i == 5) {
      violin('mito', 'Percent mitochondrial genes');
    } else if (plot_i == 6) {
      violin('ribo', 'Percent ribosomal genes');
    } else if (plot_i == 7) {
      scatter('depth', 'mito', 'Depth vs. Percent mitochondrial genes', 'Depth', 'Percent mitochondrial genes');
    } else if (plot_i == 8) {
      scatter('depth', 'detected_genes', 'Depth vs Detected genes', 'Depth', 'Detected genes');
    }

    if (traces.length === 0) {
      this.showPlotMessage("These QC values could not be read for this dataset. Reload the page to try again.");
      return;
    }
    if (traces.length > 0) {
      const plotEl = document.getElementById("cell_filtering_plotly_plot");
      if (plotEl && plotEl.dataset.messageShown) { plotEl.innerHTML = ""; delete plotEl.dataset.messageShown; }
      const plotHeight = plotEl ? Math.max(plotEl.clientHeight, 320) : 400;

      layout.autosize = true;
      layout.width = null;
      layout.height = plotHeight;

      Plotly.newPlot("cell_filtering_plotly_plot", traces, layout, {
        modeBarButtonsToRemove: ['sendDataToCloud'],
        displaylogo: false,
        responsive: true
      });
    }
  }

  showPlotMessage(text) {
    const plotEl = document.getElementById("cell_filtering_plotly_plot");
    if (!plotEl) return;
    if (typeof Plotly !== 'undefined' && plotEl.data) Plotly.purge(plotEl);
    plotEl.innerHTML = "";
    const p = document.createElement("p");
    p.className = "p-4 text-sm text-gray-600";
    p.textContent = text;
    plotEl.appendChild(p);
    plotEl.dataset.messageShown = "1";
  }

  resizePlot() {
    const plotEl = document.getElementById("cell_filtering_plotly_plot");
    if (plotEl && typeof Plotly !== "undefined" && plotEl.data) {
      Plotly.Plots.resize(plotEl);
    }
  }

  // Action methods for event handlers
  // Typing fires on every key: recompute once the user pauses. The submit button stays disabled meanwhile, so the
  // hidden discarded-cell fields are never stale when the form is sent.
  filterInputChange() {
    this.beginRecompute();
    clearTimeout(this._cutoffTimer);
    this._cutoffTimer = setTimeout(() => {
      this._cutoffTimer = null;
      if (!this._cancelled) this.changeCutoff(false);
    }, CUTOFF_DEBOUNCE_MS);
  }

  disableButtonClick(event) {
    const name = event.currentTarget.id.split("-")[2];
    const btn = event.currentTarget;
    const input = document.getElementById(name + "_value");
    const saved = document.getElementById(name + "_saved");
    const row = document.getElementById('param_row_' + name);
    
    // Validate required elements
    if (!input) {
      console.error("disableButtonClick: Input element not found for", name);
      return;
    }
    if (!saved) {
      console.error("disableButtonClick: Saved element not found for", name);
      return;
    }
    
    // Check if button is currently enabled (has red styling and not disabled state)
    const isEnabled = btn.classList.contains("text-red-700") && !btn.classList.contains("bg-red-50");
    
    if (isEnabled) {
      // Disable the filter - keep button visually active in plain red
      btn.classList.remove("text-red-700", "border-red-300", "hover:bg-red-50", "hover:border-red-400", "bg-white");
      btn.classList.add("text-white", "bg-red-600", "border-red-600", "hover:bg-red-700");
      btn.innerHTML = "Disabled";
      saved.value = input.value;
      input.value = '';
      input.disabled = true;
      input.classList.add("bg-gray-100", "cursor-not-allowed", "opacity-60");
      input.classList.remove("focus:ring-blue-500", "focus:border-blue-500");
      // Also dim the row
      if (row) {
        row.classList.add("opacity-60");
      }
    } else {
      // Enable the filter - restore to enabled state
      btn.classList.remove("text-white", "bg-red-600", "border-red-600", "hover:bg-red-700");
      btn.classList.add("text-red-700", "border-red-300", "hover:bg-red-50", "hover:border-red-400", "bg-white");
      btn.innerHTML = "Disable";
      input.value = saved.value;
      input.disabled = false;
      input.classList.remove("bg-gray-100", "cursor-not-allowed", "opacity-60");
      input.classList.add("focus:ring-blue-500", "focus:border-blue-500");
      // Restore row opacity
      if (row) {
        row.classList.remove("opacity-60");
      }
    }
    this.changeCutoff(false);
  }

  resetFilters() {
    const disableButtons = this.element.querySelectorAll(".disabled-btn");
    disableButtons.forEach((btn) => {
      const parts = btn.id.split("-");
      const name = parts[2];
      if (!name) return;
      const input = document.getElementById(`${name}_value`);
      const saved = document.getElementById(`${name}_saved`);
      const row = document.getElementById(`param_row_${name}`);
      if (!input || !saved) return;

      btn.classList.remove("text-red-700", "border-red-300", "hover:bg-red-50", "hover:border-red-400", "bg-white");
      btn.classList.add("text-white", "bg-red-600", "border-red-600", "hover:bg-red-700");
      btn.innerHTML = "Disabled";
      input.value = "";
      input.disabled = true;
      input.classList.add("bg-gray-100", "cursor-not-allowed", "opacity-60");
      input.classList.remove("focus:ring-blue-500", "focus:border-blue-500");
      if (row) row.classList.add("opacity-60");
    });

    const metadataController = this.metadataController();
    if (metadataController && typeof metadataController.reset === "function") {
      metadataController.reset();
    } else {
      const manualSelection = document.getElementById("attrs_manual_selection");
      if (manualSelection) manualSelection.value = "";
      const discardedMetadata = document.getElementById("attrs_discarded_metadata_json");
      if (discardedMetadata) discardedMetadata.value = "{}";
    }

    this.changeCutoff(false);
  }

  metadataController() {
    const metadataElement = this.element.querySelector('[data-controller~="cell-filtering-metadata"]');
    if (!metadataElement || !this.application) return null;
    return this.application.getControllerForElementAndIdentifier(metadataElement, "cell-filtering-metadata");
  }

  getMetadataDiscardedIndices() {
    const metadataController = this.metadataController();
    if (metadataController && typeof metadataController.getDiscardedIndices === "function") {
      const indices = metadataController.getDiscardedIndices();
      return Array.isArray(indices) ? indices : [];
    }
    return [];
  }

  plotSelectChange(event) {
    const plot_i = parseInt(event.currentTarget.value);
    this.plot(plot_i);
  }

  matrixDatasetChange() {
    this.updateInputMatrixPayload()
  }

  updateInputMatrixPayload() {
    if (!this.hasInputMatrixHiddenTarget || !this.hasMatrixDatasetSelectTarget || !this.hasParsingRunIdValue) {
      return
    }

    const datasetPath = this.matrixDatasetSelectTarget.value || "/matrix"
    if (this.hasMatrixDatasetHiddenTarget) {
      this.matrixDatasetHiddenTarget.value = datasetPath
    }
    const payload = [{
      run_id: this.parsingRunIdValue,
      output_attr_name: this.outputAttrNameValue || "output_matrix",
      output_filename: this.outputFilenameValue || "parsing/output.loom",
      output_dataset: datasetPath
    }]

    this.inputMatrixHiddenTarget.value = JSON.stringify(payload)
  }
}

