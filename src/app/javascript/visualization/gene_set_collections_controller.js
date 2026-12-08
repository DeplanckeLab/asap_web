import { GeneManager } from "visualization/gene_manager"

export class GeneSetCollectionsController {
  constructor(controller, options = {}) {
    this.controller = controller
    this.options = {
      idPrefix: '',
      root: null,
      enableModuleScoreColoring: true,
      createCollectionType: null,
      ...options
    }
    this.projectIdentifier = this.resolveProjectIdentifier()
    this.selectedCollectionId = null
    this.detailFilterTimer = null
    this.itemsFilterHistory = []
    this.geneSetGenesCache = new Map()
    this.activeGenesPopover = null
    this.geneDetailsModal = null
    this.activeCollectionDownloadMenu = null
    this.editingCollectionId = null
    this.pendingCollectionName = null
    this.pendingCollectionFocusId = null
    this.pendingSave = null
    this.init()
  }

  resolveProjectIdentifier() {
    if (this.controller && typeof this.controller.getProjectIdentifier === 'function') {
      const fromController = this.controller.getProjectIdentifier()
      if (fromController) return fromController
    }
    const pathMatch = window.location.pathname.match(/\/projects\/([^\/]+)/)
    return pathMatch ? pathMatch[1] : null
  }

  elementId(baseId) {
    const prefix = String(this.options.idPrefix || '').trim()
    return prefix ? `${prefix}-${baseId}` : baseId
  }

  findElement(baseId) {
    const id = this.elementId(baseId)
    const root = this.options.root
    if (root && typeof root.querySelector === 'function') {
      return root.querySelector(`#${id}`)
    }
    return document.getElementById(id)
  }

  init() {
    this.filterInput = this.findElement('gene-set-collections-name-filter-input')
    this.listBody = this.findElement('gene-set-collections-table-body')
    this.emptyMessage = this.findElement('gene-set-collections-empty-message')
    this.listView = this.findElement('gene-set-collections-list-view')
    this.detailView = this.findElement('gene-set-collection-detail-view')
    this.detailTitle = this.findElement('gene-set-collection-detail-title')
    this.detailBackBtn = this.findElement('gene-set-collection-back-btn')
    this.itemsFilterInput = this.findElement('gene-set-items-name-filter-input')
    this.itemsFilterHistoryBtn = this.findElement('gene-set-items-filter-history-btn')
    this.itemsCountLabel = this.findElement('gene-set-items-count-label')
    this.itemsList = this.findElement('gene-set-items-list')
    this.itemsEmptyMessage = this.findElement('gene-set-items-empty-message')
    this.addButton = this.findElement('gene-set-collections-add-btn')

    if (!this.listBody || !this.emptyMessage) return

    this.bindListFilter()
    this.bindCollectionRowClicks()
    this.bindBackButton()
    this.bindDetailFilter()
    this.bindFilterHistoryButton()
    this.bindCollectionRenameTriggers()
    this.bindCollectionRenameInputs()
    this.bindDeleteButtons()
    this.bindDownloadButtons()
    this.bindCreateCollectionButton()
    this.applyListFilter()
  }

  bindCreateCollectionButton() {
    const collectionType = String(this.options.createCollectionType || '').trim()
    if (!collectionType || !this.addButton || this.addButton.dataset.heatmapCreateBound === 'true') return
    // When createCollectionType is set, this panel owns the + button (not the import modal).
    this.addButton.dataset.heatmapCreateBound = 'true'
    this.addButton.dataset.geneSetAddBound = 'true'
    this.addButton.addEventListener('click', async (event) => {
      event.preventDefault()
      event.stopPropagation()
      try {
        await this.createEmptyCollection(collectionType)
      } catch (error) {
        alert(error.message || 'Failed to create gene set collection')
      }
    })
  }

  async createEmptyCollection(collectionType) {
    if (!this.projectIdentifier) {
      throw new Error('Project identifier is missing')
    }
    const typeKey = String(collectionType || '').trim()
    if (!typeKey) {
      throw new Error('Collection type is required')
    }
    const defaultName = typeKey === 'from_heatmap' ? 'Heatmap selection' : 'Gene set collection'
    const name = window.prompt('Name for the new gene set collection:', defaultName)
    if (name === null) return
    const cleanName = String(name || '').trim()
    if (!cleanName) {
      throw new Error('Collection name is required')
    }

    const csrfToken = document.querySelector('meta[name="csrf-token"]')?.getAttribute('content')
    const headers = {
      'Content-Type': 'application/json',
      Accept: 'application/json'
    }
    if (csrfToken) headers['X-CSRF-Token'] = csrfToken

    const response = await fetch(`/projects/${encodeURIComponent(this.projectIdentifier)}/create_gene_set_collection`, {
      method: 'POST',
      credentials: 'same-origin',
      headers,
      body: JSON.stringify({
        name: cleanName,
        collection_type: typeKey
      })
    })
    const payload = await response.json()
    if (!response.ok || payload.status !== 'ok') {
      throw new Error(payload.message || 'Failed to create gene set collection')
    }
    if (payload.collection) {
      this.upsertCollectionFromPayload(payload.collection)
    }
  }

  escapeHtml(value) {
    return String(value || '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;')
  }

  sanitizeCheckpointDomIdPart(value) {
    return String(value || '')
      .replace(/[^A-Za-z0-9\-_:]/g, '_')
      .replace(/_+/g, '_')
      .replace(/^_+|_+$/g, '') || 'item'
  }

  buildCollectionRowElementId(collectionId) {
    return `gene-set-collection-row-${this.sanitizeCheckpointDomIdPart(collectionId)}`
  }

  buildCollectionItemRowElementId(itemId) {
    return `gene-set-item-row-${this.sanitizeCheckpointDomIdPart(itemId)}`
  }

  isRenameableCollection(collectionId, isCustom, isLocked = false) {
    return isCustom === true && isLocked !== true && String(collectionId || '').startsWith('local_collection:')
  }

  renderCollectionLabelHtml(collectionId, label, { isRenameable = false, isEditingName = false, typeLabel = '', typeIcon = '', typeIconColor = '' } = {}) {
    const normalizedTypeIcon = String(typeIcon || '').trim()
    const iconHtml = normalizedTypeIcon.toUpperCase() === 'DE'
      ? '<span style="font-size:10px;font-weight:700;line-height:1;">DE</span>'
      : (normalizedTypeIcon.length > 0
        ? `<i class="${this.escapeHtml(normalizedTypeIcon)}" style="font-size:10px;"></i>`
        : '<i class="fas fa-layer-group" style="font-size:10px;"></i>')
    const iconColor = String(typeIconColor || '').trim() || '#6b7280'
    const typeTitle = String(typeLabel || '').trim() || 'Collection type'

    if (isEditingName) {
      return `
        <div style="display:flex;align-items:center;gap:4px;min-width:0;">
          <span title="${this.escapeHtml(typeTitle)}"
                aria-label="${this.escapeHtml(typeTitle)}"
                style="display:inline-flex;align-items:center;justify-content:center;width:16px;height:16px;color:${this.escapeHtml(iconColor)};flex:0 0 auto;">${iconHtml}</span>
          <input type="text"
                 data-role="collection-name-input"
                 data-collection-id="${collectionId}"
                 value="${this.escapeHtml(label)}"
                 style="width:100%;padding:2px 6px;border:1px solid #93c5fd;border-radius:4px;font-size:13px;font-weight:600;color:#111827;line-height:1.2;background:#ffffff;" />
        </div>
      `
    }
    if (isRenameable) {
      return `
        <div style="display:flex;align-items:center;gap:4px;min-width:0;">
          <span title="${this.escapeHtml(typeTitle)}"
                aria-label="${this.escapeHtml(typeTitle)}"
                style="display:inline-flex;align-items:center;justify-content:center;width:16px;height:16px;color:${this.escapeHtml(iconColor)};flex:0 0 auto;">${iconHtml}</span>
          <span style="display:block;max-width:calc(100% - 40px);min-width:0;font-size:13px;font-weight:600;color:#111827;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;line-height:1.2;">${this.escapeHtml(label)}</span>
          <button type="button"
                  data-gene-set-collection-rename-trigger="true"
                  data-collection-id="${collectionId}"
                  style="display:inline-flex;align-items:center;justify-content:center;width:16px;height:16px;color:#374151;background:none;border:none;cursor:pointer;padding:0;flex:0 0 auto;"
                  title="Rename imported gene set collection"
                  aria-label="Rename imported gene set collection">
            <i class="fas fa-pen" style="font-size:9px;"></i>
          </button>
        </div>
      `
    }
    return `
      <div style="display:flex;align-items:center;gap:4px;min-width:0;">
        <span title="${this.escapeHtml(typeTitle)}"
              aria-label="${this.escapeHtml(typeTitle)}"
              style="display:inline-flex;align-items:center;justify-content:center;width:16px;height:16px;color:${this.escapeHtml(iconColor)};flex:0 0 auto;">${iconHtml}</span>
        <div style="font-size:13px;font-weight:600;color:#111827;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;line-height:1.2;min-width:0;">${this.escapeHtml(label)}</div>
      </div>
    `
  }

  renderCollectionActionsHtml(collectionId, label, { isCustom = false, isImportPending = false, isLocked = false } = {}) {
    if (isImportPending) {
      return `
        <span style="display:inline-flex;align-items:center;justify-content:center;width:20px;height:20px;color:#6b7280;" title="Saving in progress">
          <i class="fas fa-spinner fa-spin" style="font-size:12px;"></i>
        </span>
      `
    }

    return `
      ${isLocked ? `
      <span style="display:inline-flex;align-items:center;justify-content:center;width:20px;height:20px;color:#6b7280;background:none;border:none;padding:0;"
            title="Created before publication; cannot be modified"
            aria-label="Created before publication; cannot be modified">
        <i class="fas fa-lock" style="font-size:12px;"></i>
      </span>
      ` : ''}
      ${isCustom && !isLocked ? `
      <button type="button"
              data-gene-set-delete-btn="true"
              data-collection-id="${collectionId}"
              style="display:inline-flex;align-items:center;justify-content:center;width:20px;height:20px;color:#dc2626;background:none;border:none;cursor:pointer;padding:0;"
              title="Delete custom gene set collection"
              aria-label="Delete custom gene set collection">
        <i class="fas fa-trash" style="font-size:12px;"></i>
      </button>
      ` : ''}
      <button type="button"
              data-gene-set-download-btn="true"
              data-collection-id="${collectionId}"
              data-collection-label="${this.escapeHtml(label)}"
              style="display:inline-flex;align-items:center;justify-content:center;width:20px;height:20px;padding:0;color:#374151;background:none;border:1px solid #d1d5db;border-radius:4px;cursor:pointer;line-height:1;margin-left:4px;"
              title="Download gene set collection"
              aria-label="Download gene set collection">
        <i class="fas fa-download" style="font-size:11px;"></i>
      </button>
    `
  }

  confirmDestructiveAction(message) {
    return new Promise((resolve) => {
      const overlay = document.createElement('div')
      overlay.style.position = 'fixed'
      overlay.style.inset = '0'
      overlay.style.background = 'rgba(17, 24, 39, 0.35)'
      overlay.style.zIndex = '7000'
      overlay.style.display = 'flex'
      overlay.style.alignItems = 'center'
      overlay.style.justifyContent = 'center'
      overlay.style.padding = '16px'

      const dialog = document.createElement('div')
      dialog.setAttribute('role', 'dialog')
      dialog.setAttribute('aria-modal', 'true')
      dialog.style.width = '100%'
      dialog.style.maxWidth = '420px'
      dialog.style.background = '#ffffff'
      dialog.style.border = '1px solid #e5e7eb'
      dialog.style.borderRadius = '8px'
      dialog.style.boxShadow = '0 18px 38px rgba(15, 23, 42, 0.2)'
      dialog.style.padding = '14px'

      const body = document.createElement('div')
      body.style.fontSize = '14px'
      body.style.color = '#111827'
      body.style.marginBottom = '12px'
      body.textContent = String(message || 'Are you sure?')

      const actions = document.createElement('div')
      actions.style.display = 'flex'
      actions.style.justifyContent = 'flex-end'
      actions.style.gap = '8px'

      const cancelButton = document.createElement('button')
      cancelButton.type = 'button'
      cancelButton.textContent = 'Cancel'
      cancelButton.style.padding = '6px 10px'
      cancelButton.style.fontSize = '12px'
      cancelButton.style.border = '1px solid #d1d5db'
      cancelButton.style.borderRadius = '6px'
      cancelButton.style.background = '#ffffff'
      cancelButton.style.color = '#374151'
      cancelButton.style.cursor = 'pointer'

      const confirmButton = document.createElement('button')
      confirmButton.type = 'button'
      confirmButton.textContent = 'Delete'
      confirmButton.style.padding = '6px 10px'
      confirmButton.style.fontSize = '12px'
      confirmButton.style.border = '1px solid #dc2626'
      confirmButton.style.borderRadius = '6px'
      confirmButton.style.background = '#dc2626'
      confirmButton.style.color = '#ffffff'
      confirmButton.style.cursor = 'pointer'

      let closed = false
      const close = (result) => {
        if (closed) return
        closed = true
        document.removeEventListener('keydown', onKeyDown)
        overlay.remove()
        resolve(result)
      }
      const onKeyDown = (event) => {
        if (event.key === 'Escape') {
          event.preventDefault()
          close(false)
        }
      }

      cancelButton.addEventListener('click', () => close(false))
      confirmButton.addEventListener('click', () => close(true))
      overlay.addEventListener('click', (event) => {
        if (event.target === overlay) close(false)
      })

      actions.appendChild(cancelButton)
      actions.appendChild(confirmButton)
      dialog.appendChild(body)
      dialog.appendChild(actions)
      overlay.appendChild(dialog)
      document.body.appendChild(overlay)
      document.addEventListener('keydown', onKeyDown)
      confirmButton.focus()
    })
  }

  applyListFilter() {
    const query = (this.filterInput?.value || '').trim().toLowerCase()
    const rows = Array.from(this.listBody.querySelectorAll('[data-gene-set-collection-row="true"]'))
    let visibleCount = 0

    rows.forEach((row) => {
      const name = (row.dataset.collectionName || '').toLowerCase()
      const isVisible = query === '' || name.includes(query)
      row.style.display = isVisible ? 'flex' : 'none'
      if (isVisible) visibleCount += 1
    })

    this.emptyMessage.style.display = visibleCount === 0 ? 'block' : 'none'
  }

  bindListFilter() {
    if (!this.filterInput || this.filterInput.dataset.bound === 'true') return
    this.filterInput.dataset.bound = 'true'
    this.filterInput.addEventListener('input', () => this.applyListFilter())
  }

  renderCollectionItems(items) {
    if (!this.itemsList || !this.itemsEmptyMessage) return

    if (!Array.isArray(items) || items.length === 0) {
      this.closeGeneSetGenesPopover()
      this.itemsList.innerHTML = ''
      this.itemsEmptyMessage.style.display = 'block'
      return
    }

    this.itemsEmptyMessage.style.display = 'none'
    this.itemsList.innerHTML = items.map((item) => {
      const rawName = typeof item.name === 'string' ? item.name.trim() : ''
      const titleHtml = rawName
        ? this.escapeHtml(rawName)
        : '<span style="font-style:italic;">Unnamed Gene Set</span>'
      const totalGenes = Number(item.gene_count || 0)
      const inDatasetGenes = Number(item.in_dataset_count || 0)
      const geneLabel = totalGenes === 1 ? 'gene' : 'genes'
      const isPending = item.pending === true
      const countLabel = isPending
        ? (totalGenes > 0 ? `Saving (${totalGenes} ${geneLabel})...` : 'Saving...')
        : `${inDatasetGenes} / ${totalGenes} ${geneLabel} in dataset`
      const itemId = String(item.id || '').trim()
      const canColor = this.options.enableModuleScoreColoring !== false
        && !isPending
        && item.supports_module_score !== false
      const canDelete = !isPending && item.deletable === true
      let createdAtLabel = ''
      if (!isPending && item.created_at) {
        const parsedDate = new Date(item.created_at)
        if (!Number.isNaN(parsedDate.getTime())) {
          createdAtLabel = parsedDate.toLocaleString()
        }
      }
      const identifierRaw = String(item.identifier || '').trim()
      const identifierLabel = this.escapeHtml(identifierRaw || '-')
      const identifierUrl = String(item.identifier_url || '').trim()
      const identifierHtml = identifierUrl
        ? `<a href="${this.escapeHtml(identifierUrl)}" target="_blank" rel="noopener noreferrer"
              style="color:#2563eb;text-decoration:underline;"
              onclick="event.stopPropagation()"
              title="Open ontology term">${identifierLabel}</a>`
        : identifierLabel
      const isObsolete = item.obsolete === true
      const replacedByIdentifier = String(item.replaced_by_identifier || '').trim()
      const replacedByItemId = String(item.replaced_by_item_id || '').trim()
      const replacedByName = String(item.replaced_by_name || '').trim()
      const replacedByUrl = String(item.replaced_by_url || '').trim()
      let obsoleteLine = ''
      if (isObsolete) {
        let replacementHtml = ''
        if (replacedByIdentifier) {
          const replacedLabel = this.escapeHtml(replacedByIdentifier)
          if (replacedByItemId) {
            const title = replacedByName
              ? `${replacedByIdentifier} ${replacedByName}`
              : replacedByIdentifier
            replacementHtml = `<span style="color:#6b7280;">Replaced by</span>
              <button type="button"
              data-gene-set-replaced-by-btn="true"
              data-gene-set-item-id="${this.escapeHtml(replacedByItemId)}"
              data-gene-set-identifier="${this.escapeHtml(replacedByIdentifier)}"
              style="border:none;background:none;padding:0;margin:0;color:#b91c1c;font-size:11px;line-height:1.2;cursor:pointer;text-decoration:underline;"
              title="${this.escapeHtml(title)}"
              onclick="event.stopPropagation()">${replacedLabel}</button>`
          } else if (replacedByUrl) {
            replacementHtml = `<span style="color:#6b7280;">Replaced by
              <a href="${this.escapeHtml(replacedByUrl)}" target="_blank" rel="noopener noreferrer"
                 style="color:#b91c1c;text-decoration:underline;"
                 onclick="event.stopPropagation()"
                 title="Open ontology term">${replacedLabel}</a>
              (not in this collection)</span>`
          } else {
            replacementHtml = `<span style="color:#6b7280;">Replaced by <span style="color:#b91c1c;">${replacedLabel}</span> (not in this collection)</span>`
          }
        }
        obsoleteLine = `<div style="font-size:11px;line-height:1.2;margin-top:2px;display:flex;align-items:center;gap:6px;flex-wrap:wrap;">
          <span title="Not in latest Ensembl" style="display:inline-flex;align-items:center;padding:1px 6px;border-radius:999px;background:#fee2e2;color:#b91c1c;font-weight:600;cursor:help;">Obsolete</span>
          ${replacementHtml}
        </div>`
      }

      const metaLine = isPending
        ? `<div style="font-size:11px;color:#6b7280;line-height:1.2;margin-top:2px;">${countLabel}</div>`
        : `<div style="font-size:11px;color:#6b7280;line-height:1.2;margin-top:2px;">
              ${identifierHtml} |
              <button type="button"
                      data-gene-set-genes-preview-btn="true"
                      data-gene-set-item-id="${itemId}"
                      style="border:none;background:none;padding:0;margin:0;color:#6b7280;font-size:11px;line-height:1.2;cursor:pointer;text-decoration:none;transition:color 0.15s;"
                      title="Show genes in dataset"
                      onmouseover="this.style.color='#2563eb'"
                      onmouseout="this.style.color='#6b7280'"
                      onclick="event.stopPropagation()">
                ${countLabel}
              </button>
            </div>`

      return `
        <div id="${this.buildCollectionItemRowElementId(itemId)}"
             data-gene-set-item-row="true"
             data-gene-set-item-id="${itemId}"
             data-gene-set-identifier="${this.escapeHtml(identifierRaw)}"
             data-gene-set-item-pending="${isPending ? 'true' : 'false'}"
             style="width:100%;display:flex;align-items:center;justify-content:space-between;padding:5px 8px;background-color:white;border-radius:6px;border:1px solid #e5e7eb;cursor:${isPending ? 'default' : 'pointer'};gap:8px;${isPending ? 'opacity:0.85;' : ''}">
          <div style="flex:1;min-width:0;">
            <div style="font-size:13px;font-weight:600;color:#111827;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;line-height:1.2;">
              ${titleHtml}
            </div>
            ${metaLine}
            ${obsoleteLine}
            ${createdAtLabel ? `<div style="font-size:11px;color:#6b7280;line-height:1.2;margin-top:2px;">Created: ${this.escapeHtml(createdAtLabel)}</div>` : ''}
          </div>
          <div style="display:flex;align-items:center;justify-content:flex-end;flex:0 0 auto;">
            ${isPending ? `
            <span style="display:inline-flex;align-items:center;justify-content:center;width:20px;height:20px;color:#6b7280;" title="Saving gene set">
              <i class="fas fa-spinner fa-spin" style="font-size:12px;"></i>
            </span>
            ` : `
            ${canColor ? `
            <button class="gene-set-color-btn"
                    data-action="click->visualization#geneSetWaterDropClicked"
                    data-gene-set-item-id="${itemId}"
                    data-gene-set-name="${this.escapeHtml(rawName || 'Unnamed Gene Set')}"
                    data-active="false"
                    style="padding:4px;color:#9ca3af;background:none;border:none;border-radius:4px;cursor:pointer;transition:all 0.2s;"
                    onmouseover="if(this.dataset.active !== 'true') { this.style.color='#6b7280'; this.style.backgroundColor='#f3f4f6'; }"
                    onmouseout="if(this.dataset.active !== 'true') { this.style.color='#9ca3af'; this.style.backgroundColor=''; }"
                    title="Color by gene set expression"
                    onclick="event.stopPropagation()">
              <i class="fas fa-palette" style="font-size:16px;"></i>
            </button>
            ` : ''}
            ${canDelete ? `
            <button type="button"
                    data-manual-gene-set-delete-btn="true"
                    data-gene-set-item-id="${itemId}"
                    style="display:inline-flex;align-items:center;justify-content:center;width:20px;height:20px;color:#dc2626;background:none;border:none;cursor:pointer;padding:0;margin-left:4px;"
                    title="Delete gene set"
                    onclick="event.stopPropagation()">
              <i class="fas fa-trash" style="font-size:12px;"></i>
            </button>
            ` : ''}
            `}
          </div>
        </div>
      `
    }).join('')

    this.bindGeneSetItemClicks()
    this.bindGeneSetCountPreviewButtons()
    this.bindManualGeneSetDeleteButtons()
    this.bindReplacedByButtons()
  }

  bindReplacedByButtons() {
    if (!this.itemsList) return
    this.itemsList.querySelectorAll('[data-gene-set-replaced-by-btn="true"]').forEach((button) => {
      if (button.dataset.boundReplacedBy === 'true') return
      button.dataset.boundReplacedBy = 'true'
      button.addEventListener('click', async (event) => {
        event.preventDefault()
        event.stopPropagation()
        const targetItemId = String(button.dataset.geneSetItemId || '').trim()
        const targetIdentifier = String(button.dataset.geneSetIdentifier || '').trim()
        if (!targetItemId && !targetIdentifier) return

        const sourceRow = button.closest('[data-gene-set-item-row="true"]')
        const sourceItemId = String(sourceRow?.dataset.geneSetItemId || '').trim()
        const sourceIdentifier = String(sourceRow?.dataset.geneSetIdentifier || '').trim()

        let row = targetItemId
          ? this.itemsList.querySelector(`[data-gene-set-item-row="true"][data-gene-set-item-id="${CSS.escape(targetItemId)}"]`)
          : null
        if (!row && targetIdentifier && this.itemsFilterInput) {
          await this.applyAutoItemsFilter(targetIdentifier, {
            focusItemId: sourceItemId,
            focusIdentifier: sourceIdentifier
          })
          row = this.itemsList.querySelector(`[data-gene-set-item-row="true"][data-gene-set-identifier="${CSS.escape(targetIdentifier)}"]`)
            || this.itemsList.querySelector(`[data-gene-set-item-row="true"][data-gene-set-item-id="${CSS.escape(targetItemId)}"]`)
        }
        if (!row) return
        this.highlightGeneSetItemRow(row)
        row.click()
      })
    })
  }

  highlightGeneSetItemRow(row) {
    if (!row) return
    row.scrollIntoView({ block: 'nearest', behavior: 'smooth' })
    row.style.outline = '2px solid #fca5a5'
    window.setTimeout(() => { row.style.outline = '' }, 1200)
  }

  findGeneSetItemRow({ itemId = '', identifier = '' } = {}) {
    if (!this.itemsList) return null
    const id = String(itemId || '').trim()
    const ident = String(identifier || '').trim()
    if (id) {
      const byId = this.itemsList.querySelector(`[data-gene-set-item-row="true"][data-gene-set-item-id="${CSS.escape(id)}"]`)
      if (byId) return byId
    }
    if (ident) {
      return this.itemsList.querySelector(`[data-gene-set-item-row="true"][data-gene-set-identifier="${CSS.escape(ident)}"]`)
    }
    return null
  }

  async applyAutoItemsFilter(nextQuery, focus = {}) {
    if (!this.itemsFilterInput || !this.selectedCollectionId) return
    const nextValue = String(nextQuery || '')
    const currentValue = String(this.itemsFilterInput.value || '')
    if (currentValue === nextValue) {
      await this.fetchCollectionItems(this.selectedCollectionId, nextValue)
      return
    }
    this.itemsFilterHistory.push({
      query: currentValue,
      focusItemId: String(focus.focusItemId || '').trim(),
      focusIdentifier: String(focus.focusIdentifier || '').trim()
    })
    this.itemsFilterInput.value = nextValue
    this.updateFilterHistoryButton()
    await this.fetchCollectionItems(this.selectedCollectionId, nextValue)
  }

  clearItemsFilterHistory() {
    this.itemsFilterHistory = []
    this.updateFilterHistoryButton()
  }

  updateFilterHistoryButton() {
    if (!this.itemsFilterHistoryBtn) return
    const hasHistory = this.itemsFilterHistory.length > 0
    this.itemsFilterHistoryBtn.style.display = hasHistory ? 'inline-flex' : 'none'
    this.itemsFilterHistoryBtn.disabled = !hasHistory
  }

  bindFilterHistoryButton() {
    if (!this.itemsFilterHistoryBtn || this.itemsFilterHistoryBtn.dataset.bound === 'true') return
    this.itemsFilterHistoryBtn.dataset.bound = 'true'
    this.itemsFilterHistoryBtn.addEventListener('click', async (event) => {
      event.preventDefault()
      event.stopPropagation()
      if (!this.itemsFilterInput || !this.selectedCollectionId) return
      if (this.itemsFilterHistory.length === 0) return
      const previous = this.itemsFilterHistory.pop()
      const previousValue = typeof previous === 'string' ? previous : String(previous?.query || '')
      const focusItemId = typeof previous === 'string' ? '' : String(previous?.focusItemId || '').trim()
      const focusIdentifier = typeof previous === 'string' ? '' : String(previous?.focusIdentifier || '').trim()
      this.itemsFilterInput.value = previousValue
      this.updateFilterHistoryButton()
      if (this.detailFilterTimer) clearTimeout(this.detailFilterTimer)
      try {
        await this.fetchCollectionItems(this.selectedCollectionId, previousValue)
        const row = this.findGeneSetItemRow({ itemId: focusItemId, identifier: focusIdentifier })
        if (row) this.highlightGeneSetItemRow(row)
      } catch (error) {
        alert(error.message || 'Failed to load gene sets')
      }
    })
  }

  async loadGeneSetItemIntoGenePanel(itemId) {
    const payload = await this.fetchGeneSetItemGenes(itemId)
    const geneManager = this.controller?.geneManager
    if (!geneManager || typeof geneManager.replaceGenesFromGeneSet !== 'function') {
      throw new Error('Gene panel is not available')
    }

    const genes = Array.isArray(payload.genes) ? payload.genes : []
    const maxGenes = typeof geneManager.getMaxGenePanelGenes === 'function'
      ? geneManager.getMaxGenePanelGenes()
      : (Number(geneManager.maxGenePanelGenes) > 0 ? Number(geneManager.maxGenePanelGenes) : 1000)
    // The panel gets one card per row, and a member can name several rows (stable_ids).
    const rowCount = GeneManager.countGeneEntryRows(genes)
    if (rowCount > maxGenes) {
      throw new Error(
        GeneManager.genePanelLimitMessage(
          `This gene set has ${rowCount} genes in the dataset. You can add at most ${maxGenes} genes to the gene panel at once.`,
          maxGenes
        )
      )
    }

    if (typeof geneManager.isGenePanelContentUnsaved === 'function' && geneManager.isGenePanelContentUnsaved()) {
      const ok = window.confirm(
        'The current genes in the gene panel will be removed. Continue?\n\n' +
        '(No confirmation is needed when the gene panel is empty or its genes were already saved as a gene set.)'
      )
      if (!ok) return
    }

    await geneManager.replaceGenesFromGeneSet(genes, { markSaved: true })
  }

  async fetchGeneSetItemGenes(itemId) {
    if (!this.projectIdentifier || !itemId) return { genes: [] }
    const currentLoomFile = this.controller?.getCurrentLoomFileForRequest?.() || this.controller?.currentLoomFile || ''
    const params = new URLSearchParams({
      item_id: String(itemId),
      loom_file: String(currentLoomFile || '')
    })
    const response = await fetch(`/projects/${encodeURIComponent(this.projectIdentifier)}/gene_set_item_genes?${params.toString()}`, {
      method: 'GET',
      credentials: 'same-origin',
      headers: { 'Accept': 'application/json' }
    })

    const payload = await response.json()
    if (!response.ok || payload.status !== 'ok') {
      throw new Error(payload.message || 'Failed to load genes from gene set')
    }
    return payload
  }

  bindGeneSetItemClicks() {
    if (!this.itemsList) return
    const rows = this.itemsList.querySelectorAll('[data-gene-set-item-row="true"]')
    rows.forEach((row) => {
      if (row.dataset.bound === 'true') return
      row.dataset.bound = 'true'
      row.addEventListener('click', async (event) => {
        if (row.dataset.geneSetItemPending === 'true') return
        if (event.target.closest('.gene-set-color-btn')) return
        if (event.target.closest('[data-gene-set-genes-preview-btn="true"]')) return
        if (event.target.closest('[data-gene-set-replaced-by-btn="true"]')) return
        if (event.target.closest('[data-manual-gene-set-delete-btn="true"]')) return
        const itemId = String(row.dataset.geneSetItemId || '').trim()
        if (!itemId) return
        try {
          const geneManager = this.controller?.geneManager
          if (geneManager && typeof geneManager.replaceGenesFromGeneSet === 'function') {
            await this.loadGeneSetItemIntoGenePanel(itemId)
          } else {
            // Hosts without a gene panel (no replaceGenesFromGeneSet): show the shared genes popup.
            await this.toggleGeneSetGenesPopover(row, itemId)
          }
        } catch (error) {
          alert(error.message || 'Failed to load genes from gene set')
        }
      })
    })
  }

  bindGeneSetCountPreviewButtons() {
    if (!this.itemsList) return
    const buttons = this.itemsList.querySelectorAll('[data-gene-set-genes-preview-btn="true"]')
    buttons.forEach((button) => {
      if (button.dataset.bound === 'true') return
      button.dataset.bound = 'true'
      button.addEventListener('click', async (event) => {
        event.preventDefault()
        event.stopPropagation()
        const itemId = String(button.dataset.geneSetItemId || '').trim()
        if (!itemId) return
        try {
          await this.toggleGeneSetGenesPopover(button, itemId)
        } catch (error) {
          alert(error.message || 'Failed to load genes from gene set')
        }
      })
    })
  }

  bindManualGeneSetDeleteButtons() {
    if (!this.itemsList) return
    const csrfToken = document.querySelector('meta[name="csrf-token"]')?.getAttribute('content')
    const buttons = this.itemsList.querySelectorAll('[data-manual-gene-set-delete-btn="true"]')
    buttons.forEach((button) => {
      if (button.dataset.bound === 'true') return
      button.dataset.bound = 'true'
      button.addEventListener('click', async (event) => {
        event.preventDefault()
        event.stopPropagation()
        const itemId = String(button.dataset.geneSetItemId || '').trim()
        if (!itemId || !this.projectIdentifier) return

        const shouldDelete = await this.confirmDestructiveAction('Delete this gene set?')
        if (!shouldDelete) return

        button.disabled = true
        const originalHtml = button.innerHTML
        button.innerHTML = '<i class="fas fa-spinner fa-spin" style="font-size:12px;"></i>'
        try {
          const headers = {
            'Content-Type': 'application/json',
            'Accept': 'application/json'
          }
          if (csrfToken) headers['X-CSRF-Token'] = csrfToken
          const response = await fetch(`/projects/${encodeURIComponent(this.projectIdentifier)}/delete_manual_gene_set`, {
            method: 'POST',
            credentials: 'same-origin',
            headers,
            body: JSON.stringify({ item_id: itemId })
          })
          const payload = await response.json()
          if (!response.ok || payload.status !== 'ok') {
            throw new Error(payload.message || 'Failed to delete gene set')
          }

          if (this.selectedCollectionId) {
            await this.fetchCollectionItems(this.selectedCollectionId, this.itemsFilterInput?.value || '')
          }
          if (payload.collection) {
            this.upsertCollectionFromPayload(payload.collection)
          }
        } catch (error) {
          alert(error.message || 'Failed to delete manual gene set')
          button.disabled = false
          button.innerHTML = originalHtml
        }
      })
    })
  }

  async getGeneSetGenesForPreview(itemId) {
    const cacheKey = String(itemId)
    if (this.geneSetGenesCache.has(cacheKey)) {
      return this.geneSetGenesCache.get(cacheKey)
    }
    const payload = await this.fetchGeneSetItemGenes(itemId)
    const foundGenes = Array.isArray(payload.genes) ? payload.genes : []
    const missingGenes = Array.isArray(payload.missing_genes) ? payload.missing_genes : []
    const data = { foundGenes, missingGenes }
    this.geneSetGenesCache.set(cacheKey, data)
    return data
  }

  async toggleGeneSetGenesPopover(anchorEl, itemId) {
    const normalizedId = String(itemId)
    if (
      this.activeGenesPopover &&
      this.activeGenesPopover.itemId === normalizedId &&
      this.activeGenesPopover.element
    ) {
      this.closeGeneSetGenesPopover()
      return
    }

    this.closeGeneSetGenesPopover()
    const previewData = await this.getGeneSetGenesForPreview(itemId)
    this.openGeneSetGenesPopover(anchorEl, normalizedId, previewData)
  }

  openGeneSetGenesPopover(anchorEl, itemId, previewData) {
    if (!anchorEl) return
    const foundGenes = Array.isArray(previewData?.foundGenes) ? previewData.foundGenes : []
    const missingGenes = Array.isArray(previewData?.missingGenes) ? previewData.missingGenes : []
    const allGenes = foundGenes.concat(missingGenes)

    const popover = document.createElement('div')
    popover.setAttribute('data-gene-set-genes-popover', 'true')
    popover.style.position = 'fixed'
    popover.style.zIndex = '6000'
    popover.style.minWidth = '320px'
    popover.style.maxWidth = '520px'
    popover.style.maxHeight = '300px'
    popover.style.overflow = 'hidden'
    popover.style.background = '#ffffff'
    popover.style.border = '1px solid #dbe3ef'
    popover.style.borderRadius = '10px'
    popover.style.boxShadow = '0 14px 32px rgba(15, 23, 42, 0.16)'
    popover.style.padding = '10px'

    const header = document.createElement('div')
    header.style.display = 'flex'
    header.style.alignItems = 'center'
    header.style.justifyContent = 'space-between'
    header.style.gap = '8px'
    header.style.marginBottom = '8px'

    const title = document.createElement('div')
    title.style.fontSize = '12px'
    title.style.fontWeight = '600'
    title.style.color = '#111827'
    title.textContent = `${foundGenes.length} found, ${missingGenes.length} not found`
    header.appendChild(title)

    const closeBtn = document.createElement('button')
    closeBtn.type = 'button'
    closeBtn.style.border = 'none'
    closeBtn.style.background = 'none'
    closeBtn.style.color = '#6b7280'
    closeBtn.style.cursor = 'pointer'
    closeBtn.style.padding = '2px 4px'
    closeBtn.style.borderRadius = '4px'
    closeBtn.title = 'Close'
    closeBtn.innerHTML = '<i class="fas fa-times" style="font-size:12px;"></i>'
    closeBtn.addEventListener('click', (event) => {
      event.preventDefault()
      event.stopPropagation()
      this.closeGeneSetGenesPopover()
    })
    header.appendChild(closeBtn)
    popover.appendChild(header)

    const controls = document.createElement('div')
    controls.style.display = 'flex'
    controls.style.gap = '6px'
    controls.style.flexWrap = 'wrap'
    controls.style.marginBottom = '8px'

    const makeCopyButton = (label, extractor) => {
      const btn = document.createElement('button')
      btn.type = 'button'
      btn.style.display = 'inline-flex'
      btn.style.alignItems = 'center'
      btn.style.gap = '6px'
      btn.style.padding = '5px 8px'
      btn.style.fontSize = '11px'
      btn.style.fontWeight = '600'
      btn.style.color = '#1f2937'
      btn.style.background = '#f3f4f6'
      btn.style.border = '1px solid #d1d5db'
      btn.style.borderRadius = '6px'
      btn.style.cursor = 'pointer'
      btn.innerHTML = `<i class="fas fa-copy" style="font-size:11px;"></i><span>${label}</span>`
      btn.addEventListener('click', async (event) => {
        event.preventDefault()
        event.stopPropagation()
        const text = allGenes
          .map((gene) => extractor(gene))
          .map((v) => String(v || '').trim())
          .filter((v) => v.length > 0)
          .join(' ')
        await navigator.clipboard.writeText(text)
        btn.style.background = '#dbeafe'
        window.setTimeout(() => {
          btn.style.background = '#f3f4f6'
        }, 500)
      })
      return btn
    }

    controls.appendChild(makeCopyButton('Ensembl IDs', (gene) => gene?.ensembl_id || gene?.ensemblId))
    controls.appendChild(makeCopyButton('Gene symbols', (gene) => gene?.symbol))
    popover.appendChild(controls)

    const sectionsWrap = document.createElement('div')
    sectionsWrap.style.display = 'flex'
    sectionsWrap.style.flexDirection = 'column'
    sectionsWrap.style.gap = '10px'
    sectionsWrap.style.maxHeight = '208px'
    sectionsWrap.style.overflowY = 'auto'
    sectionsWrap.style.paddingRight = '2px'

    const buildGeneSection = (sectionTitle, genes, palette = 'blue') => {
      const section = document.createElement('div')
      const titleEl = document.createElement('div')
      titleEl.style.fontSize = '11px'
      titleEl.style.fontWeight = '700'
      titleEl.style.marginBottom = '6px'
      titleEl.style.color = palette === 'red' ? '#b91c1c' : '#1e40af'
      titleEl.textContent = `${sectionTitle} (${genes.length})`
      section.appendChild(titleEl)

      const badgeWrap = document.createElement('div')
      badgeWrap.style.display = 'flex'
      badgeWrap.style.flexWrap = 'wrap'
      badgeWrap.style.gap = '6px'

      if (!genes.length) {
        const empty = document.createElement('div')
        empty.style.fontSize = '12px'
        empty.style.color = '#6b7280'
        empty.style.fontStyle = 'italic'
        empty.textContent = 'None'
        badgeWrap.appendChild(empty)
      } else {
        genes.forEach((gene) => {
          const label = String(gene?.symbol || gene?.ensembl_id || gene?.ensemblId || gene?.stable_id || '').trim()
          if (!label) return
          const badge = document.createElement('button')
          badge.type = 'button'
          badge.className = 'gene-badge cursor-pointer inline-flex items-center px-2 py-0.5 rounded text-xs font-medium'
          if (palette === 'red') {
            badge.className += ' bg-gray-100 text-gray-500 hover:bg-gray-200'
          } else {
            badge.className += ' bg-blue-100 text-blue-800 hover:bg-blue-200'
          }
          badge.textContent = label
          badge.title = String(gene?.ensembl_id || gene?.ensemblId || label)
          badge.addEventListener('click', async (event) => {
            event.preventDefault()
            event.stopPropagation()
            try {
              await this.openGeneDetailsModal(gene)
            } catch (error) {
              alert(error.message || 'Failed to load gene details')
            }
          })
          badgeWrap.appendChild(badge)
        })
      }

      section.appendChild(badgeWrap)
      return section
    }

    sectionsWrap.appendChild(buildGeneSection('Found in dataset', foundGenes, 'blue'))
    sectionsWrap.appendChild(buildGeneSection('Not found in dataset', missingGenes, 'red'))
    popover.appendChild(sectionsWrap)
    document.body.appendChild(popover)
    this.positionGeneSetGenesPopover(anchorEl, popover)

    const onDocumentPointerDown = (event) => {
      const sharedGeneModal = document.getElementById('annotation-popup-gene-modal-overlay')
      if (sharedGeneModal && sharedGeneModal.contains(event.target)) {
        return
      }
      if (this.geneDetailsModal?.overlay && this.geneDetailsModal.overlay.contains(event.target)) {
        return
      }
      if (!popover.contains(event.target) && !anchorEl.contains(event.target)) {
        this.closeGeneSetGenesPopover()
      }
    }
    const onWindowResize = () => {
      if (!this.activeGenesPopover?.element) return
      this.positionGeneSetGenesPopover(anchorEl, popover)
    }

    document.addEventListener('mousedown', onDocumentPointerDown)
    window.addEventListener('resize', onWindowResize)

    this.activeGenesPopover = {
      itemId,
      element: popover,
      onDocumentPointerDown,
      onWindowResize
    }
  }

  positionGeneSetGenesPopover(anchorEl, popover) {
    if (!anchorEl || !popover) return
    const anchorRect = anchorEl.getBoundingClientRect()
    const maxWidth = 520
    const margin = 10
    let left = anchorRect.right - maxWidth
    if (left < margin) left = margin
    let top = anchorRect.bottom + 8
    const viewportBottom = window.innerHeight - margin
    const expectedHeight = 300
    if (top + expectedHeight > viewportBottom) {
      top = Math.max(margin, anchorRect.top - expectedHeight - 8)
    }
    popover.style.left = `${left}px`
    popover.style.top = `${top}px`
  }

  closeGeneSetGenesPopover() {
    if (!this.activeGenesPopover) return
    const { element, onDocumentPointerDown, onWindowResize } = this.activeGenesPopover
    if (element?.parentNode) {
      element.parentNode.removeChild(element)
    }
    if (onDocumentPointerDown) {
      document.removeEventListener('mousedown', onDocumentPointerDown)
    }
    if (onWindowResize) {
      window.removeEventListener('resize', onWindowResize)
    }
    this.activeGenesPopover = null
  }

  ensureGeneDetailsModal() {
    if (this.geneDetailsModal && this.geneDetailsModal.overlay && document.body.contains(this.geneDetailsModal.overlay)) {
      return this.geneDetailsModal
    }

    const modal = document.createElement('div')
    modal.style.display = 'none'
    modal.style.position = 'fixed'
    modal.style.top = '80px'
    modal.style.left = '50%'
    modal.style.transform = 'translateX(-50%)'
    modal.style.width = 'min(680px, calc(100vw - 32px))'
    modal.style.height = 'min(560px, 80vh)'
    modal.style.minWidth = '420px'
    modal.style.minHeight = '280px'
    modal.style.maxWidth = '90vw'
    modal.style.maxHeight = '90vh'
    modal.style.zIndex = '7000'
    modal.style.background = '#ffffff'
    modal.style.border = '1px solid #d1d5db'
    modal.style.borderRadius = '10px'
    modal.style.boxShadow = '0 18px 35px rgba(15, 23, 42, 0.3)'
    modal.style.flexDirection = 'column'
    modal.style.overflow = 'hidden'

    const header = document.createElement('div')
    header.style.display = 'flex'
    header.style.alignItems = 'center'
    header.style.justifyContent = 'space-between'
    header.style.padding = '12px 16px'
    header.style.borderBottom = '1px solid #e5e7eb'
    header.style.background = 'linear-gradient(to right, #eff6ff, #eef2ff)'
    header.style.cursor = 'move'
    header.style.userSelect = 'none'
    header.style.flexShrink = '0'

    const title = document.createElement('h3')
    title.style.margin = '0'
    title.style.fontSize = '16px'
    title.style.fontWeight = '600'
    title.style.color = '#111827'
    title.textContent = 'Gene details'

    const closeBtn = document.createElement('button')
    closeBtn.type = 'button'
    closeBtn.style.border = 'none'
    closeBtn.style.background = 'none'
    closeBtn.style.color = '#6b7280'
    closeBtn.style.cursor = 'pointer'
    closeBtn.style.width = '28px'
    closeBtn.style.height = '28px'
    closeBtn.style.borderRadius = '6px'
    closeBtn.style.display = 'inline-flex'
    closeBtn.style.alignItems = 'center'
    closeBtn.style.justifyContent = 'center'
    closeBtn.title = 'Close'
    closeBtn.innerHTML = '<i class="fas fa-times" style="font-size:13px;"></i>'

    const body = document.createElement('div')
    body.style.padding = '16px'
    body.style.overflowY = 'auto'
    body.style.flex = '1'
    body.style.minHeight = '0'
    body.style.fontSize = '13px'
    body.style.color = '#374151'
    body.innerHTML = '<div style="color:#6b7280;">Loading...</div>'

    header.appendChild(title)
    header.appendChild(closeBtn)
    modal.appendChild(header)
    modal.appendChild(body)
    document.body.appendChild(modal)

    const close = () => {
      modal.style.display = 'none'
    }
    closeBtn.addEventListener('click', (event) => {
      event.preventDefault()
      event.stopPropagation()
      close()
    })

    this.bindGeneDetailsModalWindow(modal, header)

    this.geneDetailsModal = { overlay: modal, title, body }
    return this.geneDetailsModal
  }

  bindGeneDetailsModalWindow(modal, header) {
    if (!modal || !header || modal.dataset.windowBound === 'true') return
    modal.dataset.windowBound = 'true'

    let isDragging = false
    let dragOffsetX = 0
    let dragOffsetY = 0

    header.addEventListener('mousedown', (event) => {
      if (event.target.closest('button')) return
      isDragging = true
      const rect = modal.getBoundingClientRect()
      modal.style.transform = 'none'
      modal.style.left = `${rect.left}px`
      modal.style.top = `${rect.top}px`
      dragOffsetX = event.clientX - rect.left
      dragOffsetY = event.clientY - rect.top
      event.preventDefault()
    })

    const onMouseMove = (event) => {
      if (!isDragging) return
      const maxX = Math.max(0, window.innerWidth - 80)
      const maxY = Math.max(0, window.innerHeight - 40)
      const nextX = Math.max(0, Math.min(event.clientX - dragOffsetX, maxX))
      const nextY = Math.max(0, Math.min(event.clientY - dragOffsetY, maxY))
      modal.style.left = `${nextX}px`
      modal.style.top = `${nextY}px`
    }

    const onMouseUp = () => {
      isDragging = false
    }

    document.addEventListener('mousemove', onMouseMove)
    document.addEventListener('mouseup', onMouseUp)
  }

  async openGeneDetailsModal(gene) {
    const ensemblId = String(gene?.ensembl_id || gene?.ensemblId || '').trim()
    const geneSymbol = String(gene?.symbol || gene?.name || '').trim()
    const geneId = String(gene?.gene_id || gene?.geneId || '').trim()

    const annotOverlay = document.getElementById('annotation-popup-overlay')
    const searchUrl = annotOverlay?.dataset?.searchGeneUrl ||
      (this.projectIdentifier ? `/projects/${encodeURIComponent(this.projectIdentifier)}/search_gene` : '')

    if (searchUrl && typeof window.openAnnotationPopupGeneModal === 'function') {
      window.openAnnotationPopupGeneModal(ensemblId, searchUrl, geneSymbol, geneId, {})
      if (typeof this.controller?._ensureGeneDetailsModalAboveDeWindow === 'function') {
        this.controller._ensureGeneDetailsModalAboveDeWindow()
      }
      return
    }

    const modal = this.ensureGeneDetailsModal()
    if (!modal) return

    const geneLabel = geneSymbol || ensemblId || geneId || 'Gene'

    modal.overlay.style.display = 'flex'
    modal.overlay.style.flexDirection = 'column'
    modal.title.textContent = geneLabel
    modal.body.innerHTML = '<div style="color:#6b7280;">Loading...</div>'

    if (!ensemblId && !geneSymbol && !geneId) {
      modal.body.innerHTML = '<div style="color:#b91c1c;">Gene details are unavailable for this entry.</div>'
      return
    }

    const params = new URLSearchParams()
    if (ensemblId) params.set('ensembl_id', ensemblId)
    if (geneSymbol) params.set('gene_symbol', geneSymbol)
    if (geneId) params.set('gene_id', geneId)

    const response = await fetch(`/projects/${encodeURIComponent(this.projectIdentifier)}/search_gene?${params.toString()}`, {
      method: 'GET',
      credentials: 'same-origin',
      headers: { 'Accept': 'text/html' }
    })

    const html = await response.text()
    if (!response.ok) {
      throw new Error('Failed to load gene details')
    }
    modal.body.innerHTML = html
    if (typeof window.loadGeneDetailsMemberships === 'function') {
      try {
        await window.loadGeneDetailsMemberships(modal.body)
      } catch (_err) {
      }
    }
    if (typeof window.bindGeneDetailsMembershipExpanders === 'function') {
      window.bindGeneDetailsMembershipExpanders(modal.body)
    } else if (typeof window.enhanceGeneDetailsGeneSetCards === 'function') {
      try {
        await window.enhanceGeneDetailsGeneSetCards(modal.body)
      } catch (_err) {
      }
    }
  }

  async fetchCollectionItems(collectionId, queryText = '') {
    if (!this.projectIdentifier || !collectionId) return

    const currentLoomFile = this.controller?.getCurrentLoomFileForRequest?.() || this.controller?.currentLoomFile || ''
    const params = new URLSearchParams({
      collection_id: String(collectionId),
      query: String(queryText || ''),
      loom_file: String(currentLoomFile || '')
    })
    const response = await fetch(`/projects/${encodeURIComponent(this.projectIdentifier)}/gene_set_collection_items?${params.toString()}`, {
      method: 'GET',
      credentials: 'same-origin',
      headers: { 'Accept': 'application/json' }
    })

    const payload = await response.json()
    if (!response.ok || payload.status !== 'ok') {
      throw new Error(payload.message || 'Failed to load gene sets')
    }

    if (this.detailTitle) {
      this.detailTitle.textContent = payload.collection?.label || ''
    }

    const totalCount = Number(payload.total_count || 0)
    const displayedCount = Array.isArray(payload.items) ? payload.items.length : 0
    const limit = Number(payload.limit || 100)

    if (this.itemsCountLabel) {
      if (totalCount > limit) {
        this.itemsCountLabel.style.display = 'inline'
        this.itemsCountLabel.textContent = `${displayedCount} out of ${totalCount}`
      } else {
        this.itemsCountLabel.style.display = 'none'
        this.itemsCountLabel.textContent = ''
      }
    }

    this.closeGeneSetGenesPopover()
    this.renderCollectionItems(payload.items || [])
  }

  async openCollectionDetail(collectionId, collectionLabel) {
    this.selectedCollectionId = collectionId
    this.clearItemsFilterHistory()
    if (this.itemsFilterInput) this.itemsFilterInput.value = ''
    if (this.detailTitle) this.detailTitle.textContent = collectionLabel || ''

    if (this.listView) this.listView.style.display = 'none'
    if (this.detailView) this.detailView.style.display = 'flex'

    await this.fetchCollectionItems(collectionId, '')
  }

  closeCollectionDetail() {
    this.closeGeneSetGenesPopover()
    this.selectedCollectionId = null
    this.clearItemsFilterHistory()
    if (this.itemsFilterInput) this.itemsFilterInput.value = ''
    if (this.itemsCountLabel) {
      this.itemsCountLabel.style.display = 'none'
      this.itemsCountLabel.textContent = ''
    }
    if (this.itemsList) this.itemsList.innerHTML = ''
    if (this.itemsEmptyMessage) this.itemsEmptyMessage.style.display = 'none'
    if (this.detailView) this.detailView.style.display = 'none'
    if (this.listView) this.listView.style.display = 'flex'
  }

  isDetailViewOpen() {
    if (!this.detailView || !this.listView) return false
    return this.detailView.style.display !== 'none' && this.listView.style.display === 'none'
  }

  getCheckpointState() {
    const mode = this.isDetailViewOpen() ? 'detail' : 'list'
    return {
      mode,
      selectedCollectionId: this.selectedCollectionId ? String(this.selectedCollectionId) : null,
      detailQuery: this.itemsFilterInput ? String(this.itemsFilterInput.value || '') : ''
    }
  }

  async applyCheckpointState(state) {
    if (!state || typeof state !== 'object') return
    const mode = state.mode === 'detail' ? 'detail' : 'list'
    if (mode !== 'detail') {
      this.closeCollectionDetail()
      return
    }

    const selectedCollectionId = String(state.selectedCollectionId || '').trim()
    if (!selectedCollectionId) {
      this.closeCollectionDetail()
      return
    }

    const row = this.listBody?.querySelector?.(`[data-gene-set-collection-row="true"][data-collection-id="${selectedCollectionId.replace(/"/g, '\\"')}"]`)
    const label = row?.dataset?.collectionLabel || ''
    await this.openCollectionDetail(selectedCollectionId, label)

    const detailQuery = String(state.detailQuery || '')
    if (this.itemsFilterInput) this.itemsFilterInput.value = detailQuery
    if (detailQuery.length > 0) {
      await this.fetchCollectionItems(selectedCollectionId, detailQuery)
    }
  }

  upsertCollectionFromPayload(collection) {
    if (!this.listBody || !collection || typeof collection !== 'object') return
    const collectionId = String(collection.id || '').trim()
    if (!collectionId) return

    const label = String(collection.label || '').trim() || 'Manual Gene Sets'
    const itemCount = Number(collection.nb_items || collection.item_count || 0)
    const itemLabel = itemCount === 1 ? 'gene set' : 'gene sets'
    const isCustom = collection.custom === true
    const isLocked = collection.locked === true
    const isImportPending = collection.import_pending === true
    const typeKey = String(collection.type_key || '').trim()
    const typeLabel = String(collection.type_label || '').trim()
    const typeIcon = String(collection.type_icon || '').trim()
    const typeIconColor = String(collection.type_icon_color || '').trim()
    const isRenameable = this.isRenameableCollection(collectionId, isCustom, isLocked)
    const isEditingName = isRenameable && String(this.editingCollectionId || '') === collectionId
    const row = this.listBody.querySelector(`[data-gene-set-collection-row="true"][data-collection-id="${collectionId}"]`)
    if (row) {
      row.style.cssText = 'width:100%;display:flex;align-items:center;justify-content:space-between;padding:5px 8px;background-color:white;border-radius:6px;border:1px solid #e5e7eb;cursor:pointer;gap:8px;'
      row.id = this.buildCollectionRowElementId(collectionId)
      row.dataset.collectionLabel = label
      row.dataset.collectionName = label.toLowerCase()
      row.dataset.collectionCount = String(itemCount)
      row.dataset.collectionCustom = isCustom ? 'true' : 'false'
      row.dataset.collectionLocked = isLocked ? 'true' : 'false'
      row.dataset.collectionImportPending = isImportPending ? 'true' : 'false'
      row.dataset.collectionTypeKey = typeKey
      row.dataset.collectionTypeLabel = typeLabel
      row.dataset.collectionTypeIcon = typeIcon
      row.dataset.collectionTypeIconColor = typeIconColor
      row.innerHTML = `
        <div style="flex:1;min-width:0;">
          <div data-role="collection-label">${this.renderCollectionLabelHtml(collectionId, label, { isRenameable, isEditingName, typeLabel, typeIcon, typeIconColor })}</div>
          <div data-role="collection-count" style="font-size:11px;color:#6b7280;line-height:1.2;margin-top:2px;">${itemCount} ${itemLabel}</div>
        </div>
        <div data-role="collection-actions" style="display:flex;align-items:center;justify-content:flex-end;flex:0 0 auto;">
          ${this.renderCollectionActionsHtml(collectionId, label, { isCustom, isImportPending, isLocked })}
        </div>
      `
    } else {
      const newRow = document.createElement('div')
      newRow.id = this.buildCollectionRowElementId(collectionId)
      newRow.setAttribute('data-gene-set-collection-row', 'true')
      newRow.setAttribute('data-collection-id', collectionId)
      newRow.setAttribute('data-collection-label', label)
      newRow.setAttribute('data-collection-name', label.toLowerCase())
      newRow.setAttribute('data-collection-count', String(itemCount))
      newRow.setAttribute('data-collection-custom', isCustom ? 'true' : 'false')
      newRow.setAttribute('data-collection-locked', isLocked ? 'true' : 'false')
      newRow.setAttribute('data-collection-import-pending', isImportPending ? 'true' : 'false')
      newRow.setAttribute('data-collection-type-key', typeKey)
      newRow.setAttribute('data-collection-type-label', typeLabel)
      newRow.setAttribute('data-collection-type-icon', typeIcon)
      newRow.setAttribute('data-collection-type-icon-color', typeIconColor)
      newRow.style.cssText = 'width:100%;display:flex;align-items:center;justify-content:space-between;padding:5px 8px;background-color:white;border-radius:6px;border:1px solid #e5e7eb;cursor:pointer;gap:8px;'
      newRow.innerHTML = `
        <div style="flex:1;min-width:0;">
          <div data-role="collection-label">${this.renderCollectionLabelHtml(collectionId, label, { isRenameable, isEditingName, typeLabel, typeIcon, typeIconColor })}</div>
          <div data-role="collection-count" style="font-size:11px;color:#6b7280;line-height:1.2;margin-top:2px;">${itemCount} ${itemLabel}</div>
        </div>
        <div data-role="collection-actions" style="display:flex;align-items:center;justify-content:flex-end;flex:0 0 auto;">
          ${this.renderCollectionActionsHtml(collectionId, label, { isCustom, isImportPending, isLocked })}
        </div>
      `
      this.listBody.prepend(newRow)
    }

    this.bindCollectionRowClicks()
    this.bindCollectionRenameTriggers()
    this.bindCollectionRenameInputs()
    this.bindDeleteButtons()
    this.bindDownloadButtons()
    this.applyListFilter()
    this.focusPendingCollectionRenameInput()
    this.syncGeneSetModalSelectOption(collectionId, label, typeKey)
  }

  syncGeneSetModalSelectOption(collectionId, label, typeKey) {
    const normalizedType = String(typeKey || '').trim()
    const normalizedId = String(collectionId || '').trim()
    const normalizedLabel = String(label || '').trim()
    if (!normalizedId || !normalizedLabel) return
    if (normalizedId.startsWith('pending_collection:')) return

    let select = null
    let createOptionValue = null
    if (normalizedType === 'manual') {
      const modalTemplate = document.getElementById('save-manual-gene-set-modal-template')
      select = modalTemplate?.content?.querySelector('#gene-set-collection-select')
      createOptionValue = '__new_manual_collection__'
    } else if (normalizedType === 'from_heatmap') {
      select = document.querySelector('#save-heatmap-gene-set-modal-template [data-role="heatmap-gene-set-collection"]')
      createOptionValue = '__new_heatmap_collection__'
      const collectionWrap = document.querySelector('#save-heatmap-gene-set-modal-template [data-role="heatmap-gene-set-collection-wrap"]')
      if (collectionWrap) collectionWrap.style.display = ''
    }
    if (!select) return

    let option = Array.from(select.options || []).find(
      (entry) => String(entry.value || '').trim() === normalizedId
    )
    if (!option) {
      option = document.createElement('option')
      option.value = normalizedId
      const createOption = createOptionValue
        ? Array.from(select.options || []).find(
          (entry) => String(entry.value || '').trim() === createOptionValue
        )
        : null
      if (createOption) {
        select.insertBefore(option, createOption)
      } else {
        select.appendChild(option)
      }
    }
    option.textContent = normalizedLabel
  }

  // Keep the old name for any external callers.
  syncManualGeneSetModalSelectOption(collectionId, label, typeKey) {
    this.syncGeneSetModalSelectOption(collectionId, label, typeKey)
  }

  removeGeneSetModalSelectOption(collectionId) {
    const normalizedId = String(collectionId || '').trim()
    if (!normalizedId) return

    const selects = [
      document.getElementById('save-manual-gene-set-modal-template')?.content?.querySelector('#gene-set-collection-select'),
      document.querySelector('#save-heatmap-gene-set-modal-template [data-role="heatmap-gene-set-collection"]')
    ].filter(Boolean)

    selects.forEach((select) => {
      Array.from(select.options || []).forEach((option) => {
        if (String(option.value || '').trim() === normalizedId) {
          option.remove()
        }
      })
    })
  }

  resolveTypePresentation(typeKey) {
    const normalizedKey = String(typeKey || '').trim()
    const row = this.listBody?.querySelector(
      `[data-gene-set-collection-row="true"][data-collection-type-key="${normalizedKey}"]`
    )
    if (row) {
      return {
        type_key: normalizedKey,
        type_label: String(row.dataset.collectionTypeLabel || '').trim(),
        type_icon: String(row.dataset.collectionTypeIcon || '').trim(),
        type_icon_color: String(row.dataset.collectionTypeIconColor || '').trim()
      }
    }

    if (normalizedKey === 'from_de') {
      return {
        type_key: 'from_de',
        type_label: 'From DE results',
        type_icon: 'DE',
        type_icon_color: '#7c3aed'
      }
    }

    if (normalizedKey === 'from_heatmap') {
      return {
        type_key: 'from_heatmap',
        type_label: 'Heatmap selection',
        type_icon: 'fas fa-th',
        type_icon_color: '#ea580c'
      }
    }

    return {
      type_key: 'manual',
      type_label: 'Manual',
      type_icon: 'fas fa-hand',
      type_icon_color: '#2563eb'
    }
  }

  beginPendingGeneSetSave({
    collectionId = null,
    collectionLabel = '',
    isNewCollection = false,
    typeKey = 'manual',
    geneSetName = '',
    geneCount = 0
  } = {}) {
    const typePresentation = this.resolveTypePresentation(typeKey)
    const pendingItemId = `pending_item:${Date.now()}`
    const creatingNew = isNewCollection === true || !String(collectionId || '').trim()
    let targetCollectionId = String(collectionId || '').trim()
    let previousNbItems = null
    let resolvedLabel = String(collectionLabel || '').trim()

    if (creatingNew) {
      targetCollectionId = `pending_collection:${Date.now()}`
      if (!resolvedLabel) {
        resolvedLabel = typeKey === 'from_de' ? 'DE results' : 'Manual Gene Sets'
      }
      this.upsertCollectionFromPayload({
        id: targetCollectionId,
        label: resolvedLabel,
        nb_items: 1,
        custom: true,
        locked: false,
        import_pending: true,
        ...typePresentation
      })
    } else {
      const row = this.listBody?.querySelector(
        `[data-gene-set-collection-row="true"][data-collection-id="${CSS.escape(targetCollectionId)}"]`
      )
      previousNbItems = Number(row?.dataset.collectionCount || 0)
      if (!resolvedLabel) {
        resolvedLabel = String(row?.dataset.collectionLabel || '').trim()
      }
      this.upsertCollectionFromPayload({
        id: targetCollectionId,
        label: resolvedLabel,
        nb_items: previousNbItems + 1,
        custom: row ? row.dataset.collectionCustom === 'true' : true,
        locked: row ? row.dataset.collectionLocked === 'true' : false,
        import_pending: true,
        type_key: String(row?.dataset.collectionTypeKey || typePresentation.type_key).trim(),
        type_label: String(row?.dataset.collectionTypeLabel || typePresentation.type_label).trim(),
        type_icon: String(row?.dataset.collectionTypeIcon || typePresentation.type_icon).trim(),
        type_icon_color: String(row?.dataset.collectionTypeIconColor || typePresentation.type_icon_color).trim()
      })
    }

    if (this.controller && typeof this.controller.setSelectionTab === 'function') {
      this.controller.setSelectionTab('gene-sets')
    }

    const pendingItem = {
      id: pendingItemId,
      name: String(geneSetName || '').trim() || 'Untitled gene set',
      gene_count: Number(geneCount || 0),
      pending: true
    }

    this.showPendingGeneSetInDetail(targetCollectionId, resolvedLabel, pendingItem, {
      skipFetch: creatingNew
    })

    this.pendingSave = {
      pendingItemId,
      pendingCollectionId: creatingNew ? targetCollectionId : null,
      targetCollectionId,
      wasNewCollection: creatingNew,
      previousNbItems,
      collectionLabel: resolvedLabel,
      typeKey: typePresentation.type_key
    }
    return this.pendingSave
  }

  showPendingGeneSetInDetail(collectionId, collectionLabel, pendingItem, { skipFetch = false } = {}) {
    const alreadyOpen = this.isDetailViewOpen() && String(this.selectedCollectionId || '') === String(collectionId || '')
    if (alreadyOpen) {
      this.prependPendingGeneSetItem(pendingItem)
      return
    }

    this.selectedCollectionId = collectionId
    this.clearItemsFilterHistory()
    if (this.itemsFilterInput) this.itemsFilterInput.value = ''
    if (this.detailTitle) this.detailTitle.textContent = collectionLabel || ''
    if (this.listView) this.listView.style.display = 'none'
    if (this.detailView) this.detailView.style.display = 'flex'
    this.renderCollectionItems([pendingItem])

    if (skipFetch || String(collectionId || '').startsWith('pending_collection:')) return

    this.fetchCollectionItems(collectionId, '').then(() => {
      if (this.pendingSave?.pendingItemId === pendingItem.id &&
          String(this.selectedCollectionId || '') === String(collectionId || '')) {
        this.prependPendingGeneSetItem(pendingItem)
      }
    }).catch(() => {})
  }

  prependPendingGeneSetItem(pendingItem) {
    if (!this.itemsList || !pendingItem?.id) return
    const existing = this.itemsList.querySelector(
      `[data-gene-set-item-row="true"][data-gene-set-item-id="${CSS.escape(pendingItem.id)}"]`
    )
    if (existing) return

    const previousHtml = this.itemsList.innerHTML
    this.renderCollectionItems([pendingItem])
    const pendingHtml = this.itemsList.innerHTML
    this.itemsList.innerHTML = pendingHtml + previousHtml
    this.bindGeneSetItemClicks()
    this.bindGeneSetCountPreviewButtons()
    this.bindManualGeneSetDeleteButtons()
    this.bindReplacedByButtons()
    if (this.itemsEmptyMessage) this.itemsEmptyMessage.style.display = 'none'
  }

  async completePendingGeneSetSave(pendingState, payload = {}) {
    const state = pendingState || this.pendingSave
    if (!state) {
      if (payload.collection) this.upsertCollectionFromPayload(payload.collection)
      return
    }

    if (state.wasNewCollection && state.pendingCollectionId) {
      const pendingRow = this.listBody?.querySelector(
        `[data-gene-set-collection-row="true"][data-collection-id="${CSS.escape(state.pendingCollectionId)}"]`
      )
      if (pendingRow) pendingRow.remove()
    }

    const collection = payload.collection
    if (collection) {
      this.upsertCollectionFromPayload({
        ...collection,
        import_pending: false
      })
    }

    const realCollectionId = String(collection?.id || state.targetCollectionId || '').trim()
    const viewingPendingTarget =
      String(this.selectedCollectionId || '') === String(state.pendingCollectionId || '') ||
      String(this.selectedCollectionId || '') === String(state.targetCollectionId || '') ||
      String(this.selectedCollectionId || '') === realCollectionId

    if (viewingPendingTarget && realCollectionId) {
      this.selectedCollectionId = realCollectionId
      if (this.detailTitle && collection?.label) {
        this.detailTitle.textContent = collection.label
      }
      await this.fetchCollectionItems(realCollectionId, this.itemsFilterInput?.value || '')
    }

    if (this.pendingSave === state) this.pendingSave = null
  }

  failPendingGeneSetSave(pendingState) {
    const state = pendingState || this.pendingSave
    if (!state) return

    if (state.wasNewCollection && state.pendingCollectionId) {
      const pendingRow = this.listBody?.querySelector(
        `[data-gene-set-collection-row="true"][data-collection-id="${CSS.escape(state.pendingCollectionId)}"]`
      )
      if (pendingRow) pendingRow.remove()
      this.applyListFilter()
      if (String(this.selectedCollectionId || '') === String(state.pendingCollectionId || '')) {
        this.closeCollectionDetail()
      }
    } else {
      const row = this.listBody?.querySelector(
        `[data-gene-set-collection-row="true"][data-collection-id="${CSS.escape(state.targetCollectionId)}"]`
      )
      if (row) {
        this.upsertCollectionFromPayload({
          id: state.targetCollectionId,
          label: state.collectionLabel || row.dataset.collectionLabel || '',
          nb_items: state.previousNbItems == null
            ? Number(row.dataset.collectionCount || 0)
            : state.previousNbItems,
          custom: row.dataset.collectionCustom === 'true',
          locked: row.dataset.collectionLocked === 'true',
          import_pending: false,
          type_key: row.dataset.collectionTypeKey || state.typeKey || '',
          type_label: row.dataset.collectionTypeLabel || '',
          type_icon: row.dataset.collectionTypeIcon || '',
          type_icon_color: row.dataset.collectionTypeIconColor || ''
        })
      }

      const pendingItemRow = this.itemsList?.querySelector(
        `[data-gene-set-item-row="true"][data-gene-set-item-id="${CSS.escape(state.pendingItemId)}"]`
      )
      if (pendingItemRow) pendingItemRow.remove()
      if (this.itemsList && !this.itemsList.querySelector('[data-gene-set-item-row="true"]')) {
        if (this.itemsEmptyMessage) this.itemsEmptyMessage.style.display = 'block'
      }
    }

    if (this.pendingSave === state) this.pendingSave = null
  }

  bindCollectionRowClicks() {
    const rows = this.listBody.querySelectorAll('[data-gene-set-collection-row="true"]')
    rows.forEach((row) => {
      if (row.dataset.openBound === 'true') return
      row.dataset.openBound = 'true'
      row.addEventListener('click', async (event) => {
        if (event.target.closest('[data-gene-set-collection-rename-trigger="true"]')) return
        if (event.target.closest('[data-role="collection-name-input"]')) return
        if (event.target.closest('[data-gene-set-delete-btn="true"]')) return
        const collectionId = row.dataset.collectionId
        const collectionLabel = row.dataset.collectionLabel || ''
        if (!collectionId) return
        try {
          await this.openCollectionDetail(collectionId, collectionLabel)
        } catch (error) {
          alert(error.message || 'Failed to load gene sets')
        }
      })
    })
  }

  bindCollectionRenameTriggers() {
    const buttons = this.listBody.querySelectorAll('[data-gene-set-collection-rename-trigger="true"]')
    buttons.forEach((button) => {
      if (button.dataset.boundRenameTrigger === 'true') return
      button.dataset.boundRenameTrigger = 'true'
      button.addEventListener('click', (event) => this.startInlineCollectionRename(event))
    })
  }

  bindCollectionRenameInputs() {
    const inputs = this.listBody.querySelectorAll('[data-role="collection-name-input"]')
    inputs.forEach((input) => {
      if (input.dataset.boundRenameInput === 'true') return
      input.dataset.boundRenameInput = 'true'
      input.addEventListener('input', (event) => {
        event.stopPropagation()
        this.pendingCollectionName = event.currentTarget?.value || ''
      })
      input.addEventListener('keydown', (event) => this.handleInlineCollectionRenameKeydown(event))
      input.addEventListener('click', (event) => event.stopPropagation())
      input.addEventListener('blur', (event) => this.commitInlineCollectionRename(event))
    })
  }

  startInlineCollectionRename(event) {
    event.preventDefault()
    event.stopPropagation()

    const collectionId = String(event.currentTarget?.dataset?.collectionId || '').trim()
    if (!collectionId) return
    const row = event.currentTarget.closest('[data-gene-set-collection-row="true"]')
    if (!row) return
    const currentLabel = String(row.dataset.collectionLabel || '').trim()
    const isCustom = row.dataset.collectionCustom === 'true'
    const isLocked = row.dataset.collectionLocked === 'true'
    if (!this.isRenameableCollection(collectionId, isCustom, isLocked)) return

    this.editingCollectionId = collectionId
    this.pendingCollectionName = currentLabel
    this.pendingCollectionFocusId = collectionId
    this.upsertCollectionFromPayload({
      id: collectionId,
      label: currentLabel,
      nb_items: Number(row.dataset.collectionCount || 0),
      custom: isCustom,
      locked: isLocked,
      import_pending: row.dataset.collectionImportPending === 'true',
      type_key: row.dataset.collectionTypeKey || '',
      type_label: row.dataset.collectionTypeLabel || '',
      type_icon: row.dataset.collectionTypeIcon || '',
      type_icon_color: row.dataset.collectionTypeIconColor || ''
    })
  }

  handleInlineCollectionRenameKeydown(event) {
    event.stopPropagation()
    if (event.key === 'Enter') {
      event.preventDefault()
      this.commitInlineCollectionRename(event)
      return
    }
    if (event.key === 'Escape') {
      event.preventDefault()
      this.cancelInlineCollectionRename(event)
      return
    }
    this.pendingCollectionName = event.currentTarget?.value || ''
  }

  focusPendingCollectionRenameInput() {
    const collectionId = String(this.pendingCollectionFocusId || '').trim()
    if (!collectionId) return
    this.pendingCollectionFocusId = null
    setTimeout(() => {
      const input = this.listBody.querySelector(`[data-role="collection-name-input"][data-collection-id="${collectionId.replace(/"/g, '\\"')}"]`)
      if (input) {
        input.focus()
        input.select()
      }
    }, 0)
  }

  cancelInlineCollectionRename(event) {
    if (event) {
      event.preventDefault()
      event.stopPropagation()
    }
    const collectionId = String(this.editingCollectionId || '').trim()
    if (!collectionId) return
    const row = this.listBody.querySelector(`[data-gene-set-collection-row="true"][data-collection-id="${collectionId}"]`)
    if (!row) return
    this.editingCollectionId = null
    this.pendingCollectionName = null
    this.pendingCollectionFocusId = null
    this.upsertCollectionFromPayload({
      id: collectionId,
      label: String(row.dataset.collectionLabel || ''),
      nb_items: Number(row.dataset.collectionCount || 0),
      custom: row.dataset.collectionCustom === 'true',
      locked: row.dataset.collectionLocked === 'true',
      import_pending: row.dataset.collectionImportPending === 'true',
      type_key: row.dataset.collectionTypeKey || '',
      type_label: row.dataset.collectionTypeLabel || '',
      type_icon: row.dataset.collectionTypeIcon || '',
      type_icon_color: row.dataset.collectionTypeIconColor || ''
    })
  }

  async commitInlineCollectionRename(event) {
    event.preventDefault()
    event.stopPropagation()
    const input = event.currentTarget
    const collectionId = String(input?.dataset?.collectionId || this.editingCollectionId || '').trim()
    if (!collectionId) return

    const row = this.listBody.querySelector(`[data-gene-set-collection-row="true"][data-collection-id="${collectionId}"]`)
    if (!row) return
    const previousLabel = String(row.dataset.collectionLabel || '').trim()
    const nextName = String(input?.value || this.pendingCollectionName || '').trim()

    if (!nextName) {
      this.cancelInlineCollectionRename(event)
      return
    }
    if (nextName === previousLabel) {
      this.cancelInlineCollectionRename(event)
      return
    }

    const itemCount = Number(row.dataset.collectionCount || 0)
    const isCustom = row.dataset.collectionCustom === 'true'
    const isLocked = row.dataset.collectionLocked === 'true'
    const isImportPending = row.dataset.collectionImportPending === 'true'
    const typeKey = row.dataset.collectionTypeKey || ''
    const typeLabel = row.dataset.collectionTypeLabel || ''
    const typeIcon = row.dataset.collectionTypeIcon || ''
    const typeIconColor = row.dataset.collectionTypeIconColor || ''

    try {
      this.editingCollectionId = null
      this.pendingCollectionName = null
      this.pendingCollectionFocusId = null
      this.upsertCollectionFromPayload({
        id: collectionId,
        label: nextName,
        nb_items: itemCount,
        custom: isCustom,
        locked: isLocked,
        import_pending: isImportPending,
        type_key: typeKey,
        type_label: typeLabel,
        type_icon: typeIcon,
        type_icon_color: typeIconColor
      })
      await this.renameCollectionRequest(collectionId, nextName)
      if (this.selectedCollectionId && String(this.selectedCollectionId) === String(collectionId) && this.detailTitle) {
        this.detailTitle.textContent = nextName
      }
    } catch (error) {
      this.upsertCollectionFromPayload({
        id: collectionId,
        label: previousLabel,
        nb_items: itemCount,
        custom: isCustom,
        locked: isLocked,
        import_pending: isImportPending,
        type_key: typeKey,
        type_label: typeLabel,
        type_icon: typeIcon,
        type_icon_color: typeIconColor
      })
      alert(error.message || 'Failed to rename gene set collection')
    }
  }

  async renameCollectionRequest(collectionId, nextName) {
    if (!this.projectIdentifier) {
      throw new Error('project identifier is missing')
    }
    const csrfToken = document.querySelector('meta[name="csrf-token"]')?.getAttribute('content')
    const headers = {
      'Content-Type': 'application/json',
      'Accept': 'application/json'
    }
    if (csrfToken) headers['X-CSRF-Token'] = csrfToken

    const response = await fetch(`/projects/${encodeURIComponent(this.projectIdentifier)}/rename_gene_set_collection`, {
      method: 'POST',
      headers,
      credentials: 'same-origin',
      body: JSON.stringify({ collection_id: collectionId, name: nextName })
    })
    const payload = await response.json().catch(() => ({}))
    if (!response.ok || payload.status !== 'ok') {
      throw new Error(payload.message || 'Failed to rename gene set collection')
    }
    return payload
  }

  bindBackButton() {
    if (!this.detailBackBtn || this.detailBackBtn.dataset.bound === 'true') return
    this.detailBackBtn.dataset.bound = 'true'
    this.detailBackBtn.addEventListener('click', (event) => {
      event.preventDefault()
      event.stopPropagation()
      this.closeCollectionDetail()
    })
  }

  bindDetailFilter() {
    if (!this.itemsFilterInput || this.itemsFilterInput.dataset.bound === 'true') return
    this.itemsFilterInput.dataset.bound = 'true'
    this.itemsFilterInput.addEventListener('input', () => {
      if (!this.selectedCollectionId) return
      this.clearItemsFilterHistory()
      if (this.detailFilterTimer) clearTimeout(this.detailFilterTimer)
      this.detailFilterTimer = setTimeout(async () => {
        try {
          await this.fetchCollectionItems(this.selectedCollectionId, this.itemsFilterInput.value || '')
        } catch (error) {
          alert(error.message || 'Failed to load gene sets')
        }
      }, 250)
    })
  }

  bindDeleteButtons() {
    const csrfToken = document.querySelector('meta[name="csrf-token"]')?.getAttribute('content')
    const deleteButtons = this.listBody.querySelectorAll('[data-gene-set-delete-btn="true"]')

    deleteButtons.forEach((button) => {
      if (button.dataset.bound === 'true') return
      button.dataset.bound = 'true'

      button.addEventListener('click', async (event) => {
        event.preventDefault()
        event.stopPropagation()

        const collectionId = button.dataset.collectionId
        if (!collectionId || !this.projectIdentifier) return

        const shouldDelete = await this.confirmDestructiveAction('Delete this custom gene set collection?')
        if (!shouldDelete) return

        button.disabled = true
        const originalLabel = button.textContent
        button.textContent = 'Deleting...'

        try {
          const headers = {
            'Content-Type': 'application/json',
            'Accept': 'application/json'
          }
          if (csrfToken) headers['X-CSRF-Token'] = csrfToken

          const response = await fetch(`/projects/${encodeURIComponent(this.projectIdentifier)}/delete_gene_set_collection`, {
            method: 'POST',
            headers,
            credentials: 'same-origin',
            body: JSON.stringify({ collection_id: collectionId })
          })

          const payload = await response.json()
          if (!response.ok || payload.status !== 'ok') {
            throw new Error(payload.message || 'Failed to delete gene set collection')
          }

          const row = button.closest('[data-gene-set-collection-row="true"]')
          if (row) row.remove()
          this.applyListFilter()
          this.removeGeneSetModalSelectOption(collectionId)

          if (this.selectedCollectionId && String(this.selectedCollectionId) === String(collectionId)) {
            this.closeCollectionDetail()
          }
        } catch (error) {
          alert(error.message || 'Failed to delete gene set collection')
          button.disabled = false
          button.textContent = originalLabel
        }
      })
    })
  }

  bindDownloadButtons() {
    const buttons = this.listBody.querySelectorAll('[data-gene-set-download-btn="true"]')
    buttons.forEach((button) => {
      if (button.dataset.boundDownload === 'true') return
      button.dataset.boundDownload = 'true'
      button.addEventListener('click', (event) => {
        event.preventDefault()
        event.stopPropagation()
        const collectionId = String(button.dataset.collectionId || '').trim()
        const collectionLabel = String(button.dataset.collectionLabel || '').trim()
        if (!collectionId || !this.projectIdentifier) return
        this.toggleCollectionDownloadMenu(button, collectionId, collectionLabel)
      })
    })
  }

  toggleCollectionDownloadMenu(anchorEl, collectionId, collectionLabel) {
    if (
      this.activeCollectionDownloadMenu &&
      this.activeCollectionDownloadMenu.collectionId === String(collectionId) &&
      this.activeCollectionDownloadMenu.element
    ) {
      this.closeCollectionDownloadMenu()
      return
    }

    this.closeCollectionDownloadMenu()
    this.openCollectionDownloadMenu(anchorEl, collectionId, collectionLabel)
  }

  openCollectionDownloadMenu(anchorEl, collectionId, collectionLabel) {
    if (!anchorEl) return
    const menu = document.createElement('div')
    menu.setAttribute('data-gene-set-download-menu', 'true')
    menu.style.position = 'fixed'
    menu.style.zIndex = '6500'
    menu.style.minWidth = '190px'
    menu.style.background = '#ffffff'
    menu.style.border = '1px solid #d1d5db'
    menu.style.borderRadius = '6px'
    menu.style.boxShadow = '0 10px 24px rgba(15, 23, 42, 0.12)'
    menu.style.padding = '4px'

    const options = [
      { id: 'json', label: 'JSON' },
      { id: 'gmt_ensembl', label: 'GMT ensemblID' },
      { id: 'gmt_symbol', label: 'GMT gene symbols' }
    ]

    options.forEach((option) => {
      const btn = document.createElement('button')
      btn.type = 'button'
      btn.textContent = option.label
      btn.style.display = 'block'
      btn.style.width = '100%'
      btn.style.textAlign = 'left'
      btn.style.border = 'none'
      btn.style.background = 'none'
      btn.style.padding = '6px 8px'
      btn.style.fontSize = '12px'
      btn.style.color = '#111827'
      btn.style.cursor = 'pointer'
      btn.addEventListener('mouseover', () => { btn.style.background = '#f3f4f6' })
      btn.addEventListener('mouseout', () => { btn.style.background = 'none' })
      btn.addEventListener('click', (event) => {
        event.preventDefault()
        event.stopPropagation()
        this.downloadCollectionFile(collectionId, option.id)
        this.closeCollectionDownloadMenu()
      })
      menu.appendChild(btn)
    })

    document.body.appendChild(menu)
    const anchorRect = anchorEl.getBoundingClientRect()
    let left = anchorRect.right - menu.offsetWidth
    let top = anchorRect.bottom + 6
    if (left < 8) left = 8
    if (top + menu.offsetHeight > window.innerHeight - 8) {
      top = Math.max(8, anchorRect.top - menu.offsetHeight - 6)
    }
    menu.style.left = `${left}px`
    menu.style.top = `${top}px`

    const onDocumentPointerDown = (event) => {
      if (!menu.contains(event.target) && !anchorEl.contains(event.target)) {
        this.closeCollectionDownloadMenu()
      }
    }
    const onWindowResize = () => this.closeCollectionDownloadMenu()

    document.addEventListener('mousedown', onDocumentPointerDown)
    window.addEventListener('resize', onWindowResize)

    this.activeCollectionDownloadMenu = {
      collectionId: String(collectionId),
      collectionLabel: String(collectionLabel || ''),
      element: menu,
      onDocumentPointerDown,
      onWindowResize
    }
  }

  closeCollectionDownloadMenu() {
    if (!this.activeCollectionDownloadMenu) return
    const { element, onDocumentPointerDown, onWindowResize } = this.activeCollectionDownloadMenu
    if (element?.parentNode) {
      element.parentNode.removeChild(element)
    }
    if (onDocumentPointerDown) {
      document.removeEventListener('mousedown', onDocumentPointerDown)
    }
    if (onWindowResize) {
      window.removeEventListener('resize', onWindowResize)
    }
    this.activeCollectionDownloadMenu = null
  }

  downloadCollectionFile(collectionId, exportFormat) {
    if (!this.projectIdentifier || !collectionId || !exportFormat) return
    const currentLoomFile = this.controller?.getCurrentLoomFileForRequest?.() || this.controller?.currentLoomFile || ''
    if (!currentLoomFile) {
      alert('Missing loom file context for export')
      return
    }
    const params = new URLSearchParams({
      collection_id: String(collectionId),
      export_format: String(exportFormat),
      loom_file: String(currentLoomFile)
    })
    window.location.assign(`/projects/${encodeURIComponent(this.projectIdentifier)}/download_gene_set_collection?${params.toString()}`)
  }
}
