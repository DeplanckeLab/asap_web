import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = [
    "method", "threshold", "nDoublets", "doubletRate",
    "thresholdField", "nDoubletsField", "doubletRateField",
    "statsPanel", "paramsPanel", "histogramPlot", "scatterPlot", "sortedPlot",
    "spinner", "error"
  ]
  static values = {
    filterUrl: String,
    canFilter: Boolean,
    scores: Array,
    initialThreshold: Number,
    initialMethod: String,
    initialNDoublets: Number,
    initialNSinglets: Number,
    initialDoubletRate: Number,
    initialParamNDoublets: String,
    initialParamDoubletRate: String,
    initialParamThreshold: String,
    runId: Number
  }

  connect() {
    this.syncMethodFields()
    // A Number value whose attribute is absent reads as 0, which drew every cell as a doublet ("Threshold used 0.0000")
    const stored = this.hasInitialThresholdValue ? this.validThreshold(this.initialThresholdValue) : null
    this.currentThreshold = stored ?? this.thresholdFromCount(this.hasInitialNDoubletsValue ? this.initialNDoubletsValue : null)
    // Show the latest stored calling results. Do not auto-re-run adjust calling
    // on page load (that used empty form fields and could fail for top_n/top_pct).
    this.renderAll(this.currentThreshold, this.initialPayload())
    this.schedulePlotResize()

    this.boundResizePlots = () => this.schedulePlotResize()
    window.addEventListener("resize", this.boundResizePlots)
    this.resizeObserver = new ResizeObserver(() => {
      this.schedulePlotResize()
    })
    this.resizeObserver.observe(this.element)
  }

  initialPayload() {
    const parameters = {}
    if (this.hasInitialParamNDoubletsValue && this.initialParamNDoubletsValue !== "") {
      parameters.n_doublets = this.initialParamNDoubletsValue
    }
    if (this.hasInitialParamDoubletRateValue && this.initialParamDoubletRateValue !== "") {
      parameters.doublet_rate = this.initialParamDoubletRateValue
    }
    if (this.hasInitialParamThresholdValue && this.initialParamThresholdValue !== "") {
      parameters.threshold = this.initialParamThresholdValue
    }

    const doubletCall = {
      method: this.initialMethodValue || "auto",
      threshold_used: this.currentThreshold
    }
    if (this.hasInitialNDoubletsValue) doubletCall.n_doublets_called = this.initialNDoubletsValue
    if (this.hasInitialNSingletsValue) doubletCall.n_singlets_called = this.initialNSingletsValue
    if (this.hasInitialDoubletRateValue) doubletCall.doublet_rate = this.initialDoubletRateValue

    return { doublet_call: doubletCall, parameters }
  }

  disconnect() {
    if (this.boundResizePlots) {
      window.removeEventListener("resize", this.boundResizePlots)
    }
    if (this.resizeObserver) {
      this.resizeObserver.disconnect()
    }
    if (this.resizeFrame) {
      cancelAnimationFrame(this.resizeFrame)
    }
  }

  resizePlots() {
    if (!window.Plotly) return
    const plotTargets = [
      this.hasHistogramPlotTarget ? this.histogramPlotTarget : null,
      this.hasScatterPlotTarget ? this.scatterPlotTarget : null,
      this.hasSortedPlotTarget ? this.sortedPlotTarget : null
    ]
    plotTargets.forEach((el) => {
      if (el?.data) window.Plotly.Plots.resize(el)
    })
  }

  methodChanged() {
    this.syncMethodFields()
  }

  syncMethodFields() {
    const method = this.methodTarget.value
    this.thresholdFieldTarget.classList.toggle("hidden", method !== "threshold")
    this.nDoubletsFieldTarget.classList.toggle("hidden", method !== "top_n")
    this.doubletRateFieldTarget.classList.toggle("hidden", method !== "top_pct")
  }

  applyFilter() {
    if (!this.canFilterValue) return

    this.syncMethodFields()
    if (this.hasErrorTarget) this.errorTarget.classList.add("hidden")

    const method = this.methodTarget.value
    if (method === "threshold" && !String(this.thresholdTarget.value || "").trim()) {
      this.showFilterError("Threshold is required when method is threshold.")
      return
    }
    if (method === "top_n" && !String(this.nDoubletsTarget.value || "").trim()) {
      this.showFilterError("Number of doublets is required when method is top_n.")
      return
    }
    if (method === "top_pct" && !String(this.doubletRateTarget.value || "").trim()) {
      this.showFilterError("Doublet rate is required when method is top_pct.")
      return
    }

    if (this.hasSpinnerTarget) this.spinnerTarget.classList.remove("hidden")

    const csrfToken = document.querySelector('meta[name="csrf-token"]')?.getAttribute("content")
    const formData = new FormData()
    formData.append("filter[method]", method)
    formData.append("filter[run_id]", this.runIdValue)
    if (method === "threshold") {
      formData.append("filter[threshold]", this.thresholdTarget.value)
    } else if (method === "top_n") {
      formData.append("filter[n_doublets]", this.nDoubletsTarget.value)
    } else if (method === "top_pct") {
      formData.append("filter[doublet_rate]", this.doubletRateTarget.value)
    }

    fetch(this.filterUrlValue, {
      method: "POST",
      headers: {
        "X-CSRF-Token": csrfToken,
        "Accept": "application/json"
      },
      body: formData,
      credentials: "same-origin"
    })
      .then((response) => {
        if (!response.ok) {
          return response.json().then((payload) => {
            throw new Error(payload.error || `HTTP ${response.status}`)
          })
        }
        return response.json()
      })
      .then((payload) => {
        this.currentThreshold = this.validThreshold(payload?.doublet_call?.threshold_used)
        this.renderAll(this.currentThreshold, payload)
      })
      .catch((error) => {
        console.error("[DoubletCallingController]", error)
        this.showFilterError(error.message || "Doublet calling filter failed.")
      })
      .finally(() => {
        if (this.hasSpinnerTarget) this.spinnerTarget.classList.add("hidden")
      })
  }

  showFilterError(message) {
    if (!this.hasErrorTarget) return
    this.errorTarget.textContent = message
    this.errorTarget.classList.remove("hidden")
  }

  renderAll(threshold, payload) {
    const block = payload?.doublet_call || {}
    const scores = this.scoresValue || []
    const t = this.validThreshold(threshold)
    let nDoublets = block.n_doublets_called
    let nSinglets = block.n_singlets_called
    let rate = block.doublet_rate

    if (scores.length && Number.isFinite(t)) {
      if (nDoublets === undefined || nDoublets === null) {
        nDoublets = scores.filter((s) => s >= t).length
      }
      if (nSinglets === undefined || nSinglets === null) {
        nSinglets = scores.length - nDoublets
      }
      if (rate === undefined || rate === null) {
        rate = scores.length ? nDoublets / scores.length : null
      }
    }

    this.updateStatsPanel(block, nDoublets, nSinglets, rate, t)
    this.updateCallingParamsPanel(block, payload)
    if (Number.isFinite(t)) {
      this.renderHistogram(t)
      this.renderScatter(t)
      this.renderSortedScores(t)
    }
  }

  updateStatsPanel(block, nDoublets, nSinglets, rate, threshold) {
    if (!this.hasStatsPanelTarget) return

    this.statsPanelTarget.innerHTML = `
      <div class="inline-flex items-center gap-1.5 px-2.5 py-1 bg-red-50 border border-red-200 rounded-lg">
        <span class="text-xs font-medium text-red-900">Doublets: <span class="font-bold">${this.formatNum(nDoublets)}</span></span>
      </div>
      <div class="inline-flex items-center gap-1.5 px-2.5 py-1 bg-green-50 border border-green-200 rounded-lg">
        <span class="text-xs font-medium text-green-900">Singlets: <span class="font-bold">${this.formatNum(nSinglets)}</span></span>
      </div>
      <div class="inline-flex items-center gap-1.5 px-2.5 py-1 bg-gray-50 border border-gray-200 rounded-lg">
        <span class="text-xs font-medium text-gray-900">Doublet rate: <span class="font-bold">${this.formatRate(rate)}</span></span>
      </div>
      <div class="inline-flex items-center gap-1.5 px-2.5 py-1 bg-indigo-50 border border-indigo-200 rounded-lg">
        <span class="text-xs font-medium text-indigo-900">Threshold: <span class="font-bold">${this.formatThreshold(threshold)}</span></span>
      </div>
    `
  }

  updateCallingParamsPanel(block, payload) {
    if (!this.hasParamsPanelTarget) return

    const params = payload?.parameters || {}
    const method = block.method || params.method || this.methodTarget?.value || "-"
    const thresholdUsed = block.threshold_used
    const rows = [
      `<div><div class="font-medium text-gray-700">Calling method</div><div class="text-gray-900 mt-0.5">${this.escapeHtml(method)}</div></div>`
    ]

    if (thresholdUsed !== undefined && thresholdUsed !== null && thresholdUsed !== "") {
      rows.push(
        `<div><div class="font-medium text-gray-700">Threshold used</div><div class="text-gray-900 mt-0.5">${this.formatThreshold(thresholdUsed)}</div></div>`
      )
    }
    if (params.threshold !== undefined && params.threshold !== null && params.threshold !== "") {
      rows.push(
        `<div><div class="font-medium text-gray-700">Threshold</div><div class="text-gray-900 mt-0.5">${this.escapeHtml(params.threshold)}</div></div>`
      )
    }
    if (params.n_doublets !== undefined && params.n_doublets !== null && params.n_doublets !== "") {
      rows.push(
        `<div><div class="font-medium text-gray-700">Number of doublets</div><div class="text-gray-900 mt-0.5">${this.formatNum(params.n_doublets)}</div></div>`
      )
    }
    if (params.doublet_rate !== undefined && params.doublet_rate !== null && params.doublet_rate !== "") {
      rows.push(
        `<div><div class="font-medium text-gray-700">Doublet rate</div><div class="text-gray-900 mt-0.5">${this.formatRate(params.doublet_rate)}</div></div>`
      )
    }

    this.paramsPanelTarget.innerHTML = rows.join("")
  }

  escapeHtml(value) {
    return String(value)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
  }

  splitScores(threshold) {
    const scores = this.scoresValue || []
    const t = Number(threshold)
    const singlets = []
    const doublets = []
    scores.forEach((s) => {
      if (Number.isFinite(t) && s >= t) doublets.push(s)
      else singlets.push(s)
    })
    return { singlets, doublets }
  }

  plotlyConfig() {
    return {
      responsive: true,
      displayModeBar: false
    }
  }

  downloadSvg(event) {
    if (!window.Plotly) return
    const plotKey = event.params.plot
    const plotEl = this.plotElementFor(plotKey)
    if (!plotEl?.data) return

    const filenames = {
      histogram: "doublet-score-distribution",
      scatter: "doublet-per-cell-scores",
      sorted: "doublet-sorted-scores"
    }

    Plotly.downloadImage(plotEl, {
      format: "svg",
      filename: filenames[plotKey] || "doublet-plot",
      height: plotEl.clientHeight || 300,
      width: plotEl.clientWidth || 600
    })
  }

  plotElementFor(plotKey) {
    if (plotKey === "histogram" && this.hasHistogramPlotTarget) return this.histogramPlotTarget
    if (plotKey === "scatter" && this.hasScatterPlotTarget) return this.scatterPlotTarget
    if (plotKey === "sorted" && this.hasSortedPlotTarget) return this.sortedPlotTarget
    return null
  }

  // Titles and export controls are HTML above each chart. No Plotly modebar.
  // Legend sits under the axes.
  plotLayout(overrides = {}) {
    return {
      autosize: true,
      title: false,
      margin: { t: 12, r: 12, b: 56, l: 48 },
      legend: {
        orientation: "h",
        yanchor: "top",
        y: -0.28,
        x: 0,
        xanchor: "left",
        font: { size: 11 }
      },
      ...overrides
    }
  }

  renderHistogram(threshold) {
    if (!this.hasHistogramPlotTarget || !window.Plotly) return
    const { singlets, doublets } = this.splitScores(threshold)
    if (!singlets.length && !doublets.length) return

    const traces = [
      {
        x: singlets,
        type: "histogram",
        name: "Singlet",
        marker: { color: "#16a34a" },
        opacity: 0.85,
        histnorm: "count"
      },
      {
        x: doublets,
        type: "histogram",
        name: "Doublet",
        marker: { color: "#dc2626" },
        opacity: 0.85,
        histnorm: "count"
      }
    ]

    const layout = this.plotLayout({
      xaxis: { title: "Doublet score" },
      yaxis: { title: "Cells" },
      barmode: "stack",
      margin: { t: 12, r: 12, b: 72, l: 48 },
      shapes: this.thresholdLineV(threshold)
    })

    Plotly.react(this.histogramPlotTarget, traces, layout, this.plotlyConfig())
    this.schedulePlotResize()
  }

  renderScatter(threshold) {
    if (!this.hasScatterPlotTarget || !window.Plotly) return
    const scores = this.scoresValue || []
    const t = Number(threshold)
    if (!scores.length || !Number.isFinite(t)) return

    const singletX = []
    const singletY = []
    const doubletX = []
    const doubletY = []
    scores.forEach((s, i) => {
      if (s >= t) {
        doubletX.push(i)
        doubletY.push(s)
      } else {
        singletX.push(i)
        singletY.push(s)
      }
    })

    const traces = [
      {
        x: singletX,
        y: singletY,
        mode: "markers",
        type: "scatter",
        name: "Singlet",
        marker: { color: "#16a34a", size: 4, opacity: 0.6 }
      },
      {
        x: doubletX,
        y: doubletY,
        mode: "markers",
        type: "scatter",
        name: "Doublet",
        marker: { color: "#dc2626", size: 4, opacity: 0.7 }
      }
    ]

    const layout = this.plotLayout({
      xaxis: { title: "Cell index" },
      yaxis: { title: "Doublet score" },
      margin: { t: 12, r: 12, b: 72, l: 48 },
      shapes: this.thresholdLineH(threshold)
    })

    Plotly.react(this.scatterPlotTarget, traces, layout, this.plotlyConfig())
    this.schedulePlotResize()
  }

  renderSortedScores(threshold) {
    if (!this.hasSortedPlotTarget || !window.Plotly) return
    const scores = [...(this.scoresValue || [])].sort((a, b) => a - b)
    const t = Number(threshold)
    if (!scores.length || !Number.isFinite(t)) return

    const singletX = []
    const singletY = []
    const doubletX = []
    const doubletY = []
    scores.forEach((s, i) => {
      const x = i + 1
      if (s >= t) {
        doubletX.push(x)
        doubletY.push(s)
      } else {
        singletX.push(x)
        singletY.push(s)
      }
    })

    const traces = [
      {
        x: singletX,
        y: singletY,
        mode: "markers",
        type: "scatter",
        name: "Singlet",
        marker: { color: "#16a34a", size: 5, opacity: 0.8 }
      },
      {
        x: doubletX,
        y: doubletY,
        mode: "markers",
        type: "scatter",
        name: "Doublet",
        marker: { color: "#dc2626", size: 5, opacity: 0.8 }
      }
    ]

    const layout = this.plotLayout({
      xaxis: { title: "Rank (low to high score)" },
      yaxis: { title: "Doublet score" },
      margin: { t: 12, r: 12, b: 72, l: 48 },
      shapes: this.thresholdLineH(threshold)
    })

    Plotly.react(this.sortedPlotTarget, traces, layout, this.plotlyConfig())
    this.schedulePlotResize()
  }

  schedulePlotResize() {
    if (this.resizeFrame) cancelAnimationFrame(this.resizeFrame)
    this.resizeFrame = requestAnimationFrame(() => this.resizePlots())
  }

  thresholdLineV(threshold) {
    const t = Number(threshold)
    if (!Number.isFinite(t)) return []
    return [{
      type: "line",
      x0: t,
      x1: t,
      y0: 0,
      y1: 1,
      yref: "paper",
      line: { color: "#ea580c", width: 2, dash: "dash" }
    }]
  }

  thresholdLineH(threshold) {
    const t = Number(threshold)
    if (!Number.isFinite(t)) return []
    return [{
      type: "line",
      x0: 0,
      x1: 1,
      xref: "paper",
      y0: t,
      y1: t,
      line: { color: "#ea580c", width: 2, dash: "dash" }
    }]
  }

  // Lowest score among the n highest (the cells a top-n calling keeps), for runs that stored no threshold
  thresholdFromCount(n) {
    const scores = (this.scoresValue || []).map(Number).filter(Number.isFinite)
    if (!Number.isFinite(n) || n <= 0 || !scores.length) return null
    scores.sort((a, b) => b - a)
    return scores[Math.min(n, scores.length) - 1]
  }

  validThreshold(value) {
    const n = Number(value)
    return Number.isFinite(n) ? n : null
  }

  formatNum(value) {
    if (value === null || value === undefined) return "-"
    const n = Number(value)
    return Number.isFinite(n) ? n.toLocaleString() : "-"
  }

  formatRate(value) {
    if (value === null || value === undefined) return "-"
    const n = Number(value)
    return Number.isFinite(n) ? `${(n * 100).toFixed(2)}%` : "-"
  }

  formatThreshold(value) {
    if (value === null || value === undefined) return "-"
    const n = Number(value)
    return Number.isFinite(n) ? n.toFixed(4) : "-"
  }
}
