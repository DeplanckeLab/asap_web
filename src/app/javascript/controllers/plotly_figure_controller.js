import { Controller } from "@hotwired/stimulus"
import { applyCspNonce } from "lib/csp_nonce"

// Draws a Plotly figure JSON written by plotly.py (fig.write_json, e.g. the DE volcano plot output.plot.json), given in
// the figure value. Rendered by projects/_plotly_plot.html.erb for a step layout card naming the "plotly_plot" partial.
const PLOTLY_SRC = "https://cdn.plot.ly/plotly-2.26.0.min.js"
const WEBGL_MIN_POINTS = 5000

let plotlyLoading = null
function loadPlotly() {
  if (window.Plotly) return Promise.resolve(window.Plotly)
  if (!plotlyLoading) {
    plotlyLoading = new Promise((resolve, reject) => {
      const s = applyCspNonce(document.createElement("script"))
      s.src = PLOTLY_SRC
      s.onload = () => resolve(window.Plotly)
      s.onerror = () => { plotlyLoading = null; reject(new Error("The plotting library could not be loaded.")) }
      document.head.appendChild(s)
    })
  }
  return plotlyLoading
}

// plotly.py 6 stores numeric arrays as {dtype, bdata (base64), shape}; Plotly.js reads them only from 2.28 on
const TYPED = { f8: Float64Array, f4: Float32Array, i1: Int8Array, u1: Uint8Array, i2: Int16Array, u2: Uint16Array,
                i4: Int32Array, u4: Uint32Array }
function decodeArrays(node) {
  if (Array.isArray(node)) return node.map(decodeArrays)
  if (!node || typeof node !== "object") return node
  if (typeof node.bdata === "string" && TYPED[node.dtype]) {
    const bytes = Uint8Array.from(atob(node.bdata), (c) => c.charCodeAt(0))
    const flat = Array.from(new TYPED[node.dtype](bytes.buffer))
    const shape = String(node.shape || "").split(",").map((v) => parseInt(v, 10)).filter(Number.isFinite)
    if (shape.length === 2) {
      const [rows, cols] = shape
      return Array.from({ length: rows }, (_, r) => flat.slice(r * cols, (r + 1) * cols))
    }
    return flat
  }
  const out = {}
  for (const [k, v] of Object.entries(node)) out[k] = decodeArrays(v)
  return out
}

export default class extends Controller {
  static values = { figure: Object }

  connect() {
    const fig = decodeArrays(this.figureValue || {})
    const data = (fig.data || []).map((trace) => {
      const n = Array.isArray(trace.x) ? trace.x.length : 0
      return trace.type === "scatter" && n > WEBGL_MIN_POINTS ? { ...trace, type: "scattergl" } : trace
    })
    const layout = { autosize: true, margin: { t: 40, r: 20, b: 50, l: 60 }, ...(fig.layout || {}) }
    loadPlotly()
      .then((Plotly) => Plotly.newPlot(this.element, data, layout, { responsive: true, displaylogo: false }))
      .catch((e) => { this.element.textContent = e.message })
  }

  disconnect() {
    if (window.Plotly) window.Plotly.purge(this.element)
  }
}
