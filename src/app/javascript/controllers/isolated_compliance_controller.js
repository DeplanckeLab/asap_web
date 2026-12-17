import { Controller } from "@hotwired/stimulus"
import consumer from "channels/consumer"
import { complianceCheckReportMixin } from "controllers/concerns/compliance_check_report_mixin"

// Resends from the chunk the server names (409, a chunk lost in transit) allowed per file before the upload fails.
const MAX_UPLOAD_RESYNCS = 5
// Uploads this browser started, most recent first: [{ key: "<kind>|<name>|<size>|<lastModified>", fuId }]. A run
// resumes or reuses an upload only for the file it was made from (same name, size and modification time); any other
// file is sent again, even one of the same name and size.
const UPLOADS_STORAGE_KEY = "scfair-file-check-uploads"
const MAX_RECORDED_UPLOADS = 20

class IsolatedComplianceController extends Controller {
  static targets = [
    "schemaSelect",
    "sourceUpload",
    "sourceUrl",
    "dropzone",
    "fileInput",
    "urlWrap",
    "urlInput",
    "fragmentsUploadWrap",
    "fragmentsFileInput",
    "fragmentsClearButton",
    "fragmentsUrlWrap",
    "fragmentsUrlInput",
    "fileInfo",
    "statusText",
    "runButton",
    "progressWrap",
    "progressSpinner",
    "progressTitle",
    "progressBar",
    "progressDetail",
    "transferProgressWrap",
    "transferProgressLabel",
    "transferProgressBar",
    "transferProgressDetail",
    "resultWrap",
    "resultBody",
    "shareWrap",
    "shareTemplate",
    "detailModal",
    "detailDialog",
    "detailSplit",
    "detailTitle",
    "detailStatusBadge",
    "detailBody",
    "detailYamlPanel",
    "detailYamlContent",
    "detailYamlHighlight"
  ]

  static values = {
    chunkSize: { type: Number, default: 5 * 1024 * 1024 },
    uploadTypeName: String,
    rulesSnippetUrl: String,
    rulesYamlUrl: String,
    schemaId: String,
    fileFormatsUrl: String,
    newProjectUrl: String,
    statusUrlTemplate: { type: String, default: "/compliance/file-check/__TASK_ID__/status" }
  }

  connect() {
    this.subscription = null
    this.statusPollInterval = null
    this.file = null
    this.urlValue = ""
    // Optional ATAC fragments file, in the same mode as the dataset (upload or URL).
    this.fragmentsFile = null
    this.fragmentsUrlValue = ""
    this.fragmentsFuId = null
    this.taskId = null
    this.fuId = null
    this.currentProgress = 0
    this.currentTransferProgress = 0
    this.initComplianceCheckReportState()
    this.setupDropzone()
    this.applySourceMode()
  }

  disconnect() {
    this.stopStatusPoll()
    if (this.subscription) this.subscription.unsubscribe()
  }

  openPicker() {
    if (!this.sourceUploadTarget.checked) return
    this.fileInputTarget.click()
  }

  fileSelected(event) {
    const file = event.target.files && event.target.files[0]
    if (!file) return
    this.setFile(file)
  }

  setupDropzone() {
    const dz = this.dropzoneTarget
    dz.addEventListener("dragover", (e) => {
      e.preventDefault()
      dz.classList.add("border-blue-500", "bg-blue-50")
    })
    dz.addEventListener("dragleave", () => {
      dz.classList.remove("border-blue-500", "bg-blue-50")
    })
    dz.addEventListener("drop", (e) => {
      e.preventDefault()
      dz.classList.remove("border-blue-500", "bg-blue-50")
      const file = e.dataTransfer.files && e.dataTransfer.files[0]
      if (file && this.sourceUploadTarget.checked) this.setFile(file)
    })
  }

  sourceChanged() {
    this.applySourceMode()
  }

  applySourceMode() {
    const uploadMode = this.sourceUploadTarget.checked
    this.dropzoneTarget.classList.toggle("hidden", !uploadMode)
    this.urlWrapTarget.classList.toggle("hidden", uploadMode)
    if (this.hasFragmentsUploadWrapTarget) this.fragmentsUploadWrapTarget.classList.toggle("hidden", !uploadMode)
    if (this.hasFragmentsUrlWrapTarget) this.fragmentsUrlWrapTarget.classList.toggle("hidden", uploadMode)
    this.renderSourceInfo()
    this.runButtonTarget.disabled = !this.canRun()
    this.setStatusMessage(uploadMode ? "Waiting for file selection" : "Enter a download URL")
  }

  urlChanged(event) {
    this.urlValue = (event.target.value || "").trim()
    this.file = null
    this.fuId = null
    this.fileInputTarget.value = ""
    this.renderSourceInfo()
    this.runButtonTarget.disabled = !this.canRun()
    if (!this.sourceUrlTarget.checked) return

    this.setStatusMessage(this.urlValue ? "Ready to run validation" : "Enter a download URL")
  }

  openFragmentsPicker() {
    if (!this.sourceUploadTarget.checked || !this.hasFragmentsFileInputTarget) return
    this.fragmentsFileInputTarget.click()
  }

  fragmentsFileSelected(event) {
    const file = event.target.files && event.target.files[0]
    if (!file) return
    if (!this.allowedFragmentsExtension(file.name)) {
      this.clearFragmentsFile()
      this.setStatusMessage(`Error: ${this.fragmentsExtensionError()}`)
      return
    }
    this.fragmentsFile = file
    this.fragmentsFuId = null
    if (this.hasFragmentsClearButtonTarget) this.fragmentsClearButtonTarget.classList.remove("hidden")
    this.renderSourceInfo()
    this.runButtonTarget.disabled = !this.canRun()
    if (this.canRun()) this.setStatusMessage("Ready to run validation")
  }

  clearFragmentsFile() {
    this.fragmentsFile = null
    this.fragmentsFuId = null
    if (this.hasFragmentsFileInputTarget) this.fragmentsFileInputTarget.value = ""
    if (this.hasFragmentsClearButtonTarget) this.fragmentsClearButtonTarget.classList.add("hidden")
    this.renderSourceInfo()
    this.runButtonTarget.disabled = !this.canRun()
  }

  fragmentsUrlChanged(event) {
    this.fragmentsUrlValue = (event.target.value || "").trim()
    this.renderSourceInfo()
  }

  // Same extensions as the project fragments asset (DnaAccessibilityFinalizeService); the content is checked as
  // bgzip either way.
  allowedFragmentsExtension(filename) {
    const name = (filename || "").trim().toLowerCase()
    return name.endsWith(".tsv.bgz") || name.endsWith(".tsv.gz")
  }

  fragmentsExtensionError() {
    return "The fragments file must be a bgzip-compressed .tsv.bgz or .tsv.gz file (schema_atac.md)"
  }

  setFile(file) {
    if (!this.allowedComplianceExtension(file.name)) {
      this.file = null
      this.fuId = null
      this.fileInputTarget.value = ""
      this.fileInfoTarget.classList.add("hidden")
      this.fileInfoTarget.innerHTML = ""
      this.runButtonTarget.disabled = true
      this.showUnsupportedFormatError()
      return
    }

    this.file = file
    this.fuId = null
    this.urlValue = ""
    if (this.hasUrlInputTarget) this.urlInputTarget.value = ""
    this.renderSourceInfo()
    this.runButtonTarget.disabled = !this.canRun()
    this.setStatusMessage("Ready to run validation")
  }

  renderSourceInfo() {
    if (this.sourceUploadTarget.checked) {
      if (this.file) {
        this.fileInfoTarget.classList.remove("hidden")
        this.fileInfoTarget.innerHTML = `
          <div class="bg-blue-50 rounded-md p-3 text-sm text-blue-900">
            <strong>${this.escape(this.file.name)}</strong><br/>
            ${(this.file.size / (1024 * 1024)).toFixed(2)} MB
            ${this.fragmentsInfoHtml()}
          </div>
        `
        return
      }

      this.fileInfoTarget.classList.add("hidden")
      this.fileInfoTarget.innerHTML = ""
      return
    }

    if (this.urlValue) {
      this.fileInfoTarget.classList.remove("hidden")
      this.fileInfoTarget.innerHTML = `
        <div class="bg-blue-50 rounded-md p-3 text-sm text-blue-900">
          <strong>Server URL source</strong><br/>
          ${this.escape(this.urlValue)}
          ${this.fragmentsInfoHtml()}
        </div>
      `
      return
    }

    this.fileInfoTarget.classList.add("hidden")
    this.fileInfoTarget.innerHTML = ""
  }

  fragmentsInfoHtml() {
    if (this.sourceUploadTarget.checked) {
      if (!this.fragmentsFile) return ""
      return `<div class="mt-2"><strong>Fragments file:</strong> ${this.escape(this.fragmentsFile.name)}
        (${this.formatBytes(this.fragmentsFile.size)})</div>`
    }
    if (!this.fragmentsUrlValue) return ""
    return `<div class="mt-2"><strong>Fragments file URL:</strong> ${this.escape(this.fragmentsUrlValue)}</div>`
  }

  canRun() {
    if (this.sourceUploadTarget.checked) {
      return !!this.file && this.allowedComplianceExtension(this.file.name)
    }
    return !!this.urlValue
  }

  allowedComplianceExtension(filenameOrUrl) {
    const value = (filenameOrUrl || "").trim().toLowerCase()
    return value.endsWith(".loom") || value.endsWith(".h5ad") || value.endsWith(".h5mu") || value.endsWith(".zarr.zip")
  }

  unsupportedFormatErrorHtml() {
    const fileFormatsUrl = this.hasFileFormatsUrlValue
      ? this.fileFormatsUrlValue
      : "/home/file_format"
    const newProjectUrl = this.newProjectLinkUrl()
    return `
      <span class="text-red-700">
        This tool supports only Loom (.loom), H5AD (.h5ad), H5MU (.h5mu, for multiome datasets) and AnnData-Zarr (.zarr.zip, for spatial datasets) file formats.
        For other file formats supported by ASAP, you can
        <a href="${this.escape(newProjectUrl)}" class="text-blue-600 hover:underline" data-new-project-link data-action="click->isolated-compliance#openNewProject">create an ASAP project</a>
        and then run the compliance tool on the project
        (Loom file generated by ASAP). See
        <a href="${this.escape(fileFormatsUrl)}" class="text-blue-600 hover:underline" target="_blank" rel="noopener">supported file formats</a>.
      </span>
    `
  }

  newProjectLinkUrl() {
    const base = this.hasNewProjectUrlValue ? this.newProjectUrlValue : "/projects/new"
    const params = new URLSearchParams()
    params.set("from", "scfair_validation")
    // Prefer the already downloaded/uploaded Fu so the new-project form can move
    // it under the project fus directory instead of fetching the file again.
    if (this.fuId) {
      params.set("fu_id", String(this.fuId))
    } else if (this.sourceUrlTarget?.checked && this.urlValue) {
      params.set("file_url", this.urlValue)
    }
    const query = params.toString()
    return query ? `${base}?${query}` : base
  }

  showUnsupportedFormatError() {
    this.setStatusMessage(this.unsupportedFormatErrorHtml(), { asHtml: true })
  }

  openNewProject(event) {
    if (document.body.dataset.newProjectFormLoading === "true") {
      event.preventDefault()
      event.stopImmediatePropagation()
      return
    }

    const link = event.currentTarget
    const href = link?.getAttribute("href")
    if (!href) return

    event.preventDefault()
    document.body.dataset.newProjectFormLoading = "true"
    this.showNewProjectLoadingOverlay()

    link.classList.add("opacity-60", "cursor-not-allowed", "pointer-events-none")
    link.setAttribute("aria-disabled", "true")
    link.tabIndex = -1

    window.setTimeout(() => {
      window.location.assign(href)
    }, 0)
  }

  showNewProjectLoadingOverlay() {
    const existingOverlay = document.getElementById("new-project-form-loading-overlay")
    if (existingOverlay) existingOverlay.remove()

    const overlay = document.createElement("div")
    overlay.id = "new-project-form-loading-overlay"
    overlay.style.cssText = `
      position: fixed;
      top: 0; left: 0; right: 0; bottom: 0;
      background-color: rgba(0, 0, 0, 0.5);
      z-index: 9999;
      display: flex;
      flex-direction: column;
      align-items: center;
      justify-content: flex-start;
      padding-top: 100px;
    `

    const messageContainer = document.createElement("div")
    messageContainer.style.cssText = `
      background-color: white;
      padding: 24px 32px;
      border-radius: 8px;
      box-shadow: 0 4px 6px rgba(0, 0, 0, 0.1);
      display: flex;
      flex-direction: column;
      align-items: center;
      gap: 16px;
    `

    const spinner = document.createElement("div")
    spinner.innerHTML = `
      <svg class="animate-spin" style="width: 32px; height: 32px; color: #2563eb;" xmlns="http://www.w3.org/2000/svg" fill="none" viewBox="0 0 24 24">
        <circle class="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" stroke-width="4"></circle>
        <path class="opacity-75" fill="currentColor" d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z"></path>
      </svg>
    `

    const message = document.createElement("div")
    message.textContent = "Loading new project form"
    message.style.cssText = `
      font-size: 18px;
      font-weight: 500;
      color: #374151;
    `

    messageContainer.appendChild(spinner)
    messageContainer.appendChild(message)
    overlay.appendChild(messageContainer)

    if (!document.getElementById("new-project-form-spinner-styles")) {
      const style = document.createElement("style")
      style.id = "new-project-form-spinner-styles"
      style.textContent = `
        @keyframes spin { from { transform: rotate(0deg); } to { transform: rotate(360deg); } }
        .animate-spin { animation: spin 1s linear infinite; }
      `
      document.head.appendChild(style)
    }

    document.body.appendChild(overlay)
  }

  renderNonCompliantSolutionHint() {
    const newProjectUrl = this.newProjectLinkUrl()
    return `
      <div class="text-sm text-gray-700 mt-3 pt-3 border-t border-red-200">
        A solution to create a compliant file is to
        <a href="${this.escape(newProjectUrl)}" class="text-blue-600 hover:underline" data-new-project-link data-action="click->isolated-compliance#openNewProject">create a new ASAP project</a>,
        which includes an editor to help reach scFAIR compliance.
      </div>
    `
  }

  setStatusMessage(message, { asHtml = false } = {}) {
    if (!this.hasStatusTextTarget) return
    this.statusTextTarget.classList.remove("invisible")
    if (asHtml) {
      this.statusTextTarget.innerHTML = message
    } else {
      this.statusTextTarget.textContent = message
    }
  }

  async run() {
    if (!this.canRun()) return
    this.runButtonTarget.disabled = true
    this.fuId = null
    this.clearStatusText()
    this.resultWrapTarget.classList.add("hidden")
    this.progressWrapTarget.classList.remove("hidden")
    this.currentProgress = 0
    this.currentTransferProgress = 0
    this.progressBarTarget.style.width = "0%"
    this.clearProgressDetail()
    this.setProgressTitle("Validation in progress...", { showSpinner: true })

    const transferLabel = this.sourceUploadTarget.checked
      ? "Uploading file..."
      : "Downloading file..."
    this.showTransferProgress(transferLabel)

    try {
      if (this.sourceUploadTarget.checked && this.fragmentsFile) {
        this.showTransferProgress("Uploading fragments file...")
        this.fragmentsFuId = await this.uploadFragmentsWithProgress()
        this.showTransferProgress(transferLabel)
      }
      const payload = this.sourceUploadTarget.checked
        ? await this.uploadWithProgress()
        : await this.queueFromUrl()

      this.taskId = payload.task_id
      this.subscribeToTask(this.taskId)
    } catch (error) {
      this.hideTransferProgress()
      this.setProgressSpinner(false)
      this.clearProgressDetail()
      if (error.unsupportedFormat) {
        this.showUnsupportedFormatError()
      } else {
        this.setStatusMessage(`Error: ${error.message}`)
      }
      this.runButtonTarget.disabled = false
    }
  }

  async uploadWithProgress() {
    const file = this.file
    const chunkSize = this.chunkSizeValue
    const totalChunks = Math.ceil(file.size / chunkSize)
    let startChunkIndex = 0

    // Only the upload recorded for this very file is looked up: already uploaded whole, it is checked again without
    // being sent (queue_compliance_check); unfinished, it is resumed. Otherwise the file is sent again.
    const recordedId = this.recordedUploadId("dataset", file)
    const resumeInfo = recordedId ? await this.checkUploadStatus(file.name, { fuId: recordedId }) : null
    const sameFile = this.isRecordedUpload(resumeInfo, recordedId, file)
    if (resumeInfo && !sameFile) this.forgetUpload("dataset", file)
    if (sameFile && resumeInfo.complete && Number(resumeInfo.size) === file.size) {
      this.fuId = resumeInfo.fu_id
      this.updateTransferProgress(100, `${this.formatBytes(file.size)} (already uploaded)`)
      const result = await this.queueCheckOnUpload(resumeInfo.fu_id)
      this.hideTransferProgress()
      this.updateProgress(5, "File already uploaded. Queueing validation...")
      return result
    }
    if (sameFile && !resumeInfo.complete) {
      this.fuId = resumeInfo.fu_id
      const uploadedSize = resumeInfo.size || 0
      startChunkIndex = Math.floor(uploadedSize / chunkSize)
      if (startChunkIndex >= totalChunks) {
        startChunkIndex = totalChunks - 1
      }
    } else {
      this.fuId = null
    }

    let resyncs = 0
    for (let chunkIndex = startChunkIndex; chunkIndex < totalChunks; chunkIndex += 1) {
      const start = chunkIndex * chunkSize
      const end = Math.min(start + chunkSize, file.size)
      const chunk = file.slice(start, end)
      let result
      try {
        result = await this.uploadChunk(chunk, chunkIndex, totalChunks, file.size)
      } catch (error) {
        if (!this.canResendFrom(error, resyncs)) throw error
        resyncs += 1
        if (error.fuId) this.fuId = error.fuId
        chunkIndex = error.resumeChunkIndex - 1
        continue
      }

      if (result.fu_id && String(result.fu_id) !== String(this.fuId)) this.recordUpload("dataset", file, result.fu_id)
      if (result.fu_id) this.fuId = result.fu_id

      const uploadedSize = result.uploaded_size || end
      const pct = Math.round((uploadedSize / file.size) * 100)
      this.updateTransferProgress(
        pct,
        `${this.formatBytes(uploadedSize)} / ${this.formatBytes(file.size)}`
      )

      if (result.complete && result.task_id) {
        this.hideTransferProgress()
        this.updateProgress(5, "Upload completed. Queueing validation...")
        return result
      }
    }

    throw new Error("Upload finished without validation task id")
  }

  // The fragments file goes first (often several GB, same chunked upload); the dataset upload then names it
  // (fragments_fu_id) and its last chunk queues the check of both. Returns the fragments upload id.
  async uploadFragmentsWithProgress() {
    const file = this.fragmentsFile
    const chunkSize = this.chunkSizeValue
    const totalChunks = Math.max(1, Math.ceil(file.size / chunkSize))
    let fuId = null
    let startChunkIndex = 0

    // Reuse or resume only the upload recorded for this very file; otherwise it is sent again.
    const recordedId = this.recordedUploadId("fragments", file)
    const resumeInfo = recordedId
      ? await this.checkUploadStatus(file.name, { fuId: recordedId, extra: { compliance_input: "fragments" } })
      : null
    if (this.isRecordedUpload(resumeInfo, recordedId, file)) {
      if (resumeInfo.complete && Number(resumeInfo.size) === file.size) {
        this.updateTransferProgress(100, `${this.formatBytes(file.size)} (already uploaded)`)
        return resumeInfo.fu_id
      }
      fuId = resumeInfo.fu_id
      startChunkIndex = Math.min(Math.floor((resumeInfo.size || 0) / chunkSize), totalChunks - 1)
    } else if (resumeInfo) {
      this.forgetUpload("fragments", file)
    }

    let resyncs = 0
    for (let chunkIndex = startChunkIndex; chunkIndex < totalChunks; chunkIndex += 1) {
      const start = chunkIndex * chunkSize
      const end = Math.min(start + chunkSize, file.size)
      let result
      try {
        result = await this.uploadChunk(file.slice(start, end), chunkIndex, totalChunks, file.size, {
          file,
          fuId,
          extra: { compliance_input: "fragments" }
        })
      } catch (error) {
        if (!this.canResendFrom(error, resyncs)) throw error
        resyncs += 1
        if (error.fuId) fuId = error.fuId
        chunkIndex = error.resumeChunkIndex - 1
        continue
      }
      if (result.fu_id && String(result.fu_id) !== String(fuId)) this.recordUpload("fragments", file, result.fu_id)
      if (result.fu_id) fuId = result.fu_id

      const uploadedSize = result.uploaded_size || end
      const pct = Math.round((uploadedSize / file.size) * 100)
      this.updateTransferProgress(pct, `${this.formatBytes(uploadedSize)} / ${this.formatBytes(file.size)}`)

      if (result.complete && result.fu_id) return result.fu_id
    }

    throw new Error("Fragments file upload did not complete")
  }

  // The server answers 409 with resume_chunk_index when a chunk arrives after a gap (an earlier one was lost): the
  // upload goes on from that chunk, a few times at most.
  canResendFrom(error, resyncs) {
    return Number.isInteger(error.resumeChunkIndex) && error.resumeChunkIndex >= 0 && resyncs < MAX_UPLOAD_RESYNCS
  }

  // The upload this browser recorded for a file of this kind ("dataset" or "fragments"), or null.
  recordedUploadId(kind, file) {
    const key = this.uploadRecordKey(kind, file)
    return this.readRecordedUploads().find((entry) => entry.key === key)?.fuId || null
  }

  recordUpload(kind, file, fuId) {
    const key = this.uploadRecordKey(kind, file)
    const entries = this.readRecordedUploads().filter((entry) => entry.key !== key)
    if (fuId) entries.unshift({ key, fuId: String(fuId) })
    try {
      window.localStorage.setItem(UPLOADS_STORAGE_KEY, JSON.stringify(entries.slice(0, MAX_RECORDED_UPLOADS)))
    } catch (_error) {
      // Storage disabled or full: the next run sends the file again.
    }
  }

  forgetUpload(kind, file) {
    this.recordUpload(kind, file, null)
  }

  uploadRecordKey(kind, file) {
    return [kind, file.name, file.size, file.lastModified].join("|")
  }

  readRecordedUploads() {
    try {
      const entries = JSON.parse(window.localStorage.getItem(UPLOADS_STORAGE_KEY) || "[]")
      return Array.isArray(entries) ? entries.filter((entry) => entry && typeof entry.key === "string" && entry.fuId) : []
    } catch (_error) {
      return []
    }
  }

  // The server's answer is about the recorded upload, which still holds this file's name and size.
  isRecordedUpload(resumeInfo, recordedId, file) {
    return Boolean(resumeInfo && resumeInfo.exists && recordedId && String(resumeInfo.fu_id) === String(recordedId) &&
      resumeInfo.filename === this.storedUploadName(file.name) && Number(resumeInfo.total_size) === file.size)
  }

  // The name the server keeps for an upload (FusController#upload_chunk strips these characters).
  storedUploadName(name) {
    return (name || "").replace(/[()[\]#?$]/g, "")
  }

  async checkUploadStatus(filename, { fuId = this.fuId, extra = null } = {}) {
    const params = new URLSearchParams({ filename })
    if (fuId) params.append("fu_id", fuId)
    if (extra) Object.entries(extra).forEach(([key, value]) => params.append(key, value))
    if (this.hasUploadTypeNameValue) {
      params.append("upload_type_name", this.uploadTypeNameValue)
    }

    const token = document.querySelector("[name='csrf-token']")?.content
    const response = await fetch(`/fus/upload_status?${params.toString()}`, {
      method: "GET",
      headers: {
        "X-CSRF-Token": token,
        Accept: "application/json"
      }
    })

    if (!response.ok) return null
    return response.json()
  }

  // Without options: a chunk of the dataset, naming the uploaded fragments file when there is one.
  async uploadChunk(chunk, chunkIndex, totalChunks, fileSize, { file = this.file, fuId = this.fuId, extra = null } = {}) {
    const form = new FormData()
    form.append("chunk", chunk)
    form.append("chunk_index", chunkIndex)
    form.append("total_chunks", totalChunks)
    form.append("file_size", fileSize)
    form.append("filename", file.name)
    form.append("schema_id", this.schemaSelectTarget.value)
    if (this.hasUploadTypeNameValue) {
      form.append("upload_type_name", this.uploadTypeNameValue)
    }
    if (fuId) form.append("fu_id", fuId)
    if (extra) {
      Object.entries(extra).forEach(([key, value]) => form.append(key, value))
    } else if (this.fragmentsFile && this.fragmentsFuId) {
      form.append("fragments_fu_id", this.fragmentsFuId)
    }

    return this.postUploadForm("/fus/upload_chunk", form)
  }

  // A new check on a dataset already uploaded whole, naming the uploaded fragments file when there is one.
  async queueCheckOnUpload(fuId) {
    const form = new FormData()
    form.append("fu_id", fuId)
    form.append("schema_id", this.schemaSelectTarget.value)
    if (this.hasUploadTypeNameValue) {
      form.append("upload_type_name", this.uploadTypeNameValue)
    }
    if (this.fragmentsFile && this.fragmentsFuId) {
      form.append("fragments_fu_id", this.fragmentsFuId)
    }
    return this.postUploadForm("/fus/queue_compliance_check", form)
  }

  async postUploadForm(url, form) {
    const token = document.querySelector("[name='csrf-token']")?.content
    const response = await fetch(url, {
      method: "POST",
      headers: { "X-CSRF-Token": token },
      body: form
    })

    const payload = await response.json().catch(() => ({}))
    if (!response.ok) {
      if (response.status === 409 && Number.isInteger(payload.resume_chunk_index)) {
        const err = new Error(payload.error || "Upload out of sync")
        err.resumeChunkIndex = payload.resume_chunk_index
        err.fuId = payload.fu_id
        throw err
      }
      if (payload.error_code === "unsupported_file_format") {
        const err = new Error(payload.error || "Unsupported file format")
        err.unsupportedFormat = true
        throw err
      }
      throw new Error(payload.error || "Unable to queue validation")
    }
    return payload
  }

  async parseJsonResponse(response) {
    const text = await response.text()
    if (!text) return {}
    try {
      return JSON.parse(text)
    } catch (_error) {
      throw new Error(text.slice(0, 200).trim() || "Unexpected server response")
    }
  }

  async queueFromUrl() {
    const token = document.querySelector("[name='csrf-token']")?.content
    const form = new FormData()
    form.append("source", "url")
    form.append("data_url", this.urlValue)
    form.append("schema_id", this.schemaSelectTarget.value)
    if (this.fragmentsUrlValue) form.append("fragments_url", this.fragmentsUrlValue)

    const response = await fetch("/compliance/file-check", {
      method: "POST",
      headers: { "X-CSRF-Token": token, Accept: "application/json" },
      body: form
    })
    const payload = await this.parseJsonResponse(response)
    if (!response.ok) {
      if (payload.error_code === "unsupported_file_format") {
        const err = new Error(payload.error || "Unsupported file format")
        err.unsupportedFormat = true
        throw err
      }
      throw new Error(payload.error || "Unable to queue validation")
    }
    return payload
  }

  subscribeToTask(taskId) {
    if (this.subscription) this.subscription.unsubscribe()
    this.subscription = consumer.subscriptions.create(
      { channel: "IsolatedComplianceChannel", task_id: taskId },
      {
        received: (data) => this.handleUpdate(data)
      }
    )
    this.checkTaskStatus(taskId)
    this.startStatusPoll(taskId)
  }

  statusUrl(taskId) {
    return this.statusUrlTemplateValue.replace("__TASK_ID__", encodeURIComponent(taskId))
  }

  async checkTaskStatus(taskId) {
    if (!taskId || taskId !== this.taskId) return

    try {
      const token = document.querySelector("[name='csrf-token']")?.content
      const response = await fetch(this.statusUrl(taskId), {
        method: "GET",
        headers: {
          "X-CSRF-Token": token,
          Accept: "application/json"
        }
      })
      if (!response.ok) return

      const data = await response.json()
      this.handleUpdate(data)
    } catch (_error) {
      // Polling will retry.
    }
  }

  startStatusPoll(taskId) {
    this.stopStatusPoll()
    this.statusPollInterval = setInterval(() => {
      if (taskId !== this.taskId) {
        this.stopStatusPoll()
        return
      }
      this.checkTaskStatus(taskId)
    }, 2000)
  }

  stopStatusPoll() {
    if (!this.statusPollInterval) return
    clearInterval(this.statusPollInterval)
    this.statusPollInterval = null
  }

  handleUpdate(data) {
    if (!data) return
    if (data.fu_id) this.fuId = data.fu_id
    if (data.status === "downloading") {
      // "Downloading fragments file..." after the dataset when a fragments file URL was given.
      this.showTransferProgress(data.message || "Downloading file...")
      this.updateTransferProgress(
        data.transfer_progress,
        this.transferProgressDetailText(data)
      )
      return
    }
    if (data.status === "queued") {
      this.hideTransferProgress()
      this.updateProgress(data.progress || 5, data.message || "Validation queued...")
      return
    }
    if (data.status === "progress" || data.status === "started") {
      this.hideTransferProgress()
      const message = this.progressMessage(data)
      this.updateProgress(data.progress || 5, message)
      return
    }
    if (data.status === "completed") {
      this.stopStatusPoll()
      const valid = data.result?.valid
      const title = valid
        ? "Validation complete: Compliant"
        : "Validation complete: Not compliant"
      this.finishProgress(title, valid ? "success" : "warning")
      this.restoreStatusText()
      this.renderResult(data.result, {
        showResultBanner: true,
        revealResultWrap: true
      })
      this.renderSharePanel(data.check_id)
      if (data.result?.schema_id && this.hasSchemaIdValue) {
        this.schemaIdValue = data.result.schema_id
      }
      this.runButtonTarget.disabled = false
      return
    }
    if (data.status === "failed") {
      this.stopStatusPoll()
      this.hideTransferProgress()
      if (data.error_code === "unsupported_file_format") {
        this.showUnsupportedFormatError()
      } else {
        this.setStatusMessage(`Error: ${data.message || data.error || "Validation failed"}`)
      }
      this.finishProgress(data.message || "Validation failed", "error")
      this.restoreStatusText()
      this.runButtonTarget.disabled = false
    }
  }

  // Share link panel of the stored check (compliance-share-link controller); hidden when the check id is unknown.
  renderSharePanel(checkId) {
    if (!this.hasShareWrapTarget || !this.hasShareTemplateTarget) return

    this.shareWrapTarget.replaceChildren()
    this.shareWrapTarget.classList.toggle("hidden", !checkId)
    if (!checkId) return

    const panel = this.shareTemplateTarget.content.firstElementChild.cloneNode(true)
    panel.dataset.complianceShareLinkEndpointValue = `/standalone_compliance_checks/${encodeURIComponent(checkId)}/share`
    this.shareWrapTarget.appendChild(panel)
  }

  transferProgressDetailText(data) {
    const downloaded = Number(data.transfer_downloaded) || 0
    const total = Number(data.transfer_total) || 0
    if (total > 0) {
      const pct = data.transfer_progress != null
        ? data.transfer_progress
        : Math.round((downloaded / total) * 100)
      return `${pct}% (${this.formatBytes(downloaded)} / ${this.formatBytes(total)})`
    }
    if (downloaded > 0) {
      return this.formatBytes(downloaded)
    }
    return ""
  }

  showTransferProgress(label) {
    if (!this.hasTransferProgressWrapTarget) return
    this.currentTransferProgress = 0
    this.transferProgressWrapTarget.classList.remove("hidden")
    if (this.hasTransferProgressLabelTarget) {
      this.transferProgressLabelTarget.textContent = label
    }
    if (this.hasTransferProgressBarTarget) {
      this.transferProgressBarTarget.style.width = "0%"
    }
    if (this.hasTransferProgressDetailTarget) {
      this.transferProgressDetailTarget.textContent = ""
    }
  }

  updateTransferProgress(value, detail = "") {
    if (!this.hasTransferProgressWrapTarget) return

    const hasPercent = value != null && !Number.isNaN(Number(value))
    const nextValue = hasPercent
      ? Math.max(0, Math.min(100, Math.round(Number(value))))
      : null

    if (nextValue != null) {
      this.currentTransferProgress = Math.max(this.currentTransferProgress || 0, nextValue)
      if (this.hasTransferProgressBarTarget) {
        this.transferProgressBarTarget.classList.remove("animate-pulse")
        this.transferProgressBarTarget.style.width = `${this.currentTransferProgress}%`
      }
    } else if (this.hasTransferProgressBarTarget) {
      this.transferProgressBarTarget.style.width = "0%"
      this.transferProgressBarTarget.classList.remove("animate-pulse")
    }

    if (this.hasTransferProgressDetailTarget) {
      this.transferProgressDetailTarget.textContent = detail
    }
  }

  hideTransferProgress() {
    if (!this.hasTransferProgressWrapTarget) return
    this.transferProgressWrapTarget.classList.add("hidden")
    if (this.hasTransferProgressBarTarget) {
      this.transferProgressBarTarget.style.width = "0%"
      this.transferProgressBarTarget.classList.remove("animate-pulse")
    }
    if (this.hasTransferProgressDetailTarget) {
      this.transferProgressDetailTarget.textContent = ""
    }
    this.currentTransferProgress = 0
  }

  formatBytes(bytes) {
    const value = Number(bytes) || 0
    if (value < 1024) return `${value} B`
    if (value < 1024 * 1024) return `${(value / 1024).toFixed(1)} KB`
    if (value < 1024 * 1024 * 1024) return `${(value / (1024 * 1024)).toFixed(2)} MB`
    return `${(value / (1024 * 1024 * 1024)).toFixed(2)} GB`
  }

  progressMessage(data) {
    const base = data.message || "Running..."
    if (data.current && data.total && !base.includes("(")) {
      return `${base} (${data.current}/${data.total})`
    }
    return base
  }

  updateProgress(value, text) {
    const nextValue = Math.max(0, Math.min(100, value))
    this.currentProgress = Math.max(this.currentProgress || 0, nextValue)
    this.progressBarTarget.style.width = `${this.currentProgress}%`
    if (this.hasProgressDetailTarget) {
      this.progressDetailTarget.classList.remove("hidden")
      this.progressDetailTarget.textContent = text
    }
  }

  clearStatusText() {
    if (!this.hasStatusTextTarget) return
    this.statusTextTarget.classList.add("invisible")
  }

  restoreStatusText() {
    if (!this.hasStatusTextTarget) return
    this.statusTextTarget.classList.remove("invisible")
    if (this.canRun()) {
      this.setStatusMessage("Ready to run validation")
      return
    }
    if (this.sourceUploadTarget.checked) {
      this.setStatusMessage("Waiting for file selection")
      return
    }
    this.setStatusMessage(
      this.urlValue ? "Ready to run validation" : "Enter a download URL"
    )
  }

  finishProgress(title, variant = "info") {
    this.hideTransferProgress()
    this.currentProgress = 100
    this.progressBarTarget.style.width = "100%"
    this.clearProgressDetail()
    this.setProgressSpinner(false)
    this.setProgressTitle(title, { variant })
  }

  clearProgressDetail() {
    if (!this.hasProgressDetailTarget) return
    this.progressDetailTarget.textContent = ""
    this.progressDetailTarget.classList.add("hidden")
  }

  setProgressSpinner(visible) {
    if (!this.hasProgressSpinnerTarget) return
    const el = this.progressSpinnerTarget
    if (visible) {
      el.classList.remove("hidden")
      el.style.removeProperty("display")
    } else {
      el.classList.add("hidden")
      el.style.display = "none"
    }
  }

  setProgressTitle(message, { showSpinner = false, variant = "info" } = {}) {
    this.setProgressSpinner(showSpinner)
    if (!this.hasProgressTitleTarget) return

    const variants = {
      info: ["text-gray-700"],
      success: ["text-green-700"],
      warning: ["text-yellow-700"],
      error: ["text-red-700"]
    }
    this.progressTitleTarget.textContent = message
    this.progressTitleTarget.classList.remove("text-gray-700", "text-green-700", "text-yellow-700", "text-red-700")
    this.progressTitleTarget.classList.add(...(variants[variant] || variants.info))
  }
}

Object.assign(IsolatedComplianceController.prototype, complianceCheckReportMixin)

export default IsolatedComplianceController

