import { Controller } from "@hotwired/stimulus"
import { subscribeToProjectChannel } from "channels/project_channel"

// Publication pipeline progress on the project settings page.
// Live updates arrive on ProjectChannel as { publication: { progress, being_published, finished } };
// a slow poll of /projects/:id/publication_status covers missed broadcasts. When the
// publication ends (public, aborted or cancelled) the page reloads to show the outcome.
const POLL_INTERVAL_MS = 10000

const BADGE_BASE = "inline-flex h-5 w-5 items-center justify-center rounded-full border text-[10px] font-semibold"
const STEP_CLASSES = {
  done: { item: "text-green-700", badge: `${BADGE_BASE} border-green-600 bg-green-600 text-white` },
  current: { item: "text-blue-800 font-medium", badge: `${BADGE_BASE} border-blue-600 bg-blue-600 text-white animate-pulse` },
  upcoming: { item: "text-gray-500", badge: `${BADGE_BASE} border-gray-300 bg-white text-gray-500` }
}

export default class extends Controller {
  static targets = ["steps", "bar", "track", "percent", "message"]
  static values = { projectId: Number, statusUrl: String, state: Object }

  connect() {
    this.finished = false
    this.render(this.stateValue)
    this.subscription = subscribeToProjectChannel(this.projectIdValue, {
      received: (data) => this.handleBroadcast(data)
    })
    this.pollTimer = setInterval(() => this.poll(), POLL_INTERVAL_MS)
  }

  disconnect() {
    if (this.pollTimer) clearInterval(this.pollTimer)
    this.pollTimer = null
    if (this.subscription) this.subscription.unsubscribe()
    this.subscription = null
  }

  handleBroadcast(data) {
    if (!data || !data.publication) return
    if (data.project_id != null && Number(data.project_id) !== Number(this.projectIdValue)) return

    this.apply(data.publication)
  }

  async poll() {
    if (this.finished || !this.statusUrlValue) return

    try {
      const response = await fetch(this.statusUrlValue, {
        headers: { "Accept": "application/json", "X-Requested-With": "XMLHttpRequest" },
        credentials: "same-origin"
      })
      if (!response.ok) throw new Error(`HTTP ${response.status}`)
      this.apply(await response.json())
    } catch (error) {
      console.warn(`[PublicationProgress] poll failed project=${this.projectIdValue}:`, error)
    }
  }

  apply(state) {
    if (this.finished || !state) return

    if (state.finished || state.being_published === false) {
      this.finish(state)
      return
    }
    this.render(state)
  }

  render(state) {
    const progress = (state && state.progress) || {}
    const steps = (state && state.steps) || []
    const percent = Math.max(0, Math.min(100, Math.round(Number(progress.progress) || 0)))
    const currentIndex = Math.max(0, steps.findIndex((step) => step.key === progress.step))

    if (this.hasBarTarget) this.barTarget.style.width = `${percent}%`
    if (this.hasTrackTarget) this.trackTarget.setAttribute("aria-valuenow", String(percent))
    if (this.hasPercentTarget) this.percentTarget.textContent = `${percent}%`
    if (this.hasMessageTarget && progress.message) this.messageTarget.textContent = progress.message

    if (!this.hasStepsTarget) return
    this.stepsTarget.querySelectorAll("[data-step-key]").forEach((item) => {
      const index = steps.findIndex((step) => step.key === item.dataset.stepKey)
      const status = index < currentIndex ? "done" : index === currentIndex ? "current" : "upcoming"
      const classes = STEP_CLASSES[status]
      const badge = item.querySelector("[data-role='badge']")

      item.className = `flex items-center gap-1.5 ${classes.item}`
      if (status === "current") {
        item.setAttribute("aria-current", "step")
      } else {
        item.removeAttribute("aria-current")
      }
      if (badge) {
        badge.className = classes.badge
        badge.textContent = status === "done" ? "✓" : String(index + 1)
      }
    })
  }

  finish(state) {
    this.finished = true
    if (this.pollTimer) clearInterval(this.pollTimer)
    this.pollTimer = null

    if (state.finished === "public" || state.public) {
      if (this.hasBarTarget) this.barTarget.style.width = "100%"
      if (this.hasPercentTarget) this.percentTarget.textContent = "100%"
      if (this.hasMessageTarget) this.messageTarget.textContent = "Project is now public. Reloading…"
    } else if (this.hasMessageTarget) {
      this.messageTarget.textContent = "Publication stopped. Reloading…"
    }
    setTimeout(() => window.location.reload(), 800)
  }
}
