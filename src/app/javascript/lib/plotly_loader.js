import { applyCspNonce } from "lib/csp_nonce"

// Plotly.js, loaded once from the CDN on first use (plotly_figure_controller, method_scalability_controller,
// jackstraw_plot_controller).
const PLOTLY_SRC = "https://cdn.plot.ly/plotly-2.26.0.min.js"

let plotlyLoading = null
export function loadPlotly() {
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
