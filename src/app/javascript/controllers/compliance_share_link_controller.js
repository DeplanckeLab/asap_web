import { Controller } from "@hotwired/stimulus"

// Share link of a private standalone scFAIR check (POST/DELETE endpoint = /standalone_compliance_checks/:id/share).
// url: the existing share link, if any. Anyone with the link sees the result read-only, without dataset URLs.
export default class extends Controller {
  static targets = ["createButton", "linkWrap", "linkInput", "copyButton", "error"]
  static values = { endpoint: String, url: String }

  connect() {
    this.render()
  }

  async create() {
    const data = await this.request("POST")
    if (data?.share_url) {
      this.urlValue = data.share_url
      this.render()
      this.copy()
    }
  }

  async revoke() {
    if (!window.confirm("Revoke this link? Anyone who has it will no longer be able to open the result.")) return

    const data = await this.request("DELETE")
    if (data && data.shared === false) {
      this.urlValue = ""
      this.render()
    }
  }

  async copy() {
    if (!this.urlValue) return

    try {
      await navigator.clipboard.writeText(this.urlValue)
      this.flashCopied()
    } catch (_error) {
      this.select()
    }
  }

  select() {
    this.linkInputTarget.select()
  }

  render() {
    const shared = Boolean(this.urlValue)
    this.linkInputTarget.value = this.urlValue
    this.linkWrapTarget.classList.toggle("hidden", !shared)
    this.createButtonTarget.classList.toggle("hidden", shared)
  }

  flashCopied() {
    const button = this.copyButtonTarget
    button.textContent = "Copied!"
    clearTimeout(this.copiedTimer)
    this.copiedTimer = setTimeout(() => { button.textContent = "Copy" }, 1500)
  }

  async request(method) {
    this.showError("")
    this.createButtonTarget.disabled = true
    try {
      const token = document.querySelector("[name='csrf-token']")?.content
      const response = await fetch(this.endpointValue, {
        method,
        headers: { "X-CSRF-Token": token, Accept: "application/json" },
        credentials: "same-origin"
      })
      const data = await response.json().catch(() => ({}))
      if (!response.ok) {
        this.showError(data.error || `Unable to update the share link (HTTP ${response.status})`)
        return null
      }
      return data
    } catch (_error) {
      this.showError("Unable to reach the server")
      return null
    } finally {
      this.createButtonTarget.disabled = false
    }
  }

  showError(message) {
    this.errorTarget.textContent = message
    this.errorTarget.classList.toggle("hidden", !message)
  }
}
