import { Controller } from "@hotwired/stimulus"
import { loadPlotly } from "lib/plotly_loader"

// Run time and peak memory against the number of cells (MethodScalability data, std_methods#scalability and #show).
// One Plotly figure per panel target, log-log: runs on ASAP as dots, benchmark points as diamonds, the fitted model as
// a line, the cell-count gate as a dotted vertical line and the 100 GB / 2-day limits as dashed horizontal lines. A
// method has its own colour (data.palette, checked for colour-blind viewers), line type and direct label.
// A panel target draws data.panels[data-panel] for its data-measure ("time" or "ram"), or for the controller's measure,
// which the buttons switch.
const MEASURES = {
  time: { field: "time_min", axis: "Run time (minutes)", word: "Run time", unit: "min" },
  ram: { field: "ram_gb", axis: "Peak memory (GB)", word: "Peak memory", unit: "GB" },
}
const HEIGHT = 330
// Direct labels: characters per line and right margin, narrower on a small screen
const LABELS_WIDE = { chars: 24, margin: 160 }
const LABELS_NARROW = { chars: 15, margin: 108 }
const NARROW_PX = 560
const LABEL_LINE_PX = 13
const FONT = { family: "ui-sans-serif, system-ui, -apple-system, 'Segoe UI', Roboto, Arial, sans-serif", size: 12, color: "#222" }
const CONFIG = { responsive: true, displaylogo: false, modeBarButtonsToRemove: ["select2d", "lasso2d", "autoScale2d"] }

function escapeHtml(s) {
  return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
}

// 1000 -> "1k", 1500000 -> "1.5M"
function shortCount(n) {
  if (n >= 1e6) return `${+(n / 1e6).toPrecision(3)}M`
  if (n >= 1e3) return `${+(n / 1e3).toPrecision(3)}k`
  return String(n)
}

// Thousands separated by an apostrophe, as elsewhere in ASAP (ApplicationHelper#number_with_delimiter)
function delimit(n) {
  return String(Math.round(n)).replace(/\B(?=(\d{3})+(?!\d))/g, "'")
}

function tickText(v) {
  if (v >= 1) return delimit(v)
  return String(+v.toPrecision(1))
}

// Words wrapped into lines of at most chars characters
function wrap(text, chars) {
  const lines = []
  let line = ""
  String(text).split(/\s+/).forEach((w) => {
    if (line && (line + " " + w).length > chars) { lines.push(line); line = w } else { line = line ? `${line} ${w}` : w }
  })
  if (line) lines.push(line)
  return lines
}

function positive(v) {
  return typeof v === "number" && Number.isFinite(v) && v > 0
}

export default class extends Controller {
  static targets = ["panel", "button"]
  static values = { data: Object, measure: { type: String, default: "time" }, labels: { type: Boolean, default: true } }

  connect() {
    this.payload = this.dataValue || {} // parsed once: the value getter parses the attribute at each call
    this.xRange = this.computeXRange()
    loadPlotly()
      .then((Plotly) => { this.Plotly = Plotly; this.drawAll() })
      .catch((e) => this.panelTargets.forEach((el) => { el.textContent = e.message }))
  }

  disconnect() {
    if (window.Plotly) this.panelTargets.forEach((el) => window.Plotly.purge(el))
  }

  show(event) {
    if (event.params.measure) this.measureValue = event.params.measure
  }

  measureValueChanged() {
    this.buttonTargets.forEach((b) => {
      const on = b.dataset.methodScalabilityMeasureParam === this.measureValue
      b.setAttribute("aria-pressed", on ? "true" : "false")
      b.classList.toggle("bg-gray-900", on)
      b.classList.toggle("text-white", on)
      b.classList.toggle("bg-white", !on)
      b.classList.toggle("text-gray-700", !on)
    })
    if (this.Plotly) this.drawAll()
  }

  drawAll() {
    const panels = this.payload.panels || []
    this.panelTargets.forEach((el) => {
      const panel = panels[Number(el.dataset.panel)]
      if (!panel) return
      const fig = this.figure(panel, el.dataset.measure || this.measureValue, el.clientWidth < NARROW_PX ? LABELS_NARROW : LABELS_WIDE)
      this.Plotly.react(el, fig.data, fig.layout, CONFIG)
    })
  }

  // Same cell range on every panel and both measures, so that panels compare
  computeXRange() {
    const xs = []
    ;(this.payload.panels || []).forEach((p) => p.methods.forEach((m) => {
      xs.push(...m.runs.cells, ...m.benchmark.cells)
      Object.values(m.models || {}).forEach((c) => xs.push(...c.cells))
    }))
    const v = xs.filter(positive)
    const gate = this.payload.gate_cells
    if (positive(gate)) v.push(gate)
    if (!v.length) return [2, 6.5]
    return [Math.log10(Math.min(...v)) - 0.08, Math.log10(Math.max(...v)) + 0.12]
  }

  figure(panel, measureKey, labelStyle = LABELS_WIDE) {
    const d = this.payload
    const m = MEASURES[measureKey] || MEASURES.time
    const palette = d.palette || ["#000000"]
    const dashes = d.dashes || ["solid"]
    const ref = d.reference_colour || "#A0A0A0"
    const limit = measureKey === "ram" ? d.ram_limit_gb : d.time_limit_min
    const withLabels = this.labelsValue && panel.methods.length > 0
    const runTraces = []
    const lineTraces = []
    const benchTraces = []
    const ends = []
    const ys = []

    panel.methods.forEach((meth, i) => {
      const colour = palette[i % palette.length]
      const dash = dashes[i % dashes.length]
      const label = escapeHtml(meth.label)
      const runs = meth.runs
      const bench = meth.benchmark
      const model = (meth.models || {})[m.field]
      const runY = runs[m.field]
      const benchY = bench[m.field]
      ys.push(...runY, ...benchY)
      if (runY.some(positive)) {
        runTraces.push({
          type: "scatter", mode: "markers", name: meth.label, x: runs.cells, y: runY,
          customdata: runs.cells.map((_, k) => [runs.genes[k], runs.cores[k] ?? "?"]),
          marker: { symbol: "circle", size: 5, color: colour, opacity: 0.55 },
          hovertemplate: `<b>${label}</b><br>%{x:,} cells, %{customdata[0]:,} genes<br>${m.word}: %{y:.3~g} ${m.unit}` +
            `<br>Run on ASAP, %{customdata[1]} cores<extra></extra>`,
        })
      }
      if (benchY.some(positive)) {
        benchTraces.push({
          type: "scatter", mode: "markers", name: meth.label, x: bench.cells, y: benchY,
          customdata: bench.cells.map((_, k) => [bench.genes[k], bench.cores[k] ?? "?"]),
          marker: { symbol: "diamond", size: 9, color: colour, line: { color: "#ffffff", width: 1 } },
          hovertemplate: `<b>${label}</b><br>%{x:,} cells, %{customdata[0]:,} genes<br>${m.word}: %{y:.3~g} ${m.unit}` +
            `<br>Benchmark, %{customdata[1]} cores<extra></extra>`,
        })
      }
      if (model && model.values.some(positive)) {
        ys.push(...model.values)
        lineTraces.push({
          type: "scatter", mode: "lines", name: meth.label, x: model.cells, y: model.values,
          line: { color: colour, dash, width: 2 },
          hovertemplate: `<b>${label}</b><br>Model: %{y:.3~g} ${m.unit} at %{x:,} cells` +
            `<br>${delimit(model.genes)} genes, fitted on ${delimit(model.n)} points<extra></extra>`,
        })
        const k = model.values.length - 1
        ends.push({ x: model.cells[k], y: model.values[k], label: meth.label, colour })
      } else {
        // no model: label the largest point
        let best = null
        ;[[runs.cells, runY], [bench.cells, benchY]].forEach(([xs, yv]) => xs.forEach((x, k) => {
          if (positive(yv[k]) && (!best || x > best.x)) best = { x, y: yv[k] }
        }))
        if (best) ends.push({ ...best, label: meth.label, colour })
      }
    })

    const yv = ys.filter(positive)
    const annotations = []
    const margin = { l: 64, r: withLabels ? labelStyle.margin : 18, t: 22, b: 46 }
    let yRange = [-1, 2]
    if (yv.length) {
      const lo = Math.min(...yv, positive(limit) ? limit : Infinity)
      const hi = Math.max(...yv, positive(limit) ? limit : 0)
      yRange = [Math.log10(lo) - 0.15, Math.log10(hi) + 0.25]
    } else {
      annotations.push({ xref: "paper", yref: "paper", x: 0.5, y: 0.5, showarrow: false, text: "No measurement",
                         font: { color: "#777" } })
    }

    // Reference lines as traces (data coordinates on log axes), labels as annotations (log10 coordinates)
    const refTraces = []
    const gate = d.gate_cells
    const [x0, x1] = this.xRange
    if (positive(gate)) {
      refTraces.push({ type: "scatter", mode: "lines", x: [gate, gate], y: [10 ** yRange[0], 10 ** yRange[1]],
                       line: { color: ref, dash: "dot", width: 1.2 }, hoverinfo: "skip", showlegend: false })
      annotations.push({ x: Math.log10(gate), y: 1, xref: "x", yref: "paper", yanchor: "bottom", xanchor: "center",
                         showarrow: false, text: `${shortCount(gate)}-cell gate`, font: { size: 10, color: "#555" } })
    }
    if (positive(limit)) {
      refTraces.push({ type: "scatter", mode: "lines", x: [10 ** x0, 10 ** x1], y: [limit, limit],
                       line: { color: ref, dash: "dash", width: 1.2 }, hoverinfo: "skip", showlegend: false })
      const limitText = measureKey === "ram" ? `${tickText(limit)} GB limit` : `${tickText(limit / 1440)}-day limit`
      annotations.push({ x: x0, y: Math.log10(limit), xref: "x", yref: "y", xanchor: "left", yanchor: "bottom",
                         xshift: 4, showarrow: false, text: limitText, font: { size: 10, color: "#555" } })
    }

    if (withLabels) annotations.push(...this.directLabels(ends, yRange, margin, labelStyle.chars))

    return {
      data: [...refTraces, ...runTraces, ...lineTraces, ...benchTraces],
      layout: {
        height: HEIGHT, margin, font: FONT, showlegend: false, hovermode: "closest", separators: ".'",
        paper_bgcolor: "#ffffff", plot_bgcolor: "#ffffff",
        hoverlabel: { bgcolor: "#ffffff", bordercolor: "#999", font: { color: "#111", size: 12 } },
        xaxis: { type: "log", range: this.xRange, title: { text: "Cells", standoff: 6 }, ...this.xTicks(),
                 showgrid: false, zeroline: false, showline: true, linecolor: "#444", ticks: "outside", ticklen: 4,
                 fixedrange: false },
        yaxis: { type: "log", range: yRange, title: { text: m.axis, standoff: 4 }, ...this.yTicks(yRange),
                 gridcolor: "#ececec", zeroline: false, showline: true, linecolor: "#444", ticks: "outside", ticklen: 4 },
        annotations,
      },
    }
  }

  xTicks() {
    const vals = [10, 100, 1e3, 1e4, 1e5, 1e6, 1e7].filter((v) => Math.log10(v) >= this.xRange[0] && Math.log10(v) <= this.xRange[1])
    return { tickvals: vals, ticktext: vals.map(shortCount) }
  }

  yTicks([y0, y1]) {
    const vals = []
    const steps = y1 - y0 < 2.6 ? [1, 3] : [1]
    for (let k = Math.floor(y0); k <= Math.ceil(y1); k++) {
      steps.forEach((s) => { const v = s * 10 ** k; if (Math.log10(v) >= y0 && Math.log10(v) <= y1) vals.push(+v.toPrecision(2)) })
    }
    return { tickvals: vals, ticktext: vals.map(tickText) }
  }

  // A label per method in a column at the right edge of the plot, at the height of the end of its line (or of its
  // largest point), moved up or down so that labels do not overlap, with a leader to that end.
  directLabels(ends, [y0, y1], margin, chars) {
    const plotH = HEIGHT - margin.t - margin.b
    const toPx = (v) => ((y1 - Math.log10(v)) / (y1 - y0)) * plotH
    const items = ends.map((e) => {
      const lines = wrap(e.label, chars)
      const py = toPx(e.y)
      return { ...e, lines, py, ly: py, h: lines.length * LABEL_LINE_PX + 2 }
    }).sort((a, b) => a.py - b.py)
    for (let i = 1; i < items.length; i++) {
      const min = items[i - 1].ly + (items[i - 1].h + items[i].h) / 2
      if (items[i].ly < min) items[i].ly = min
    }
    const n = items.length
    if (n && items[n - 1].ly + items[n - 1].h / 2 > plotH + 8) {
      items[n - 1].ly = plotH + 8 - items[n - 1].h / 2
      for (let i = n - 2; i >= 0; i--) {
        const max = items[i + 1].ly - (items[i].h + items[i + 1].h) / 2
        if (items[i].ly > max) items[i].ly = max
      }
    }
    return items.map((it) => ({
      x: Math.log10(it.x), y: Math.log10(it.y), xref: "x", yref: "y",
      text: it.lines.map(escapeHtml).join("<br>"), align: "left", xanchor: "left", yanchor: "middle",
      showarrow: true, arrowhead: 0, arrowwidth: 0.8, arrowcolor: "#8a8a8a", standoff: 3,
      axref: "x", ayref: "pixel", ax: this.xRange[1], ay: it.ly - it.py,
      font: { size: 11, color: it.colour },
    }))
  }
}
