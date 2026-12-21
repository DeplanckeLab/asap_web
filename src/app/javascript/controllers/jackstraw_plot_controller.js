import { Controller } from "@hotwired/stimulus"
import { loadPlotly } from "lib/plotly_loader"

// JackStraw card of a run page (runs/_jackstraw_card.html.erb, data from JackstrawPlotData):
// - qq target: Seurat's JackStraw plot. One curve per PC, the sorted empirical p-values of its genes against the
//   uniform quantiles, on 0-0.1 x 0-0.3 as JackStrawPlot. Up to 200 PCs: two traces only, significant PCs (blue,
//   solid) and the others (orange, dashed), the curves of a trace separated by gaps; the hover names the PC.
// - pvalues target: -log10 of each PC's p-value (ScoreJackStraw), significant PCs as blue dots, the others as orange
//   open triangles, the threshold as a dashed line.
// Colour and line type (or marker) encode significance twice; the legend is the card's.
const HEIGHT = 300
const FONT = { family: "ui-sans-serif, system-ui, -apple-system, 'Segoe UI', Roboto, Arial, sans-serif", size: 12, color: "#222" }
const CONFIG = { responsive: true, displaylogo: false, modeBarButtonsToRemove: ["select2d", "lasso2d", "autoScale2d"] }
const AXIS = { showgrid: false, zeroline: false, showline: true, linecolor: "#444", ticks: "outside", ticklen: 4 }

function pText(p, belowFloor) {
  if (belowFloor) return "< 1e-300"
  if (p === 0) return "0"
  return p < 0.001 ? p.toExponential(1) : String(+p.toPrecision(2))
}

export default class extends Controller {
  static targets = ["qq", "pvalues"]
  static values = { data: Object }

  connect() {
    this.payload = this.dataValue || {}
    loadPlotly()
      .then((Plotly) => {
        this.Plotly = Plotly
        if (this.hasQqTarget && this.payload.qq) this.draw(this.qqTarget, this.qqFigure())
        if (this.hasPvaluesTarget) this.draw(this.pvaluesTarget, this.pvaluesFigure())
      })
      .catch((e) => [...this.qqTargets, ...this.pvaluesTargets].forEach((el) => { el.textContent = e.message }))
  }

  disconnect() {
    if (window.Plotly) [...this.qqTargets, ...this.pvaluesTargets].forEach((el) => window.Plotly.purge(el))
  }

  draw(el, fig) {
    this.Plotly.react(el, fig.data, fig.layout, CONFIG)
  }

  baseLayout(margin) {
    return {
      height: HEIGHT, margin, font: FONT, showlegend: false, hovermode: "closest", separators: ".'",
      paper_bgcolor: "#ffffff", plot_bgcolor: "#ffffff",
      hoverlabel: { bgcolor: "#ffffff", bordercolor: "#999", font: { color: "#111", size: 12 } },
    }
  }

  qqFigure() {
    const d = this.payload
    const c = d.colours
    const curves = { true: { x: [], y: [], text: [] }, false: { x: [], y: [], text: [] } }
    d.qq.y.forEach((ys, i) => {
      const t = curves[d.significant[i]]
      const label = `PC ${d.pcs[i]} (p ${pText(d.p_values[i], d.below_floor[i])})`
      if (t.x.length) { t.x.push(null); t.y.push(null); t.text.push("") }
      ys.forEach((y, k) => { t.x.push(d.qq.x[k]); t.y.push(y); t.text.push(label) })
    })
    const trace = (sig) => ({
      type: "scatter", mode: "lines", x: curves[sig].x, y: curves[sig].y, text: curves[sig].text,
      connectgaps: false,
      line: sig ? { color: c.significant, width: 1.5, dash: "solid" } : { color: c.not_significant, width: 1, dash: "5px,3px" },
      opacity: sig ? 0.9 : 0.6,
      hovertemplate: "<b>%{text}</b><br>Expected %{x:.3f}, observed %{y:.3f}<extra></extra>",
    })
    const data = [
      { type: "scatter", mode: "lines", x: [0, d.x_max], y: [0, d.x_max], hoverinfo: "skip",
        line: { color: c.reference, dash: "dot", width: 1.2 } },
    ]
    // Not significant first, so that the significant curves are drawn on top
    if (curves.false.x.length) data.push(trace(false))
    if (curves.true.x.length) data.push(trace(true))
    return {
      data,
      layout: {
        ...this.baseLayout({ l: 58, r: 14, t: 10, b: 46 }),
        xaxis: { ...AXIS, range: [0, d.x_max], title: { text: "Expected p-value (uniform)", standoff: 6 } },
        // From just below 0: curves of strong PCs lie on 0 and would hide in the axis line
        yaxis: { ...AXIS, range: [-0.025 * d.y_max, d.y_max], title: { text: "Observed gene p-value", standoff: 4 } },
        annotations: [{ x: d.x_max, y: d.x_max, xref: "x", yref: "y", xanchor: "right", yanchor: "bottom",
                        showarrow: false, text: "y = x", font: { size: 10, color: "#555" } }],
      },
    }
  }

  pvaluesFigure() {
    const d = this.payload
    const c = d.colours
    const pick = (sig) => {
      const idx = d.pcs.map((_, i) => i).filter((i) => d.significant[i] === sig)
      return {
        x: idx.map((i) => d.pcs[i]),
        y: idx.map((i) => d.neg_log10_p[i]),
        text: idx.map((i) => `PC ${d.pcs[i]}: p ${pText(d.p_values[i], d.below_floor[i])}`),
      }
    }
    const n = d.pcs.length
    const size = n > 100 ? 5 : 7
    const sigPts = pick(true)
    const nsPts = pick(false)
    const lineY = -Math.log10(d.pc_thresh)
    const yMax = Math.max(lineY * 2, ...d.neg_log10_p) * 1.06
    const data = [
      { type: "scatter", mode: "lines", x: [0.5, n + 0.5], y: [lineY, lineY], hoverinfo: "skip",
        line: { color: c.reference, dash: "dash", width: 1.2 } },
      { type: "scatter", mode: "markers", ...nsPts,
        marker: { symbol: "triangle-down-open", size: size + 1, color: c.not_significant, line: { width: 1.5 } },
        hovertemplate: "%{text}<extra></extra>" },
      { type: "scatter", mode: "markers", ...sigPts,
        marker: { symbol: "circle", size, color: c.significant },
        hovertemplate: "<b>%{text}</b><extra></extra>" },
    ]
    return {
      data,
      layout: {
        ...this.baseLayout({ l: 58, r: 14, t: 10, b: 46 }),
        xaxis: { ...AXIS, range: [0.5, n + 0.5], title: { text: "Principal component", standoff: 6 },
                 tickmode: "auto", nticks: Math.min(n, 11) },
        yaxis: { ...AXIS, range: [-0.04 * yMax, yMax], title: { text: "PC p-value (−log10)", standoff: 4 } },
        annotations: [{ x: n + 0.5, y: lineY, xref: "x", yref: "y", xanchor: "right", yanchor: "bottom",
                        showarrow: false, text: `p = ${d.pc_thresh}`, font: { size: 10, color: "#555" } }],
      },
    }
  }
}
