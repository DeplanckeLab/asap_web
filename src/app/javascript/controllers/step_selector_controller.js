import { Controller } from "@hotwired/stimulus"
import consumer from "channels/consumer"
import { applyCspNonce } from "lib/csp_nonce"

console.log('[StepSelectorController] File loaded')

// Check if element exists on page load
if (typeof document !== 'undefined') {
  document.addEventListener('DOMContentLoaded', function() {
    const element = document.querySelector('[data-controller*="step-selector"]')
    console.log('[StepSelectorController] DOMContentLoaded - element found:', element)
    if (element) {
      console.log('[StepSelectorController] Element HTML:', element.outerHTML.substring(0, 300))
    } else {
      console.warn('[StepSelectorController] Element not found on DOMContentLoaded!')
      // Try again after a delay
      setTimeout(function() {
        const element2 = document.querySelector('[data-controller*="step-selector"]')
        console.log('[StepSelectorController] Delayed check - element found:', element2)
      }, 1000)
    }
  })
  
  // Also check immediately if DOM is already loaded
  if (document.readyState === 'complete' || document.readyState === 'interactive') {
    const element = document.querySelector('[data-controller*="step-selector"]')
    console.log('[StepSelectorController] Immediate check - element found:', element)
  }
}

export default class extends Controller {
  static targets = ["resultsContainer", "emptyState", "loadingState", "content", "stepsPanel", "stepsPanelMobile", "stepHelpModal", "stepHelpTitle", "stepHelpBody"]
  static values = {
    projectId: Number,
    projectKey: String,
    statusIcons: Array,
    runStatusBadges: Object,
    loadRunPanel: Boolean,
    loadSubView: Boolean,
    subViewStepId: Number,
    loomFile: String,
    stepIdToName: Object,
    parsingStepId: Number
  }

  get projectIdentifier() {
    return this.projectKeyValue || this.projectIdValue
  }

  // LocalStorage key helpers for state persistence
  getStorageKey(suffix) {
    return `project_${this.projectIdValue}_analysis_${suffix}`
  }

  saveState(stepId, contentType = 'step', runId = null) {
    try {
      const state = {
        stepId: stepId ? stepId.toString() : null,
        contentType: contentType, // 'step', 'run', 'form'
        runId: runId ? runId.toString() : null,
        timestamp: Date.now()
      }
      localStorage.setItem(this.getStorageKey('state'), JSON.stringify(state))
      console.log('[StepSelectorController] State saved:', state)
    } catch (e) {
      console.warn('[StepSelectorController] Failed to save state to localStorage:', e)
    }
  }

  loadState() {
    try {
      const stateJson = localStorage.getItem(this.getStorageKey('state'))
      if (stateJson) {
        const state = JSON.parse(stateJson)
        // Check if state is not too old (24 hours)
        const maxAge = 24 * 60 * 60 * 1000
        if (state.timestamp && (Date.now() - state.timestamp) < maxAge) {
          console.log('[StepSelectorController] State loaded:', state)
          return state
        } else {
          console.log('[StepSelectorController] State expired, clearing')
          localStorage.removeItem(this.getStorageKey('state'))
        }
      }
    } catch (e) {
      console.warn('[StepSelectorController] Failed to load state from localStorage:', e)
    }
    return null
  }

  connect() {
    console.log('[StepSelectorController] CONNECT METHOD CALLED!')
    try {
      // Register reset-parsing navigation first so early returns below cannot skip it.
      this.boundResetParsingClick = (event) => {
        const target = event.target instanceof Element ? event.target : null
        if (!target) return
        const button = target.closest('[data-reset-parsing-url]')
        if (!button) return

        const url = button.getAttribute('data-reset-parsing-url')
        if (!url) return

        event.preventDefault()
        event.stopPropagation()
        if (typeof event.stopImmediatePropagation === 'function') {
          event.stopImmediatePropagation()
        }
        window.location.assign(url)
      }
      document.addEventListener('click', this.boundResetParsingClick, true)

      console.log('[StepSelectorController] ===== CONNECTED =====')
      console.log('[StepSelectorController] Project ID:', this.projectIdValue)
      console.log('[StepSelectorController] Element:', this.element)
      console.log('[StepSelectorController] Element HTML:', this.element.outerHTML.substring(0, 200))
      
      // Check if required targets exist
      if (!this.hasEmptyStateTarget) {
        console.warn('[StepSelectorController] emptyState target not found')
      }
      if (!this.hasLoadingStateTarget) {
        console.warn('[StepSelectorController] loadingState target not found')
      }
      if (!this.hasContentTarget) {
        console.warn('[StepSelectorController] content target not found')
      }
      if (!this.hasResultsContainerTarget) {
        console.warn('[StepSelectorController] resultsContainer target not found')
      }
      if (!this.hasStepsPanelTarget) {
        console.warn('[StepSelectorController] stepsPanel target not found')
      } else {
        console.log('[StepSelectorController] stepsPanel target found:', this.stepsPanelTarget)
      }
    // Track currently displayed step
    this.currentStepId = null
    this._stepResultsRequestSeq = 0
    console.log('[StepSelectorController] Initial currentStepId set to:', this.currentStepId)
    this._refreshingStepsPanel = false
    this._refreshingStepsPanelPromise = null
    this.statusUpdateDebounceMs = 350
    this.pendingStatusByStepId = new Map()
    this.statusUpdateFlushTimer = null
    this._runStatusFetchSeqByRunId = new Map()
    this._initialPanelRevealDone = false
    this._pendingLoadStepId = null
    this._isBootstrapping = true
    this._hasLoadedInitialStep = false
    this._realtimeReloadCooldownUntil = Date.now() + 4000

    this.boundStepHelpCapture = this.onStepHelpCaptureClick.bind(this)
    this.element.addEventListener('click', this.boundStepHelpCapture, true)
    
    // Remove any blue background from server-rendered steps (all should be white)
    // This ensures consistency with the new design
    // DO NOT reset borders - server already sets them correctly based on @selected_step_id
    const allSteps = this.element.querySelectorAll('[data-step-id]')
    allSteps.forEach((stepEl) => {
      stepEl.classList.remove('bg-blue-600')
      stepEl.style.backgroundColor = ''
      if (!stepEl.classList.contains('bg-white')) {
        stepEl.classList.add('bg-white')
      }
      // Remove white text
      const textElements = stepEl.querySelectorAll('strong, small, span:not(.badge)')
      textElements.forEach((el) => {
        el.classList.remove('text-white')
      })
      // Border is already set correctly by server based on @selected_step_id, don't modify it
    })
    
    // Check URL parameters
    const urlParams = new URLSearchParams(window.location.search)
    const runIdFromUrl = urlParams.get('run_id')
    const stepIdFromUrl = urlParams.get('step_id')
    const showFormFromUrl = urlParams.get('show_form')
    const forceShowFormFromUrl = urlParams.get('force_show_form')
    const panelModeFromUrl = urlParams.get('panel_mode')
    const loomFileFromUrl = urlParams.get('loom_file')
    const hasTransientUrlParams = !!(
      runIdFromUrl ||
      stepIdFromUrl ||
      showFormFromUrl ||
      forceShowFormFromUrl ||
      panelModeFromUrl ||
      loomFileFromUrl ||
      urlParams.get('sub_view') ||
      urlParams.get('de_fdr') ||
      urlParams.get('de_fc') ||
      urlParams.get('markers_fdr') ||
      urlParams.get('markers_fc') ||
      urlParams.get('markers_max_genes') ||
      urlParams.get('markers_highlight') ||
      urlParams.get('markers_analysis') ||
      urlParams.get('ge_fdr') ||
      urlParams.get('gene_list_run_id') ||
      urlParams.get('gene_list_type') ||
      urlParams.get('gene_list_de_annot_id') ||
      urlParams.get('geneset_list_run_id') ||
      urlParams.get('geneset_list_type')
    )
    
    // Check if server says to load run panel (false when step has a custom partial like _parsing.html.erb)
    const shouldLoadRunPanel = this.hasLoadRunPanelValue ? this.loadRunPanelValue : false
    const shouldLoadSubView = this.hasLoadSubViewValue ? this.loadSubViewValue : false
    const subViewStepId = this.hasSubViewStepIdValue ? this.subViewStepIdValue : null
    console.log('[StepSelectorController] loadRunPanelValue:', shouldLoadRunPanel, 'loadSubViewValue:', shouldLoadSubView, 'subViewStepId:', subViewStepId)
    
    // If server already rendered the sub_view content into the page, just set up state and return
    if (shouldLoadSubView && subViewStepId) {
      console.log('[StepSelectorController] Sub-view content server-rendered, setting up state for step:', subViewStepId)
      this.currentStepId = subViewStepId.toString()
      this.element.setAttribute('data-current-step-id', subViewStepId.toString())
      this.updateActiveStep(subViewStepId)
      this.saveState(subViewStepId, 'step', null)
      this._executeInlineScripts()
      this.subscribeToProject()
      this._cleanUrlParams()
      this._initialPanelRevealDone = true
      return
    }

    // If server already rendered the run panel content into the page, just set up state and return
    if (shouldLoadRunPanel && stepIdFromUrl) {
      console.log('[StepSelectorController] Run panel content server-rendered, setting up state for step:', stepIdFromUrl)
      this.currentStepId = stepIdFromUrl.toString()
      this.element.setAttribute('data-current-step-id', stepIdFromUrl.toString())
      this.updateActiveStep(stepIdFromUrl)
      this.saveState(stepIdFromUrl, 'run', runIdFromUrl)
      this._executeInlineScripts()
      this.subscribeToProject()
      this._cleanUrlParams()
      this._initialPanelRevealDone = true
      return
    }

    // Normal flow: load step results
    // If panel_mode=graph is requested, do not auto-load a step here.
    // The analysis view script will load the graph into the right panel.
    if (panelModeFromUrl === 'graph') {
      console.log('[StepSelectorController] panel_mode=graph detected, skipping initial auto step load')
      if (hasTransientUrlParams) {
        this._cleanUrlParams()
      }
      this.subscribeToProject()
      return
    }

    // Wait for steps panel to be loaded before trying to select a step
    // The steps panel might be loaded asynchronously via refreshStepsPanel
    const controller = this
    
    // Check if we should restore state from localStorage (no URL params)
    const savedState = this.loadState()
    const shouldRestoreState = !stepIdFromUrl && !runIdFromUrl && savedState && savedState.stepId
    console.log('[StepSelectorController] Should restore state:', shouldRestoreState, savedState)
    
    const trySelectStep = function() {
      // Priority 1: URL params
      if (stepIdFromUrl) {
        // Select the step from URL parameter
        console.log('[StepSelectorController] Found step_id in URL:', stepIdFromUrl)
        const stepElement = controller.element.querySelector(`[data-step-id="${stepIdFromUrl}"]`)
        console.log('[StepSelectorController] Step element found:', stepElement)
        if (stepElement) {
          const stepId = stepElement.getAttribute('data-step-id')
          console.log('[StepSelectorController] Loading step results for step_id:', stepId)
          controller.currentStepId = stepId.toString()
          controller.element.setAttribute('data-current-step-id', stepId.toString())
          controller.updateActiveStep(stepId)
          if (runIdFromUrl && !controller.isParsingStepId(stepId) && !controller.stepUsesCustomResultsView(stepId) && typeof loadRunInRightPanel === 'function') {
            controller.saveState(stepId, 'run', runIdFromUrl)
            setTimeout(() => {
              loadRunInRightPanel(`/runs/${runIdFromUrl}`, stepId)
            }, 0)
            return true
          }
          const extraQueryParts = []
          if (showFormFromUrl === '1') extraQueryParts.push('show_form=1')
          if (forceShowFormFromUrl === '1') extraQueryParts.push('force_show_form=1')
          const extraQuery = extraQueryParts.length ? `&${extraQueryParts.join('&')}` : ''
          if (controller.isParsingStepId(stepId)) {
            controller.loadParsingStepResults(stepId, 'connect:url_step')
          } else {
            controller.loadStepResults(stepId, stepElement, true, extraQuery, 'connect:url_step')
          }
          return true
        } else if (controller.isParsingStepId(stepIdFromUrl)) {
          controller.currentStepId = stepIdFromUrl.toString()
          controller.element.setAttribute('data-current-step-id', stepIdFromUrl.toString())
          controller.updateActiveStep(stepIdFromUrl)
          controller.loadParsingStepResults(stepIdFromUrl, 'connect:url_step_no_element')
          return true
        } else {
          console.warn('[StepSelectorController] Step element not found for step_id:', stepIdFromUrl)
          console.log('[StepSelectorController] Available step elements:', Array.from(controller.element.querySelectorAll('[data-step-id]')).map(el => el.getAttribute('data-step-id')))
          return false
        }
      }
      
      // Priority 2: Restore from localStorage
      if (shouldRestoreState) {
        console.log('[StepSelectorController] Restoring state from localStorage:', savedState)
        const stepElement = controller.element.querySelector(`[data-step-id="${savedState.stepId}"]`)
        if (stepElement) {
          const stepId = savedState.stepId
          console.log('[StepSelectorController] Restoring step_id from localStorage:', stepId)
          controller.currentStepId = stepId.toString()
          controller.element.setAttribute('data-current-step-id', stepId.toString())
          
          // If saved state was showing a run, load the run directly
          // (except for parsing, which always uses its own results view).
          if (savedState.contentType === 'run' && savedState.runId && !controller.isParsingStepId(stepId) && !controller.stepUsesCustomResultsView(stepId)) {
            console.log('[StepSelectorController] Restoring run panel for run_id:', savedState.runId)
            // Hide empty state and loading state, show loading
            if (controller.hasEmptyStateTarget) {
              controller.emptyStateTarget.style.display = 'none'
            }
            if (controller.hasLoadingStateTarget) {
              controller.loadingStateTarget.style.display = 'block'
            }
            
            // Load run panel - use global function from _analysis.html.erb
            setTimeout(() => {
              if (typeof loadRunInRightPanel === 'function') {
                loadRunInRightPanel(`/runs/${savedState.runId}`, stepId)
              } else {
                // Fallback to loading step results
                controller.loadStepResults(stepId, stepElement, true, '', 'connect:restore_state_run_fallback')
              }
            }, 100)
            return true
          }
          
          if (controller.isParsingStepId(stepId)) {
            controller.loadParsingStepResults(stepId, 'connect:restore_state_step')
          } else {
            controller.loadStepResults(stepId, stepElement, true, '', 'connect:restore_state_step')
          }
          return true
        } else {
          console.warn('[StepSelectorController] Saved step element not found for step_id:', savedState.stepId)
          // Clear invalid saved state
          localStorage.removeItem(controller.getStorageKey('state'))
        }
      }
      
      // Priority 3: First available step
      console.log('[StepSelectorController] No step_id in URL or localStorage, selecting first available step')
      return controller.selectFirstAvailableStep()
    }
    
    // Try immediately, then retry after a short delay if steps panel isn't ready
    if (!trySelectStep()) {
      console.log('[StepSelectorController] Steps panel not ready, retrying after refresh...')
      this.refreshStepsPanel('connect:retry_steps_panel')
      setTimeout(function() {
        if (!trySelectStep()) {
          console.warn('[StepSelectorController] Still couldn\'t find step, falling back to first available')
          controller.selectFirstAvailableStep()
        }
      }, 500)
    }

    // Ensure deep-link/transient params are always cleaned, including non-server-rendered flows.
    if (hasTransientUrlParams) {
      setTimeout(() => {
        this._cleanUrlParams()
      }, 300)
    }

      // Subscribe to websocket updates for this project
      this.subscribeToProject()
      console.log('[StepSelectorController] Initial setup complete, currentStepId:', this.currentStepId)
    } catch (error) {
      console.error('[StepSelectorController] Error in connect():', error)
      console.error('[StepSelectorController] Error stack:', error.stack)
    }
  }

  disconnect() {
    this.clearStepPanelFlash()
    if (this.boundStepHelpCapture) {
      this.element.removeEventListener('click', this.boundStepHelpCapture, true)
      this.boundStepHelpCapture = null
    }
    this.closeStepHelp()
    if (this.statusUpdateFlushTimer) {
      clearTimeout(this.statusUpdateFlushTimer)
      this.statusUpdateFlushTimer = null
    }
    if (this.pendingStatusByStepId) {
      this.pendingStatusByStepId.clear()
    }
    if (this.boundResetParsingClick) {
      document.removeEventListener('click', this.boundResetParsingClick, true)
      this.boundResetParsingClick = null
    }
    this.unsubscribeFromProject()
  }

  onStepHelpCaptureClick(event) {
    const el = event.target
    if (!el || typeof el.closest !== 'function') return
    const trigger = el.closest('[data-step-help-trigger]')
    if (!trigger || !this.element.contains(trigger)) return
    event.stopPropagation()
    this.openStepHelp(trigger)
  }

  openStepHelp(trigger) {
    if (!this.hasStepHelpModalTarget || !this.hasStepHelpTitleTarget || !this.hasStepHelpBodyTarget) return

    const title = (trigger.dataset.stepHelpTitle || 'Step').trim()
    const available = trigger.dataset.stepHelpAvailable === 'true'
    const detail = (trigger.dataset.stepHelpDetail || '').trim()

    this.stepHelpTitleTarget.textContent = title
    this.fillStepHelpBody(available, detail)

    this.stepHelpModalTarget.classList.remove('hidden')
    document.body.classList.add('overflow-hidden')
  }

  fillStepHelpBody(available, detail) {
    const body = this.stepHelpBodyTarget
    while (body.firstChild) body.removeChild(body.firstChild)

    if (available) {
      const p = document.createElement('p')
      p.className = 'text-gray-700 m-0 leading-relaxed'
      p.textContent = 'All required inputs for this step are available. You can open it from the pipeline list.'
      body.appendChild(p)
      return
    }

    const intro = document.createElement('p')
    intro.className = 'text-gray-800 font-medium m-0 mb-3 leading-relaxed'
    intro.textContent = 'This step is not available yet because some inputs are still missing.'
    body.appendChild(intro)

    if (!detail) {
      const p = document.createElement('p')
      p.className = 'text-gray-600 m-0 leading-relaxed'
      p.textContent = 'No further detail is available. If this persists, try refreshing the page.'
      body.appendChild(p)
      return
    }

    const prefix = /^Missing inputs:\s*/i
    let remainder = detail
    if (prefix.test(detail)) {
      remainder = detail.replace(prefix, '').trim()
    }

    const parts = remainder.split(/\s*;\s*/).map((s) => s.trim()).filter(Boolean)
    if (parts.length <= 1) {
      const p = document.createElement('p')
      p.className = 'text-gray-700 m-0 leading-relaxed'
      p.textContent = remainder
      body.appendChild(p)
      return
    }

    const ul = document.createElement('ul')
    ul.className = 'list-disc pl-5 m-0 mt-2 space-y-2 text-gray-700 leading-relaxed'
    parts.forEach((part) => {
      const li = document.createElement('li')
      li.textContent = part
      ul.appendChild(li)
    })
    body.appendChild(ul)
  }

  closeStepHelp() {
    if (!this.hasStepHelpModalTarget) return
    this.stepHelpModalTarget.classList.add('hidden')
    document.body.classList.remove('overflow-hidden')
  }

  closeStepHelpOnEscape(event) {
    if (event.key !== 'Escape') return
    if (!this.hasStepHelpModalTarget || this.stepHelpModalTarget.classList.contains('hidden')) return
    event.preventDefault()
    this.closeStepHelp()
  }

  stopStepHelpPanelClick(event) {
    event.stopPropagation()
  }

  subscribeToProject() {
    if (!this.projectIdValue) {
      console.error('[StepSelectorController] No project ID provided')
      return
    }

    console.log(`[StepSelectorController] ===== SUBSCRIBING TO PROJECT =====`)
    console.log(`[StepSelectorController] Project ID: ${this.projectIdValue}`)
    console.log(`[StepSelectorController] Consumer:`, consumer)

    this.subscription = consumer.subscriptions.create(
      {
        channel: "ProjectChannel",
        project_id: this.projectIdValue
      },
      {
        connected: () => {
          console.log(`[StepSelectorController] ===== WEBSOCKET CONNECTED =====`)
          console.log(`[StepSelectorController] Connected to ProjectChannel for project ${this.projectIdValue}`)
          if (this._hasLoadedInitialStep && !this._isBootstrapping) {
            this.reconcileCurrentStepOnConnect()
          } else {
            console.log('[StepSelectorController] Skip reconcile on initial websocket connect during bootstrap')
          }
        },
        disconnected: () => {
          console.warn(`[StepSelectorController] ===== WEBSOCKET DISCONNECTED =====`)
          console.warn(`[StepSelectorController] Disconnected from ProjectChannel for project ${this.projectIdValue}`)
        },
        rejected: () => {
          console.error(`[StepSelectorController] ===== WEBSOCKET REJECTED =====`)
          console.error(`[StepSelectorController] Subscription rejected for project ${this.projectIdValue}`)
        },
        received: (data) => {
          if (data && (data.event === 'queue_position_changed' || data.event === 'publication_progress')) {
            return
          }
          console.log('[RSC.received] event=', data && data.event, 'has_run_status=', !!(data && data.run_status), 'step_id=', data && data.step_id)
          if (data && data.event === 'run_status_changed' && data.run_status) {
            this.applyRunStatusChange(data)
            return
          }
          this.scheduleStatusUpdate(data)
        }
      }
    )
    
    console.log(`[StepSelectorController] Subscription created:`, this.subscription)
  }

  unsubscribeFromProject() {
    if (this.subscription) {
      console.log(`[StepSelectorController] Unsubscribing from project ${this.projectIdValue}`)
      this.subscription.unsubscribe()
      this.subscription = null
    }
  }

  scheduleStatusUpdate(data) {
    if (!data) {
      return
    }

    const sid = data.step_id != null && data.step_id !== '' ? String(data.step_id) : null

    // Do not debounce terminal updates (completed/failed): they must be applied
    // immediately so left/right panels switch as soon as a step ends.
    const isTerminal = this.isTerminalStepUpdate(data)
    if (isTerminal) {
      if (this.statusUpdateFlushTimer) {
        clearTimeout(this.statusUpdateFlushTimer)
        this.statusUpdateFlushTimer = null
      }
      const pendingEntries = Array.from(this.pendingStatusByStepId.entries())
      this.pendingStatusByStepId.clear()
      pendingEntries.forEach(([key, payload]) => {
        if (sid && key === sid) {
          return
        }
        this.handleStatusUpdate(payload)
      })
      this.handleStatusUpdate(data)
      return
    }

    if (!sid) {
      this.handleStatusUpdate(data)
      return
    }

    const newTs = data.project_updated_at != null ? Number(data.project_updated_at) : null
    const prev = this.pendingStatusByStepId.get(sid)
    const prevTs = prev && prev.project_updated_at != null ? Number(prev.project_updated_at) : null
    if (prev && Number.isFinite(prevTs) && Number.isFinite(newTs) && newTs < prevTs) {
      return
    }

    this.pendingStatusByStepId.set(sid, data)

    if (this.statusUpdateFlushTimer) {
      clearTimeout(this.statusUpdateFlushTimer)
    }
    this.statusUpdateFlushTimer = setTimeout(() => {
      this.statusUpdateFlushTimer = null
      const batch = Array.from(this.pendingStatusByStepId.values())
      this.pendingStatusByStepId.clear()
      batch.forEach((payload) => {
        this.handleStatusUpdate(payload)
      })
    }, this.statusUpdateDebounceMs)
  }

  sumWebsocketStepRunCounts(data) {
    const counts = data && data.h_nber_analyses
    if (!counts || typeof counts !== 'object') return 0
    return Object.values(counts).reduce((sum, v) => sum + (parseInt(v, 10) || 0), 0)
  }

  reconcileCurrentStepOnConnect() {
    // Reconciliation pass for cases where terminal updates were missed during
    // websocket reconnects: pull current aggregate state and refresh parsing UI.
    const currentStepId = this.currentStepId || this.element.getAttribute('data-current-step-id')
    if (!currentStepId) return

    const currentStepEl = this.element.querySelector(`[data-step-id="${currentStepId}"]`)
    if (!currentStepEl) return

    const currentStepName = (currentStepEl.getAttribute('data-step-name') || '').toString().toLowerCase()
    if (currentStepName !== 'parsing') return

    const url = `/projects/${this.projectIdentifier}/run_counts`

    fetch(url, {
      method: 'GET',
      headers: {
        'Accept': 'application/json',
        'X-Requested-With': 'XMLHttpRequest'
      },
      credentials: 'same-origin'
    })
      .then((response) => {
        if (!response.ok) {
          throw new Error(`HTTP ${response.status}`)
        }
        return response.json()
      })
      .then((counts) => {
        const running = parseInt(counts.running ?? 0, 10) || 0
        const success = parseInt(counts.success ?? 0, 10) || 0
        const failed = parseInt(counts.failed ?? 0, 10) || 0
        const isTerminal = running === 0 && (success > 0 || failed > 0)
        if (!isTerminal) return

        const sameStepLoadInFlight =
          this._pendingLoadStepId &&
          this._pendingLoadStepId.toString() === currentStepId.toString()
        if (sameStepLoadInFlight) return

        const sameStepJustLoaded =
          this._lastLoadedStepId &&
          this._lastLoadedStepId.toString() === currentStepId.toString() &&
          this._lastStepResultsLoadedAt &&
          (Date.now() - this._lastStepResultsLoadedAt) < 3000
        if (sameStepJustLoaded) return

        if (this.isParsingStepId(currentStepId)) {
          this.loadParsingStepResults(currentStepId, 'reconcileCurrentStepOnConnect')
        } else {
          this.loadStepResults(currentStepId, currentStepEl, false)
        }
      })
      .catch((error) => {
        console.warn('[StepSelectorController] reconcileCurrentStepOnConnect failed:', error)
      })
  }

  isTerminalStepUpdate(data) {
    if (!data) return false

    const parsingStatus = this.normalizeStatusName(data.parsing_status)
    if (this.isTerminalParsingStatus(parsingStatus)) {
      return true
    }

    if (parsingStatus && this.isParsingInProgressStatus(parsingStatus)) {
      return true
    }

    const counts = data.h_nber_analyses
    if (!counts) return false

    const pending = parseInt(counts[1] ?? counts['1'] ?? 0, 10) || 0
    const running = parseInt(counts[2] ?? counts['2'] ?? 0, 10) || 0
    const success = parseInt(counts[3] ?? counts['3'] ?? 0, 10) || 0
    const failed = parseInt(counts[4] ?? counts['4'] ?? 0, 10) || 0

    if (pending > 0 || running > 0) {
      return true
    }

    return pending === 0 && running === 0 && (success > 0 || failed > 0)
  }

  // Direct, push-based run status update path.
  //
  // Triggered by the server via the "run_status_changed" websocket event.
  // The payload carries both step-level counts (same shape as
  // ProjectBroadcastJob output, so the left panel icon and the page header
  // can be updated exactly like before) AND a run_status block with the
  // fields updateRunStatusInDOM needs, so we can update the specific run
  // row directly without a follow-up HTTP fetch. This replaces the
  // broadcast -> fetch /run_status?run_id=... roundtrip that was causing
  // the right panel to lag behind or miss updates.
  applyRunStatusChange(data) {
    console.log('[RSC.applyRunStatusChange] received', {
      bootstrapping: this._isBootstrapping,
      step_id: data && data.step_id,
      run_status: data && data.run_status,
      hasContentTarget: this.hasContentTarget
    })
    if (this._isBootstrapping) {
      console.log('[RSC.applyRunStatusChange] skip: bootstrapping')
      return
    }

    this.updateHeaderStatusSummary(data)

    const stepIdStr = data.step_id != null ? String(data.step_id) : null
    if (stepIdStr) {
      // Pass skipRightPanelReload=true because applyRunStatusChange below
      // already handles the right panel refresh authoritatively based on the
      // run_status payload (summary panel patch + loadRunInRightPanel, runs
      // table row in-place patch, or single-run intermediate-status reload).
      // updateStepStatusBadge's built-in success/failed -> loadStepResults
      // reload would otherwise trigger a second right-panel swap ~300ms
      // after our own reload, which is the "double refresh on success" the
      // user was seeing.
      this.refreshStepsPanelIfNeeded(data, stepIdStr, () => {
        this.updateStepStatusBadge(stepIdStr, data, { skipRightPanelReload: true })
      })
    }

    const runStatus = data.run_status
    if (!runStatus || runStatus.run_id == null || !this.hasContentTarget) {
      return
    }

    const runRow = this.contentTarget.querySelector(
      `tr[data-run-id="${runStatus.run_id}"]`
    )
    if (runRow) {
      this.updateRunStatusInDOM(runRow, runStatus)
    }

    // Keep forms / subviews stable while runs finish in background.
    // A full right-panel reload would wipe filters, pagination, scroll, and
    // unsaved form input (see shouldPreserveRightPanel). Offer a manual
    // refresh hint instead when a run for this step just succeeded.
    if (this.shouldPreserveRightPanel()) {
      const statusIdNum = runStatus.status_id != null ? parseInt(runStatus.status_id, 10) : null
      if (statusIdNum === 3) {
        this.offerSubviewRefresh(runStatus)
      }
      return
    }

    const currentStepIdNum = this.currentStepId ? parseInt(this.currentStepId) : null
    const runStepIdNum = runStatus.step_id != null ? parseInt(runStatus.step_id) : null

    // Right panel stays locked on the step currently shown. Left-panel badges
    // above already ran; do not navigate to another step when a background run finishes.
    if (currentStepIdNum && runStepIdNum && currentStepIdNum !== runStepIdNum) {
      console.log('[RSC.applyRunStatusChange] skip right panel: run step differs from shown step', {
        currentStepId: currentStepIdNum,
        runStepId: runStepIdNum,
        runId: runStatus.run_id
      })
      return
    }

    // Decide how to refresh the right panel based on what it is currently
    // showing. Three mutually-exclusive cases:
    //
    // 1. #run_result_summary_panel for this run (single-run summary, the
    //    terminal-state "details" view rendered by runs/_panel.html.erb).
    //    -> patch the header status pill synchronously, then reload the full
    //       summary via loadRunInRightPanel so the body (metadata, figures,
    //       results) reflects the new state.
    //
    // 2. A runs table row for this run (multiple_runs step).
    //    -> updateRunStatusInDOM has already patched the row above; no panel
    //       reload is needed.
    //
    // 3. The single-run intermediate-status view (see
    //    projects/views/_single_run_intermediate_status.html.erb). That
    //    partial renders completely different markup for status_id 1/6
    //    ("waiting") vs 2 ("running"), and on terminal transitions the step
    //    switches to std_step entirely. There is no stable element to patch,
    //    so we reload the full step_results panel.
    const runSummaryPanel = this.contentTarget.querySelector('#run_result_summary_panel')
    const panelRunId = runSummaryPanel && runSummaryPanel.getAttribute('data-run-id')
    const panelStepId = runSummaryPanel && runSummaryPanel.getAttribute('data-step-id')
    const panelStepNum = panelStepId ? parseInt(panelStepId, 10) : null
    const panelStepMatchesShown =
      currentStepIdNum &&
      (panelStepNum === currentStepIdNum || runStepIdNum === currentStepIdNum)
    const panelMatchesRun = !!(
      runSummaryPanel &&
      panelRunId &&
      String(panelRunId) === String(runStatus.run_id) &&
      panelStepMatchesShown
    )
    console.log('[RSC.applyRunStatusChange] panel lookup', {
      foundPanel: !!runSummaryPanel,
      panelRunId: panelRunId,
      panelStepId: panelStepId,
      foundRunRow: !!runRow,
      targetRunId: runStatus.run_id,
      currentStepId: currentStepIdNum,
      runStepId: runStepIdNum,
      match: panelMatchesRun
    })

    const stepForPanel = currentStepIdNum || runStepIdNum

    if (panelMatchesRun) {
      this.updateRunSummaryPanelBadge(runSummaryPanel, runStatus)

      clearTimeout(this.reloadTimeout)
      this.reloadTimeout = setTimeout(() => {
        if (!this.isShowingStep(stepForPanel) || this.shouldPreserveRightPanel()) {
          return
        }
        if (this.isParsingStepId(stepForPanel)) {
          this.loadParsingStepResults(stepForPanel, 'run_status_changed:parsing_results')
          return
        }
        if (this.stepUsesCustomResultsView(stepForPanel)) {
          const stepElForReload = this.element.querySelector(`[data-step-id="${stepForPanel}"]`)
          this.loadStepResults(stepForPanel, stepElForReload, false, '', 'run_status_changed:custom_view_panel')
          return
        }
        if (typeof loadRunInRightPanel === 'function') {
          console.log('[RSC.applyRunStatusChange] firing loadRunInRightPanel', {
            runId: runStatus.run_id,
            stepId: stepForPanel
          })
          loadRunInRightPanel(`/runs/${runStatus.run_id}`, String(stepForPanel))
        } else {
          console.warn('[RSC.applyRunStatusChange] loadRunInRightPanel is NOT defined')
        }
      }, 0)
      return
    }

    if (runRow) {
      // Row has been patched in-place; nothing else to do for this run.
      return
    }

    // Case 3: neither the summary panel nor a runs table row for this run is
    // on screen. That means the right panel is currently rendering
    // _single_run_intermediate_status (see
    // projects/views/_single_run_intermediate_status.html.erb), whose markup
    // differs between statuses 1/6 ("waiting") and 2 ("running"), and which
    // switches to the full run summary panel on terminal states (3/4).
    //
    // Transitions within intermediate states (e.g. 1/6 -> 2) require the
    // step_results view to be re-rendered because the partial itself changes.
    // For terminal transitions (2 -> 3 or 2 -> 4), the step now renders
    // _std_step whose only job is to auto-open the run summary panel via
    // loadRunInRightPanel; going through loadStepResults first would cost an
    // extra HTTP round-trip and an extra visible DOM swap for no benefit, so
    // we skip straight to loadRunInRightPanel.
    if (runStepIdNum && currentStepIdNum && runStepIdNum === currentStepIdNum) {
      const statusIdNum = runStatus.status_id != null ? parseInt(runStatus.status_id, 10) : null
      const isTerminalStatus = statusIdNum === 3 || statusIdNum === 4
      const runKey = String(runStatus.run_id)
      this._lastIntermediateRunStatus = this._lastIntermediateRunStatus || {}
      const prevStatusId = this._lastIntermediateRunStatus[runKey]

      if (prevStatusId === statusIdNum && !isTerminalStatus) {
        return
      }
      this._lastIntermediateRunStatus[runKey] = statusIdNum

      const stepEl = this.element.querySelector(`[data-step-id="${currentStepIdNum}"]`)

      clearTimeout(this.reloadTimeout)
      this.reloadTimeout = setTimeout(() => {
        if (!this.isShowingStep(currentStepIdNum) || this.shouldPreserveRightPanel()) {
          return
        }
        if (isTerminalStatus && this.isParsingStepId(currentStepIdNum)) {
          this.loadParsingStepResults(currentStepIdNum, 'run_status_changed:parsing_terminal')
          return
        }
        if (isTerminalStatus && this.stepUsesCustomResultsView(currentStepIdNum)) {
          console.log('[RSC.applyRunStatusChange] firing loadStepResults for terminal transition to custom view', {
            stepId: currentStepIdNum,
            runId: runStatus.run_id,
            statusId: statusIdNum
          })
          this.loadStepResults(currentStepIdNum, stepEl, false, '', 'run_status_changed:terminal_custom_view')
          return
        }
        if (isTerminalStatus && typeof loadRunInRightPanel === 'function') {
          console.log('[RSC.applyRunStatusChange] firing loadRunInRightPanel for terminal transition from intermediate status', {
            stepId: currentStepIdNum,
            runId: runStatus.run_id,
            statusId: statusIdNum
          })
          loadRunInRightPanel(`/runs/${runStatus.run_id}`, String(currentStepIdNum))
          return
        }
        if (this.isParsingStepId(currentStepIdNum)) {
          this.loadParsingStepResults(currentStepIdNum, 'run_status_changed:intermediate')
        } else {
          console.log('[RSC.applyRunStatusChange] firing loadStepResults for intermediate status transition', {
            stepId: currentStepIdNum,
            runId: runStatus.run_id,
            statusId: statusIdNum
          })
          this.loadStepResults(currentStepIdNum, stepEl, false, '', 'run_status_changed')
        }
      }, 0)
    }
  }

  // True when the right panel is locked on the given step (user-selected or loaded).
  isShowingStep(stepId) {
    if (stepId == null || this.currentStepId == null) {
      return false
    }
    return String(this.currentStepId) === String(stepId)
  }

  // Reveal the right-panel content without forcing display:block.
  // New-run forms rely on CSS (application.css) setting display:flex on
  // [data-step-selector-target="content"]:has(.std-form) / :has(.cell-filtering-form-root)
  // so the action footer stays pinned. An inline display:block overrides that and
  // clips the footer behind the parent's overflow:hidden.
  showRightPanelContent() {
    if (!this.hasContentTarget) return
    this.contentTarget.style.removeProperty('display')
  }

  // True when the right panel is showing a form or step subview that must not
  // be replaced by a websocket-driven step_results / run-panel reload.
  shouldPreserveRightPanel() {
    if (!this.hasContentTarget) {
      return false
    }
    return !!(
      this.contentTarget.querySelector('.std-form') ||
      this.contentTarget.querySelector('#markers-container') ||
      this.contentTarget.querySelector('#de-filter-root') ||
      this.contentTarget.querySelector('#ge-filter-root') ||
      this.contentTarget.querySelector('#cluster-comparison-root') ||
      this.contentTarget.querySelector('#de-gene-list-root') ||
      this.contentTarget.querySelector('#de-viz-gene-list-root') ||
      this.contentTarget.querySelector('#ge-geneset-list-root')
    )
  }

  // Flash the sub-view header refresh control when a successful run finishes
  // for the step currently shown, without forcing a reload.
  offerSubviewRefresh(runStatus) {
    if (!this.hasContentTarget) return
    if (this.contentTarget.querySelector('.std-form')) return

    const runStepId = runStatus && runStatus.step_id != null ? String(runStatus.step_id) : null
    const currentStepId = this.currentStepId ? String(this.currentStepId) : null
    if (runStepId && currentStepId && runStepId !== currentStepId) return

    const root = this.contentTarget.querySelector('[data-subview-refreshable="true"]')
    if (!root) return
    const btn = root.querySelector('[data-subview-refresh-btn]')
    if (!btn) return

    btn.classList.add('subview-refresh-available')
    btn.title = 'New results available. Click to refresh.'
  }

  // Kept for any callers / debugging that still use the old name.
  isStableDeSubviewOpen() {
    return this.shouldPreserveRightPanel()
  }

  // Update the status pill in the right-panel summary header directly from the
  // websocket payload. The pill lives inside the sticky header of
  // #run_result_summary_panel (see app/views/runs/_panel.html.erb) and is the
  // first span.inline-flex.rounded-full in that header. We keep this in sync
  // with the Tailwind classes used in the ERB so the transition is visible
  // without waiting for the full panel reload.
  updateRunSummaryPanelBadge(panel, runStatus) {
    if (!panel || !runStatus) return
    const header = panel.querySelector('.border-b')
    if (!header) return
    const badge = header.querySelector('span.rounded-full')
    if (!badge) return

    const cfg = this.getStatusConfig(runStatus.status_id)
    const baseClasses = 'inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium'
    badge.className = `${baseClasses} ${cfg.bg} ${cfg.text}`
    badge.textContent = runStatus.status_name || cfg.name
  }

  handleStatusUpdate(data) {
    if (this._isBootstrapping) {
      return
    }

    // Keep the top header status summary synchronized from the same websocket payload.
    // This avoids stale header icons when another controller misses an update.
    this.updateHeaderStatusSummary(data)
    this.forceRefreshParsingPanelOnTerminalStatus(data)

    // Keep forms / subviews (new run, compare clusters, DE/markers/GE tables,
    // gene lists, …) open; only refresh left-panel badges.
    if (this.shouldPreserveRightPanel()) {
      const updateStepId = data.step_id ? parseInt(data.step_id) : null
      if (updateStepId && (data.h_nber_analyses || data.parsing_status)) {
        this.refreshStepsPanelIfNeeded(data, updateStepId, () => {
          this.updateStepStatusBadge(updateStepId.toString(), data, { skipRightPanelReload: true })
        })
      }
      return
    }

    // Preserve currentStepId before refresh (it might get lost during DOM replacement)
    const preservedStepId = this.currentStepId || this.element.getAttribute('data-current-step-id')

    // Convert step_id to number for comparison
    const updateStepId = data.step_id ? parseInt(data.step_id) : null

    // Store websocket data to update badge after panel refresh (since DOM gets replaced)
    const websocketData = data

    // Refresh the steps panel when step counts change; skip full DOM replacement
    // when nothing changed so running spinners keep animating in Chrome.
    this.refreshStepsPanelIfNeeded(websocketData, updateStepId, () => {
      if (updateStepId && (websocketData.h_nber_analyses || websocketData.parsing_status)) {
        this.updateStepStatusBadge(updateStepId.toString(), websocketData)
      }
    })

    // Restore currentStepId after refresh (DOM replacement might have cleared it)
    if (preservedStepId && !this.currentStepId) {
      this.currentStepId = preservedStepId
      this.element.setAttribute('data-current-step-id', preservedStepId)
    }

    const currentStepIdNum = this.currentStepId ? parseInt(this.currentStepId) : null

    // Update specific runs in the right panel if the update is for the currently displayed step
    // Instead of reloading the whole panel, only update status/time for runs that finished
    if (updateStepId && currentStepIdNum && updateStepId === currentStepIdNum) {
      // parsing_status is included on every project broadcast (see ProjectBroadcastJob#get_parsing_status).
      // Only treat non-terminal parsing_status as "parsing UI throttling" when the user is actually on
      // parsing content; otherwise we would skip run-panel refreshes for normalization and other steps.
      const parsingStatus = this.normalizeStatusName(data.parsing_status)
      const parsingInProgress = !!(parsingStatus && !this.isTerminalParsingStatus(parsingStatus))
      const stepNameLower = (data.step_name && String(data.step_name).toLowerCase()) || ''
      const parsingUiRelevant = this.hasContentTarget && (
        !!this.contentTarget.querySelector('[data-parsing-status-panel="true"]') ||
        stepNameLower === 'parsing'
      )

      if (parsingInProgress && parsingUiRelevant) {
        // Keep in-progress parsing lightweight, but force a reload when the current
        // panel still shows a failed state so failed -> waiting/running is visible.
        const parsingStatusPanel = this.contentTarget.querySelector('[data-parsing-status-panel="true"]')
        const shownStatusId = parsingStatusPanel ? parseInt(parsingStatusPanel.dataset.currentStatusId || '', 10) : null
        const isShowingFailedPanel = shownStatusId === 4

        if (isShowingFailedPanel && this.isParsingInProgressStatus(parsingStatus)) {
          clearTimeout(this.reloadTimeout)
          this.reloadTimeout = setTimeout(() => {
            if (!this.isShowingStep(currentStepIdNum) || this.shouldPreserveRightPanel()) {
              return
            }
            if (this.isParsingStepId(this.currentStepId)) {
              this.loadParsingStepResults(this.currentStepId, 'websocket:parsing_failed_to_progress')
            } else {
              const stepElForReload = this.element.querySelector(`[data-step-id="${this.currentStepId}"]`)
              if (stepElForReload) {
                this.loadStepResults(this.currentStepId, stepElForReload, false)
              }
            }
          }, 300)
        }
      } else if (this.hasContentTarget) {
        const runRows = this.contentTarget.querySelectorAll('tr[data-run-id]')
        const runsToUpdate = []

        runRows.forEach(row => {
          const runId = parseInt(row.getAttribute('data-run-id'))
          runsToUpdate.push(runId)
        })

        if (runsToUpdate.length > 0) {
          runsToUpdate.forEach(runId => {
            this.updateRunStatus(runId)
          })
        } else if (runRows.length === 0 && this.contentTarget.innerHTML.trim().length > 0) {
          const runPanel = this.contentTarget.querySelector('#run_result_summary_panel')
          const panelRunId = runPanel && runPanel.getAttribute('data-run-id')
          const panelStepId = runPanel && runPanel.getAttribute('data-step-id')
          const panelStepNum = panelStepId ? parseInt(panelStepId, 10) : null
          const canonicalDetails = this._analysisCanonicalRunDetailsFromUrl()
          const canonicalRunPanel =
            typeof loadRunInRightPanel === 'function' &&
            canonicalDetails &&
            parseInt(canonicalDetails.stepId, 10) === currentStepIdNum &&
            !this.isParsingStepId(currentStepIdNum) &&
            !this.stepUsesCustomResultsView(currentStepIdNum) &&
            this._analysisUriAllowsAutoOpenRunPanel()
          const panelRunIdToReload =
            (runPanel && panelRunId && panelStepNum === currentStepIdNum)
              ? panelRunId
              : (canonicalRunPanel ? canonicalDetails.runId : null)
          if (panelRunIdToReload) {
            clearTimeout(this.reloadTimeout)
            this.reloadTimeout = setTimeout(() => {
              if (!this.isShowingStep(currentStepIdNum) || this.shouldPreserveRightPanel()) {
                return
              }
              if (this.isParsingStepId(currentStepIdNum)) {
                this.loadParsingStepResults(currentStepIdNum, 'websocket:run_panel_reload')
              } else if (this.stepUsesCustomResultsView(currentStepIdNum)) {
                const stepElForReload = this.element.querySelector(`[data-step-id="${currentStepIdNum}"]`)
                this.loadStepResults(currentStepIdNum, stepElForReload, false, '', 'websocket:custom_view_reload')
              } else if (typeof loadRunInRightPanel === 'function') {
                loadRunInRightPanel(`/runs/${panelRunIdToReload}`, String(currentStepIdNum))
              }
              this._syncHeaderRunCountsFromServer()
            }, 300)
          } else {
            const runsTotal = this.sumWebsocketStepRunCounts(data)
            const showingRunsEmptyState = !!this.contentTarget.querySelector('[data-step-runs-empty-state="true"]')
            if (runsTotal > 0 && showingRunsEmptyState) {
              clearTimeout(this.reloadTimeout)
              this.reloadTimeout = setTimeout(() => {
                if (!this.isShowingStep(currentStepIdNum) || this.shouldPreserveRightPanel()) {
                  return
                }
                if (this.isParsingStepId(this.currentStepId)) {
                  this.loadParsingStepResults(this.currentStepId, 'websocket:runs_empty_state')
                } else {
                  const stepElForReload = this.element.querySelector(`[data-step-id="${this.currentStepId}"]`)
                  if (stepElForReload) {
                    this.loadStepResults(this.currentStepId, stepElForReload, false)
                  }
                }
              }, 300)
            }
          }
        }
      }
    }
    // Do not auto-select a step from websocket updates when none is shown.
    // Initial selection remains connect / selectFirstAvailableStep / URL / localStorage.

    // Parsing terminal refresh is handled by forceRefreshParsingPanelOnTerminalStatus.
  }

  forceRefreshParsingPanelOnTerminalStatus(data) {
    if (!data) return
    const status = data.parsing_status
    const normalizedStatus = this.normalizeStatusName(status)
    const stepName = (data.step_name || '').toString().toLowerCase()
    if (stepName !== 'parsing') return
    if (!this.isTerminalParsingStatus(normalizedStatus)) return
    if (Date.now() < this._realtimeReloadCooldownUntil) return

    const stepId = data.step_id ? parseInt(data.step_id, 10) : null
    if (!stepId) return

    const stepElement = this.element.querySelector(`[data-step-id="${stepId}"]`)
    if (!stepElement) return

    const viewingStepIdStr = this.currentStepId || this.element.getAttribute('data-current-step-id')
    const viewingStepId = viewingStepIdStr ? parseInt(viewingStepIdStr, 10) : null
    if (!viewingStepId || viewingStepId !== stepId) return

    this.currentStepId = stepId.toString()
    this.element.setAttribute('data-current-step-id', this.currentStepId)

    clearTimeout(this.reloadTimeout)
    this.reloadTimeout = setTimeout(() => {
      this.loadStepResults(stepId, stepElement, false)
    }, 250)
  }

  _syncHeaderRunCountsFromServer() {
    const headerRoot = document.querySelector('[data-controller~="header-run-status"]')
    if (!headerRoot || !window.Stimulus) {
      return
    }
    const hc = window.Stimulus.getControllerForElementAndIdentifier(headerRoot, 'header-run-status')
    if (hc && typeof hc.syncCountsFromServer === 'function') {
      hc.syncCountsFromServer()
    }
  }

  updateHeaderStatusSummary(data) {
    const headerRoot = document.querySelector('[data-controller~="header-run-status"]')
    if (!headerRoot) return

    // project_run_totals in ActionCable payloads are full aggregates. Publication snapshot readers
    // (guests / non-owners on published projects) must use filtered counts from GET /run_counts;
    // applying broadcast totals here would flip the header between correct snapshot counts and full totals.
    if (headerRoot.getAttribute('data-header-run-status-publication-snapshot-value') === 'true') {
      return
    }

    const totals = data && data.project_run_totals
    if (!totals) {
      this._syncHeaderRunCountsFromServer()
      return
    }

    const statusKeys = ['pending', 'running', 'success', 'failed']
    statusKeys.forEach((statusKey) => {
      const count = parseInt(totals[statusKey]) || 0
      const isActive = count > 0

      const countEl = headerRoot.querySelector(`[data-header-run-status-target="statusCount"][data-status-key="${statusKey}"]`)
      if (countEl) {
        const oldCount = parseInt(countEl.textContent, 10) || 0
        if (oldCount !== count) {
          countEl.textContent = `${count}`
        }
      }

      const iconEl = headerRoot.querySelector(`[data-header-run-status-target="statusIcon"][data-status-key="${statusKey}"]`)
      if (iconEl) {
        const iconBase = iconEl.dataset.iconBase || ''
        const iconSpin = iconEl.dataset.iconSpin || ''
        const activeColor = iconEl.dataset.activeColor || ''
        const inactiveColor = iconEl.dataset.inactiveColor || ''
        const colorClass = isActive ? activeColor : inactiveColor
        const spinClass = isActive && iconSpin ? ` ${iconSpin}` : ''
        const nextClassName = `${iconBase}${spinClass} text-base ${colorClass}`
        if (iconEl.className !== nextClassName) {
          iconEl.className = nextClassName
        }
      }

      const btnEl = headerRoot.querySelector(`[data-header-run-status-target="statusButton"][data-status-key="${statusKey}"]`)
      if (btnEl) {
        const label = iconEl?.dataset.uiLabel || statusKey
        const nextTitle = `${label} (${count})`
        if (btnEl.title !== nextTitle) {
          btnEl.title = nextTitle
        }
        btnEl.disabled = !isActive
        if (isActive) {
          btnEl.classList.remove('cursor-default')
        } else {
          btnEl.classList.add('cursor-default')
        }
      }
    })
  }

  isAnyFormOpen() {
    // No longer using slide-in forms, so always return false
    return false
  }

  _cleanUrlParams() {
    const url = new URL(window.location.href)
    const keysToRemove = ['step_id', 'run_id', 'sub_view',
      'panel_mode', 'show_form', 'force_show_form', 'loom_file',
      'de_fdr', 'de_fc',
      'markers_fdr', 'markers_fc', 'markers_max_genes', 'markers_highlight', 'markers_analysis',
      'ge_fdr',
      'gene_list_run_id', 'gene_list_type', 'gene_list_de_annot_id', 'geneset_list_run_id', 'geneset_list_type']
    keysToRemove.forEach(k => url.searchParams.delete(k))
    window.history.replaceState({}, '', url.toString())
  }

  _analysisUriAllowsAutoOpenRunPanel() {
    try {
      return new URLSearchParams(window.location.search).get('panel_mode') !== 'graph'
    } catch (_e) {
      return true
    }
  }

  // Canonical analysis URL: ?view=analysis&step_id=&run_id=&panel_mode=run_details (server redirect).
  _analysisCanonicalRunDetailsFromUrl() {
    try {
      const p = new URLSearchParams(window.location.search)
      if (p.get('panel_mode') !== 'run_details') {
        return null
      }
      const runId = p.get('run_id')
      const stepIdUrl = p.get('step_id')
      if (!runId || !stepIdUrl) {
        return null
      }
      if (!/^\d+$/.test(String(runId)) || !/^\d+$/.test(String(stepIdUrl))) {
        return null
      }
      return { runId: String(runId), stepId: String(stepIdUrl) }
    } catch (_e) {
      return null
    }
  }

  _analysisRestoreRunPanelFromCanonicalUrl(stepIdString, query) {
    if (this.isParsingStepId(stepIdString)) {
      return
    }
    if (this.stepUsesCustomResultsView(stepIdString)) {
      return
    }
    if (typeof loadRunInRightPanel !== 'function') {
      return
    }
    if (!this._analysisUriAllowsAutoOpenRunPanel()) {
      return
    }
    if (!this._analysisStepQueryAllowsAutoOpenRunPanel(query)) {
      return
    }
    if (!this.hasContentTarget) {
      return
    }
    const canonical = this._analysisCanonicalRunDetailsFromUrl()
    if (!canonical || canonical.stepId !== String(stepIdString)) {
      return
    }
    if (this.contentTarget.querySelector('[data-analysis-auto-open-run-id]')) {
      return
    }

    this.contentTarget.innerHTML = ''
    if (this.hasEmptyStateTarget) {
      this.emptyStateTarget.style.display = 'none'
    }
    if (this.hasLoadingStateTarget) {
      this.loadingStateTarget.style.display = 'block'
    }
    this.contentTarget.style.display = 'none'
    if (typeof window.setPipelineHeaderButtonMode === 'function') {
      window.setPipelineHeaderButtonMode('graph')
    }
    loadRunInRightPanel(`/runs/${canonical.runId}`, String(stepIdString))
  }

  _analysisStepQueryAllowsAutoOpenRunPanel(loadQuery) {
    return !(loadQuery && String(loadQuery).includes('prefer_runs_list'))
  }

  _extractAnalysisAutoOpenRunIdFromHtml(html) {
    if (!html || typeof html !== 'string') {
      return null
    }
    const m = html.match(/data-analysis-auto-open-run-id="(\d+)"/)
    return m ? m[1] : null
  }

  _analysisAutoOpenSingleRunAfterStepResults(stepIdString, loadQuery) {
    if (this.isParsingStepId(stepIdString)) {
      return
    }
    if (this.stepUsesCustomResultsView(stepIdString)) {
      return
    }
    if (!this._analysisStepQueryAllowsAutoOpenRunPanel(loadQuery)) {
      return
    }
    if (typeof loadRunInRightPanel !== 'function' || !this.hasContentTarget) {
      return
    }
    const marker = this.contentTarget.querySelector('[data-analysis-auto-open-run-id]')
    if (!marker) {
      return
    }
    const autoRunId = marker.getAttribute('data-analysis-auto-open-run-id')
    if (!autoRunId) {
      return
    }

    if (!this._analysisUriAllowsAutoOpenRunPanel()) {
      return
    }

    const existingPanel = document.getElementById('run_result_summary_panel')
    const existingRunId = existingPanel && existingPanel.getAttribute('data-run-id')
    if (existingRunId && existingRunId === autoRunId) {
      return
    }

    loadRunInRightPanel(`/runs/${autoRunId}`, stepIdString)
  }

  _extractScriptsFromHtml(html) {
    const tempDiv = document.createElement('div')
    tempDiv.innerHTML = html
    const externalSrcs = []
    const inlineTexts = []
    tempDiv.querySelectorAll('script').forEach((script) => {
      if (script.src) {
        externalSrcs.push(script.src)
      } else if (script.textContent && script.textContent.trim().length > 0) {
        inlineTexts.push(script.textContent)
      }
      script.remove()
    })
    return { cleanHtml: tempDiv.innerHTML, externalSrcs, inlineTexts }
  }

  _loadExternalScript(src) {
    return new Promise((resolve) => {
      if (!src) {
        resolve()
        return
      }
      if (src.includes('plotly') && typeof Plotly !== 'undefined') {
        resolve()
        return
      }
      if (src.includes('pako') && typeof pako !== 'undefined') {
        resolve()
        return
      }
      const existing = document.querySelector(`script[src="${src}"]`)
      if (existing) {
        // Already requested; give the browser a tick in case it is still loading.
        setTimeout(resolve, 0)
        return
      }
      const script = applyCspNonce(document.createElement('script'))
      script.src = src
      script.onload = () => resolve()
      script.onerror = () => {
        console.error('[StepSelectorController] Failed to load script:', src)
        resolve()
      }
      document.head.appendChild(script)
    })
  }

  _executeInlineScriptTexts(inlineTexts) {
    ;(inlineTexts || []).forEach((scriptText) => {
      const script = applyCspNonce(document.createElement('script'))
      script.textContent = scriptText
      document.head.appendChild(script)
      document.head.removeChild(script)
    })
  }

  // Load external scripts first, insert HTML, then run inline scripts.
  // Inline scripts often bind to DOM nodes in the inserted HTML (e.g. import
  // metadata modal). Stimulus connects via MutationObserver microtasks after
  // this synchronous turn, so globals set by inline scripts are ready in time.
  _insertHtmlWithScripts(html) {
    if (!this.hasContentTarget) return Promise.resolve()
    const { cleanHtml, externalSrcs, inlineTexts } = this._extractScriptsFromHtml(html)
    let chain = Promise.resolve()
    externalSrcs.forEach((src) => {
      chain = chain.then(() => this._loadExternalScript(src))
    })
    return chain.then(() => {
      this.contentTarget.innerHTML = cleanHtml
      this._executeInlineScriptTexts(inlineTexts)
    })
  }

  _executeInlineScripts() {
    if (!this.hasContentTarget) return Promise.resolve()
    const scripts = Array.from(this.contentTarget.querySelectorAll('script'))
    const externalSrcs = []
    const inlineTexts = []
    scripts.forEach((original) => {
      if (original.src) {
        externalSrcs.push(original.src)
      } else if (original.textContent && original.textContent.trim().length > 0) {
        inlineTexts.push(original.textContent)
      }
      original.remove()
    })
    let chain = Promise.resolve()
    externalSrcs.forEach((src) => {
      chain = chain.then(() => this._loadExternalScript(src))
    })
    return chain.then(() => {
      this._executeInlineScriptTexts(inlineTexts)
    })
  }

  refreshStepsPanel(source = 'unknown') {
    if (this._refreshingStepsPanel) {
      // Another refresh is in flight; queue one follow-up so the latest
      // server-side counts are applied after the current fetch settles.
      this._stepsPanelRefreshQueued = true
      this._stepsPanelRefreshQueuedSource = source
      return this._refreshingStepsPanelPromise || Promise.resolve()
    }
    this._refreshingStepsPanel = true
    // Send selected_step_id so the server can render the blue border correctly
    const selectedStepId = this.currentStepId || this.element.getAttribute('data-current-step-id')
    let url = `/projects/${this.projectIdentifier}/refresh_steps_panel.json`
    if (selectedStepId) {
      url += `?selected_step_id=${selectedStepId}`
    }

    const controller = this
    let preservedScrollTop = 0

    const refreshPromise = fetch(url, {
      method: 'GET',
      headers: {
        'Accept': 'application/json',
        'X-Requested-With': 'XMLHttpRequest'
      },
      credentials: 'same-origin'
    })
    .then((response) => {
      if (!response.ok) {
        throw new Error(`HTTP error! status: ${response.status}`)
      }
      return response.json()
    })
    .then((payload) => {
      const desktopHtml = payload && payload.desktop_html
      const mobileHtml = payload && payload.mobile_html

      // Find the steps panel container using the target or fallback to class selectors
      const stepsPanelContainer = controller.hasStepsPanelTarget
        ? controller.stepsPanelTarget
        : (controller.element.querySelector('.w-75') || controller.element.querySelector('.w-64') || controller.element.querySelector('.w-1\\/4'))
      if (stepsPanelContainer && typeof desktopHtml === 'string') {
        const panelWrapper = stepsPanelContainer.querySelector('.bg-white.rounded-lg.shadow-sm.border')
        if (panelWrapper) {
          const previousScrollContainer = panelWrapper.querySelector('.flex-1.overflow-y-auto')
          preservedScrollTop = previousScrollContainer ? previousScrollContainer.scrollTop : 0

          panelWrapper.innerHTML = desktopHtml

          const refreshedScrollContainer = panelWrapper.querySelector('.flex-1.overflow-y-auto')
          if (refreshedScrollContainer) {
            refreshedScrollContainer.scrollTop = preservedScrollTop
          }

          const stepElements = panelWrapper.querySelectorAll('[data-step-id]')

          // Server has already rendered the border correctly based on selected_step_id;
          // strip legacy selected-state classes and re-attach listeners.
          stepElements.forEach((stepEl) => {
            stepEl.classList.remove('bg-blue-600')
            stepEl.style.backgroundColor = ''
            if (!stepEl.classList.contains('bg-white')) {
              stepEl.classList.add('bg-white')
            }
            const textElements = stepEl.querySelectorAll('strong, small, span:not(.badge)')
            textElements.forEach((el) => {
              el.classList.remove('text-white')
            })
          })

          stepElements.forEach((stepEl) => {
            if (!stepEl.classList.contains('disabled') && stepEl.getAttribute('data-step-locked') !== 'true') {
              stepEl.removeEventListener('click', controller.selectStep)
              stepEl.addEventListener('click', (e) => {
                controller.selectStep(e)
              })
            }
          })

          if (typeof window.updateStepPipelineColorDots === 'function') {
            window.updateStepPipelineColorDots()
          }
        }
      }

      // Mobile/tablet dropdown is a separate DOM tree (lg:hidden). Without this,
      // parsing status and step unlocks only update after a full page reload.
      if (controller.hasStepsPanelMobileTarget && typeof mobileHtml === 'string') {
        controller.stepsPanelMobileTarget.innerHTML = mobileHtml
      }

      controller.updateActiveStep(controller.currentStepId)
      controller.syncMobileDropdownButtonFromSelectedStep()
    })
    .catch((error) => {
      console.error('[StepSelectorController] Error refreshing steps panel:', error)
      throw error
    })
    .finally(() => {
      controller._refreshingStepsPanel = false
      controller._refreshingStepsPanelPromise = null
      if (controller._stepsPanelRefreshQueued) {
        controller._stepsPanelRefreshQueued = false
        const queuedSource = controller._stepsPanelRefreshQueuedSource || 'queued_followup'
        controller._stepsPanelRefreshQueuedSource = null
        controller.refreshStepsPanel(queuedSource)
      }
    })

    this._refreshingStepsPanelPromise = refreshPromise
    return refreshPromise
  }

  syncMobileDropdownButtonFromSelectedStep() {
    const stepId = this.currentStepId || this.element.getAttribute('data-current-step-id')
    if (!stepId) return

    const dropdownMenu = this.hasStepsPanelMobileTarget
      ? this.stepsPanelMobileTarget.querySelector('[data-dropdown-target="menu"]')
      : document.querySelector('[data-controller~="dropdown"] [data-dropdown-target="menu"]')
    if (!dropdownMenu) return

    const stepElement = dropdownMenu.querySelector(`[data-step-id="${stepId}"]`)
    if (!stepElement) return

    const dropdownElement = dropdownMenu.closest('[data-controller~="dropdown"]')
    if (dropdownElement) {
      dropdownElement.setAttribute('data-selected-step-id', stepId.toString())
    }

    this.updateDropdownButton(stepElement)
  }

  stepsPanelSignature(data, stepId) {
    if (!data || stepId == null || stepId === '') return null

    const stepIdNum = parseInt(stepId, 10)
    const dataStepIdNum = data.step_id != null ? parseInt(data.step_id, 10) : null
    if (!stepIdNum || dataStepIdNum !== stepIdNum) return null

    const stepEl = this.element.querySelector(`[data-step-id="${stepId}"]`)
    const stepNameLower = stepEl
      ? (stepEl.getAttribute('data-step-name') || '').toString().toLowerCase()
      : ''

    if (stepNameLower === 'parsing' && data.parsing_status) {
      return `parsing:${this.normalizeStatusName(data.parsing_status)}`
    }

    if (data.h_nber_analyses && typeof data.h_nber_analyses === 'object') {
      return `counts:${JSON.stringify(data.h_nber_analyses)}`
    }

    return null
  }

  shouldRefreshStepsPanel(data, stepId) {
    if (stepId == null || stepId === '') return false

    const signature = this.stepsPanelSignature(data, stepId)
    if (!signature) return false

    this._stepsPanelSignatures = this._stepsPanelSignatures || {}
    const key = String(stepId)
    if (this._stepsPanelSignatures[key] === signature) {
      return false
    }
    // Do not advance the committed signature here. Only mark it after a
    // successful panel refresh so a coalesced in-flight fetch cannot
    // permanently skip the latest status counts.
    this._pendingStepsPanelSignatures = this._pendingStepsPanelSignatures || {}
    this._pendingStepsPanelSignatures[key] = signature
    return true
  }

  refreshStepsPanelIfNeeded(data, stepId, afterRefresh) {
    const stepIdStr = stepId != null ? String(stepId) : null
    if (!stepIdStr) return Promise.resolve()

    const runAfterRefresh = () => {
      if (typeof afterRefresh === 'function') {
        afterRefresh()
      }
    }

    if (!this.shouldRefreshStepsPanel(data, stepIdStr)) {
      runAfterRefresh()
      return Promise.resolve()
    }

    const pendingSignature =
      this._pendingStepsPanelSignatures && this._pendingStepsPanelSignatures[stepIdStr]

    return this.refreshStepsPanel('status_update').then(() => {
      if (pendingSignature) {
        this._stepsPanelSignatures = this._stepsPanelSignatures || {}
        this._stepsPanelSignatures[stepIdStr] = pendingSignature
      }
      runAfterRefresh()
    }).catch((error) => {
      console.error('[StepSelectorController] Error refreshing steps panel:', error)
      runAfterRefresh()
    })
  }

  updateStepStatusBadge(stepId, data, options = {}) {
    const rowSelector = `[data-step-id="${stepId}"]`
    const contentRoots = this.element.querySelectorAll('[data-step-selector-target="content"]')
    const isInsideContentTarget = (el) => {
      for (let i = 0; i < contentRoots.length; i++) {
        if (contentRoots[i].contains(el)) {
          return true
        }
      }
      return false
    }
    const stepElements = Array.from(this.element.querySelectorAll(rowSelector)).filter((el) => !isInsideContentTarget(el))
    if (stepElements.length === 0) {
      return
    }

    const primaryEl =
      (this.hasStepsPanelTarget && this.stepsPanelTarget.querySelector(rowSelector)) || stepElements[0]

    const stepNameLower = (primaryEl.getAttribute('data-step-name') || '').toString().toLowerCase()

    const stepIdNum = parseInt(stepId)
    const dataStepIdNum = data.step_id ? parseInt(data.step_id) : null

    const currentStatus = this.normalizeStatusName(primaryEl.getAttribute('data-step-status'))

    const nberCount = (h, statusId) => {
      if (!h || typeof h !== 'object') return 0
      const v = h[statusId] ?? h[String(statusId)]
      return parseInt(v, 10) || 0
    }

    let status = 'not_started'

    // parsing_status is merged into every project broadcast; only use it for the parsing row.
    if (data.parsing_status && stepNameLower === 'parsing' && dataStepIdNum === stepIdNum) {
      status = this.normalizeStatusName(data.parsing_status)
    } else if (data.h_nber_analyses && dataStepIdNum === stepIdNum) {
      const h = data.h_nber_analyses
      const hasRunning = nberCount(h, 2) > 0
      const hasComplete = nberCount(h, 3) > 0
      const hasFailed = nberCount(h, 4) > 0

      if (hasRunning) {
        status = 'running'
      } else if (hasFailed) {
        status = 'failed'
      } else if (hasComplete) {
        status = 'success'
      } else if (nberCount(h, 1) > 0) {
        status = 'pending'
      }
    }

    if (status === 'not_started') {
      return
    }

    const statusChanged = currentStatus !== status
    const isCurrentStep = this.currentStepId && (this.currentStepId.toString() === stepId.toString())
    const sameStepLoadInFlight =
      this._pendingLoadStepId &&
      this._pendingLoadStepId.toString() === stepId.toString()
    const isParsingStepBroadcast = stepNameLower === 'parsing' && dataStepIdNum === stepIdNum
    const shouldReload =
      !options.skipRightPanelReload &&
      !this.shouldPreserveRightPanel() &&
      statusChanged &&
      isCurrentStep &&
      !this._isBootstrapping &&
      !sameStepLoadInFlight &&
      !isParsingStepBroadcast &&
      (status === 'success' || status === 'failed')

    const stepElForReload =
      (this.hasStepsPanelTarget && this.stepsPanelTarget.querySelector(rowSelector)) || primaryEl

    stepElements.forEach((stepElement) => {
      // Multiple-runs steps render a 2x2 status grid (waiting, running,
      // completed, failed). Patch those cells from live websocket counts so
      // the left pipeline stays in sync with the header even when a full
      // steps-panel HTML refresh is delayed or coalesced.
      if (data.h_nber_analyses && dataStepIdNum === stepIdNum) {
        this.updateMultiRunStatusGrid(stepElement, data.h_nber_analyses)
      }

      const iconContainer = stepElement.querySelector('.flex-shrink-0')
      const iconCount = iconContainer ? iconContainer.querySelectorAll('i').length : 0
      if (iconCount === 1 && statusChanged) {
        const iconElement = iconContainer.querySelector('i')
        const statusConfig = this.getStatusIconConfig(status)
        if (statusConfig) {
          const spinClass = status === 'running' && statusConfig.icon_spin ? ' ' + statusConfig.icon_spin : ''
          const nextClassName = statusConfig.icon_base + spinClass + ' text-sm ' + statusConfig.active_color
          if (iconElement.className !== nextClassName) {
            iconElement.className = nextClassName
          }
        } else {
          const fallbackClassName = 'far fa-circle text-sm text-gray-400'
          if (iconElement.className !== fallbackClassName) {
            iconElement.className = fallbackClassName
          }
        }

        const badgeElement = stepElement.querySelector('.inline-flex.items-center')
        if (badgeElement) {
          badgeElement.remove()
        }
      }

      stepElement.setAttribute('data-step-status', status)
    })

    if (
      statusChanged &&
      this.currentStepId &&
      this.currentStepId.toString() === stepId.toString()
    ) {
      this.syncMobileDropdownButtonFromSelectedStep()
    }

    if (shouldReload) {
      clearTimeout(this.reloadTimeout)
      this.reloadTimeout = setTimeout(() => {
        if (!this.isShowingStep(stepId) || this.shouldPreserveRightPanel()) {
          return
        }
        if (this.isParsingStepId(stepId)) {
          this.loadParsingStepResults(stepId, 'updateStepStatusBadge')
        } else {
          this.loadStepResults(stepId, stepElForReload, false)
        }
      }, 300)
    }
  }

  normalizeStatusName(status) {
    const normalized = (status || '').toString().toLowerCase().trim()
    if (!normalized) return normalized

    // Canonicalize status names so equivalent labels do not trigger fake transitions.
    if (normalized === 'complete' || normalized === 'completed') return 'success'
    if (normalized === 'waiting' || normalized === 'queued' || normalized === 'queue') return 'pending'
    if (normalized === 'error') return 'failed'

    return normalized
  }

  isTerminalParsingStatus(status) {
    return status === 'success' || status === 'failed'
  }

  stepNameForId(stepId) {
    if (stepId == null || stepId === '') return null
    const sid = stepId.toString()
    const stepEl = this.element.querySelector(`[data-step-id="${sid}"]`)
    const fromDom = stepEl && stepEl.getAttribute('data-step-name')
    if (fromDom) return fromDom.trim().toLowerCase()
    if (this.hasStepIdToNameValue && this.stepIdToNameValue[sid]) {
      return String(this.stepIdToNameValue[sid]).trim().toLowerCase()
    }
    return null
  }

  isParsingStepId(stepId) {
    if (stepId == null || stepId === '') return false
    const sid = stepId.toString()
    if (this.hasParsingStepIdValue && String(this.parsingStepIdValue) === sid) {
      return true
    }
    return this.stepNameForId(sid) === 'parsing'
  }

  stepUsesCustomResultsView(stepId) {
    if (stepId == null || stepId === '') return false
    const sid = stepId.toString()
    const stepEl = this.element.querySelector(`[data-step-id="${sid}"]`)
    if (stepEl) {
      return stepEl.getAttribute('data-has-std-view') === 'false'
    }
    return false
  }

  loadParsingStepResults(stepId, source = 'unknown') {
    const stepIdString = stepId != null ? stepId.toString() : ''
    if (!stepIdString) return
    let stepEl = this.element.querySelector(`[data-step-id="${stepIdString}"]`)
    if (!stepEl) {
      stepEl = { getAttribute: () => stepIdString }
    }
    this.loadStepResults(stepIdString, stepEl, true, '', source)
  }

  isParsingInProgressStatus(status) {
    return status === 'pending' || status === 'running'
  }

  debugCallOrigin() {
    try {
      return (new Error().stack || '')
        .split('\n')
        .slice(2, 6)
        .map((line) => line.trim())
        .join(' | ')
    } catch (_e) {
      return 'stack_unavailable'
    }
  }

  selectFirstAvailableStep() {
    // Find the first available step (not disabled)
    const firstStep = this.element.querySelector('[data-step-id]:not(.disabled)')
    if (firstStep) {
      const stepId = firstStep.getAttribute('data-step-id')
      // Set currentStepId before loading
      this.currentStepId = stepId.toString()
      this.element.setAttribute('data-current-step-id', stepId.toString())
      this.updateActiveStep(stepId)
      // Save state to localStorage for when user returns from visualization view
      this.saveState(stepId, 'step', null)
      // Load step results
      if (this.isParsingStepId(stepId)) {
        this.loadParsingStepResults(stepId, 'selectFirstAvailableStep')
      } else {
        this.loadStepResults(stepId, firstStep, true, '', 'selectFirstAvailableStep')
      }
      return true
    }
    return false
  }

  selectStep(event) {
    const stepElement = event.currentTarget
    const stepId = stepElement.getAttribute('data-step-id')
    
    // Don't proceed if step is disabled or locked
    if (stepElement.classList.contains('disabled') || stepElement.getAttribute('data-step-locked') === 'true') {
      event.preventDefault()
      event.stopPropagation()
      return false
    }
    
    // Update currentStepId
    this.currentStepId = stepId.toString()
    this.element.setAttribute('data-current-step-id', stepId.toString())
    
    // Save state to localStorage for when user returns from visualization view
    this.saveState(stepId, 'step', null)
    
    // Update dropdown element's data-selected-step-id attribute
    const dropdownElement = document.querySelector('[data-controller~="dropdown"]')
    if (dropdownElement) {
      dropdownElement.setAttribute('data-selected-step-id', stepId.toString())
    }
    
    // Update dropdown button if it exists
    this.updateDropdownButton(stepElement)
    
    this.updateActiveStep(stepId)

    // If graph mode is active, keep graph view and only update node highlighting
    if (this.isGraphModeActive()) {
      this.refreshStepsPanel('selectStep:graph_mode')
      if (typeof window.updatePipelineGraphStepHighlight === 'function') {
        window.updatePipelineGraphStepHighlight(stepId)
      }
      if (typeof window.updateAnalysisLoomFilterWarning === 'function') {
        window.updateAnalysisLoomFilterWarning()
      }
      return
    }

    if (this.isParsingStepId(stepId)) {
      this.loadParsingStepResults(stepId, 'selectStep')
      return
    }

    this.loadStepResults(stepId, stepElement, true, '', 'selectStep')
  }

  selectStepFromDropdown(event) {
    const selectElement = event.currentTarget
    const stepId = selectElement.value
    
    if (!stepId) {
      return
    }
    
    // Update currentStepId
    this.currentStepId = stepId.toString()
    this.element.setAttribute('data-current-step-id', stepId.toString())
    
    // Save state to localStorage for when user returns from visualization view
    this.saveState(stepId, 'step', null)
    
    // Update dropdown element's data-selected-step-id attribute
    const dropdownElement = document.querySelector('[data-controller~="dropdown"]')
    if (dropdownElement) {
      dropdownElement.setAttribute('data-selected-step-id', stepId.toString())
    }
    
    // Find or create a step element for compatibility with loadStepResults
    let stepElement = document.querySelector(`[data-step-id="${stepId}"]`)
    if (!stepElement) {
      // Create a temporary element if not found (for dropdown usage)
      stepElement = { getAttribute: () => stepId }
    }

    // Update dropdown button if it exists
    if (stepElement && stepElement.nodeType === 1) {
      this.updateDropdownButton(stepElement)
    }

    this.updateActiveStep(stepId)

    // If graph mode is active, keep graph view and only update node highlighting
    if (this.isGraphModeActive()) {
      this.refreshStepsPanel('selectStepFromDropdown:graph_mode')
      if (typeof window.updatePipelineGraphStepHighlight === 'function') {
        window.updatePipelineGraphStepHighlight(stepId)
      }
      if (typeof window.updateAnalysisLoomFilterWarning === 'function') {
        window.updateAnalysisLoomFilterWarning()
      }
      return
    }

    if (this.isParsingStepId(stepId)) {
      this.loadParsingStepResults(stepId, 'selectStepFromDropdown')
      return
    }

    this.loadStepResults(stepId, stepElement, true, '', 'selectStepFromDropdown')
  }

  isGraphModeActive() {
    const graphToggleButton = document.getElementById('analysis-pipeline-toggle-button')
    return !!(graphToggleButton && graphToggleButton.dataset && graphToggleButton.dataset.mode === 'details')
  }

  updateDropdownButton(stepElement) {
    // Find the dropdown button (only visible on narrow screens)
    const dropdownContainer = document.querySelector('[data-controller~="dropdown"]')
    if (!dropdownContainer) return
    
    const button = dropdownContainer.querySelector('[data-dropdown-target="button"]')
    if (!button) return
    
    // Get step info from the step element
    const stepName = stepElement.querySelector('strong')?.textContent?.trim() || 'Unknown Step'
    const lockDetail = (stepElement.dataset.stepLockDetail || '').trim()
    const lockAvail = stepElement.dataset.stepLockAvailable === 'true'
    
    const statusCol = stepElement.querySelector('.flex-shrink-0.mr-3')
    const iconElement = statusCol ? statusCol.querySelector('i') : stepElement.querySelector('i')
    const rawIconClass = iconElement ? iconElement.className : 'far fa-circle text-base text-gray-400'
    // Closed mobile button uses text-base; menu rows use text-sm.
    const iconClass = rawIconClass.replace(/\btext-sm\b/g, 'text-base')
    
    // Get text color class
    const textColorClass = stepElement.classList.contains('text-gray-500') ? 'text-gray-500' :
                          stepElement.classList.contains('text-green-600') ? 'text-green-600' :
                          'text-gray-900'
    
    const headerRow = dropdownContainer.firstElementChild
    if (headerRow && headerRow.classList.contains('flex')) {
      headerRow.style.setProperty('border-left', '4px solid #007bff', 'important')
    }
    button.style.removeProperty('border-left')

    let helpBtn = dropdownContainer.querySelector('[data-step-help-trigger]')
    if (lockAvail) {
      if (helpBtn) {
        helpBtn.remove()
        helpBtn = null
      }
    } else if (headerRow && button) {
      if (!helpBtn) {
        helpBtn = document.createElement('button')
        helpBtn.type = 'button'
        helpBtn.className = 'step-availability-help flex-shrink-0 w-10 flex items-center justify-center border-0 border-l border-gray-200 bg-white text-gray-600 hover:bg-gray-50 hover:text-gray-900 focus:outline-none focus:ring-2 focus:ring-inset focus:ring-blue-500 cursor-pointer'
        helpBtn.setAttribute('data-step-help-trigger', '')
        helpBtn.setAttribute('title', 'Availability details')
        helpBtn.setAttribute('aria-label', 'Availability details for this step')
        helpBtn.innerHTML = '<span class="sr-only">Availability details</span><i class="far fa-question-circle text-base" aria-hidden="true"></i>'
        if (button.nextSibling) {
          headerRow.insertBefore(helpBtn, button.nextSibling)
        } else {
          headerRow.appendChild(helpBtn)
        }
      }
      helpBtn.setAttribute('data-step-help-available', 'false')
      helpBtn.setAttribute('data-step-help-title', stepName)
      helpBtn.setAttribute('data-step-help-detail', lockDetail)
    }

    const buttonContent = button.querySelector('.flex.items-center')
    if (buttonContent) {
      buttonContent.innerHTML = `
        <div class="flex-shrink-0 mr-3 w-5 flex items-center justify-center">
          <i class="${iconClass}"></i>
        </div>
        <span class="${textColorClass} font-semibold truncate">
          ${this.escapeForHtmlText(stepName)}
        </span>
      `
    }
  }

  escapeForHtmlAttribute(value) {
    return String(value || '')
      .replace(/&/g, '&amp;')
      .replace(/"/g, '&quot;')
      .replace(/</g, '&lt;')
      .replace(/\r?\n/g, ' ')
  }

  escapeForHtmlText(value) {
    return String(value || '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
  }

  updateDropdownListSelection(stepId) {
    // Find all step items in the dropdown list
    const dropdownContainer = document.querySelector('[data-controller~="dropdown"]')
    if (!dropdownContainer) return
    
    const menu = dropdownContainer.querySelector('[data-dropdown-target="menu"]')
    if (!menu) return
    
    // Remove blue border from all items
    const allStepItems = menu.querySelectorAll('[data-step-id]')
    allStepItems.forEach(item => {
      item.style.borderLeft = '4px solid transparent'
    })
    
    // Add blue border to the selected step
    const selectedItem = menu.querySelector(`[data-step-id="${stepId}"]`)
    if (selectedItem) {
      selectedItem.style.borderLeft = '4px solid #007bff'
    }
  }

  clearStepPanelFlash() {
    const mount = this._stepResultsPanelFlashMount()
    if (mount) {
      mount.style.display = 'none'
      mount.setAttribute('hidden', '')
      mount.innerHTML = ''
    }
  }

  _stepResultsPanelFlashMount() {
    if (!this.hasContentTarget) return null
    return this.contentTarget.querySelector('[data-step-results-panel-flash-mount]')
  }

  showStepPanelFlashFromQuery(queryString) {
    if (!queryString) return
    const params = new URLSearchParams(queryString)
    const notice = params.get('notice') || params.get('errors')
    if (!notice || !String(notice).trim()) return

    const mount = this._stepResultsPanelFlashMount()
    if (!mount) return

    const text = this._escapeHtmlForPanelFlash(notice)
    mount.innerHTML =
      '<div class="flex items-start gap-3 px-3 py-2.5">' +
      '<span class="fas fa-exclamation-triangle text-amber-600 mt-0.5 flex-shrink-0" aria-hidden="true"></span>' +
      '<span class="leading-snug">' +
      text +
      '</span>' +
      '</div>'
    mount.removeAttribute('hidden')
    mount.style.display = 'block'
  }

  _escapeHtmlForPanelFlash(value) {
    const div = document.createElement('div')
    div.textContent = value == null ? '' : String(value)
    return div.innerHTML
  }

  loadStepResults(stepId, stepElement, showLoading = true, extraQuery = '', source = 'unknown') {
    this.clearStepPanelFlash()
    console.log('[StepSelectorController] ===== LOADING STEP RESULTS =====')
    const callId = `${Date.now()}-${Math.random().toString(36).slice(2, 8)}`
    console.log('[StepSelectorController][trace] loadStepResults called:', {
      callId,
      source,
      stepId,
      showLoading,
      extraQuery,
      currentStepIdBefore: this.currentStepId,
      dataCurrentStepIdBefore: this.element.getAttribute('data-current-step-id'),
      origin: this.debugCallOrigin()
    })
    console.log('[StepSelectorController] Step ID:', stepId, 'type:', typeof stepId)
    console.log('[StepSelectorController] Step Element:', stepElement)
    console.log('[StepSelectorController] Show Loading:', showLoading)
    console.log('[StepSelectorController][debug] extraQuery:', extraQuery)
    console.log('[StepSelectorController] Previous currentStepId:', this.currentStepId)
    
    // Track current step (ensure it's stored as string for consistency)
    // Store the stepId in a closure to preserve it
    const stepIdString = stepId ? stepId.toString() : null
    this.currentStepId = stepIdString
    this.element.setAttribute('data-current-step-id', stepIdString)
    this._pendingLoadStepId = stepIdString
    this.updateActiveStep(stepIdString)
    console.log('[StepSelectorController] New currentStepId:', this.currentStepId, 'type:', typeof this.currentStepId)
    console.log('[StepSelectorController] Stored stepIdString:', stepIdString)
    
    // Save state to localStorage for when user returns from visualization view
    const canonicalForSave = this._analysisCanonicalRunDetailsFromUrl()
    const preserveRunInStorage =
      canonicalForSave &&
      canonicalForSave.stepId === String(stepIdString) &&
      !this.isParsingStepId(stepIdString) &&
      !this.stepUsesCustomResultsView(stepIdString) &&
      this._analysisUriAllowsAutoOpenRunPanel() &&
      this._analysisStepQueryAllowsAutoOpenRunPanel(extraQuery) &&
      !String(extraQuery || '').includes('show_form') &&
      !String(extraQuery || '').includes('prefer_runs_list')
    if (preserveRunInStorage) {
      this.saveState(stepId, 'run', canonicalForSave.runId)
    } else {
      this.saveState(stepId, 'step', null)
    }
    
    // Avoid forcing a steps-panel refresh here: it causes a second visible redraw.
    // Steps panel refresh is triggered by explicit flows (selection/graph/websocket sync).
    
    // Update UI states
    if (this.hasEmptyStateTarget) {
      this.emptyStateTarget.style.display = 'none'
    }
    if (showLoading && this.hasLoadingStateTarget) {
      console.log('[StepSelectorController] Showing loading state')
      this.loadingStateTarget.style.display = 'block'
    }
    if (this.hasContentTarget) {
      this.contentTarget.style.display = 'none'
    }
    
    // Border is handled by server via refreshStepsPanel (called from selectStep/selectFirstAvailableStep)

    // Load step results via AJAX
    // Add cache-busting parameter to ensure fresh data on page reload
    const cacheBuster = new Date().getTime()
    let query = `step_id=${encodeURIComponent(stepId)}&_t=${cacheBuster}`
    if (extraQuery) {
      if (extraQuery.startsWith('&')) {
        query += extraQuery
      } else {
        query += `&${extraQuery}`
      }
    }
    if (this.hasLoomFileValue && this.loomFileValue && !query.includes('loom_file=')) {
      query += `&loom_file=${encodeURIComponent(this.loomFileValue)}`
    }
    const url = `/projects/${this.projectIdentifier}/step_results.html?${query}`
    console.log('[StepSelectorController] Fetching URL:', url)
    
    // Store controller reference and stepId to preserve in promise chain
    const controller = this
    this._stepResultsRequestSeq = (this._stepResultsRequestSeq || 0) + 1
    const requestSeq = this._stepResultsRequestSeq
    const overlaySeqWhenStepFetchStarted = window.__analysisRightPanelOverlaySeq || 0

    fetch(url, {
      method: 'GET',
      headers: {
        'Accept': 'text/html',
        'X-Requested-With': 'XMLHttpRequest',
        'Cache-Control': 'no-cache'
      },
      credentials: 'same-origin',
      cache: 'no-store'
    })
    .then((response) => {
      console.log('[StepSelectorController] Fetch response status:', response.status, response.statusText)
      console.log('[StepSelectorController] Response headers:', response.headers)
      if (!response.ok) {
        console.error('[StepSelectorController] Response not OK, status:', response.status)
        throw new Error(`HTTP error! status: ${response.status}`)
      }
      console.log('[StepSelectorController] Converting response to text...')
      return response.text()
    })
    .then((html) => {
      // Ignore stale responses from older requests to prevent UI flashing/reverts.
      // Do not share a single counter with loadRunInRightPanel: bumping on step_results start caused
      // every in-flight run panel fetch to be treated as stale. Only run/form bump overlaySeq; step
      // fetch records it and drops this HTML if a run/graph load started meanwhile.
      if (requestSeq !== controller._stepResultsRequestSeq) {
        return
      }
      if ((window.__analysisRightPanelOverlaySeq || 0) !== overlaySeqWhenStepFetchStarted) {
        return
      }
      controller._lastLoadedStepId = stepIdString
      controller._lastStepResultsLoadedAt = Date.now()
      controller._hasLoadedInitialStep = true
      controller._isBootstrapping = false
      if (controller._pendingLoadStepId && controller._pendingLoadStepId.toString() === stepIdString.toString()) {
        controller._pendingLoadStepId = null
      }
      
      // Check if queue-position controller is in the HTML
      if (html.includes('queue-position')) {
        console.log('[StepSelectorController] ✓ Found "queue-position" in HTML')
        // Try to find the exact element
        const tempDiv = document.createElement('div')
        tempDiv.innerHTML = html
        const queuePositionElements = tempDiv.querySelectorAll('[data-controller*="queue-position"]')
        console.log('[StepSelectorController] Found', queuePositionElements.length, 'elements with queue-position controller in HTML')
        queuePositionElements.forEach((el, idx) => {
          console.log(`[StepSelectorController] Queue position element ${idx + 1}:`, {
            dataController: el.getAttribute('data-controller'),
            runId: el.getAttribute('data-queue-position-run-id-value'),
            slurmJobId: el.getAttribute('data-queue-position-slurm-job-id-value'),
            projectId: el.getAttribute('data-queue-position-project-id-value'),
            hasPositionTarget: el.querySelector('[data-queue-position-target="position"]') ? 'yes' : 'no',
            hasQueueInfoTarget: el.querySelector('[data-queue-position-target="queueInfo"]') ? 'yes' : 'no',
            hasEmptyQueueTarget: el.querySelector('[data-queue-position-target="emptyQueue"]') ? 'yes' : 'no'
          })
        })
      } else {
        console.log('[StepSelectorController] ✗ "queue-position" NOT found in HTML')
      }
      console.log('[StepSelectorController] Updating content target')
      console.log('[StepSelectorController] currentStepId BEFORE update:', controller.currentStepId)
      console.log('[StepSelectorController] stepId parameter:', stepId, 'stepIdString:', stepIdString)
      console.log('[StepSelectorController] controller reference:', controller)
      
      // Check if HTML is empty or just whitespace
      if (!html || html.trim().length === 0) {
        console.error('[StepSelectorController] Received empty HTML response!')
        if (controller.hasLoadingStateTarget) {
          controller.loadingStateTarget.style.display = 'none'
        }
        if (controller.hasEmptyStateTarget) {
          controller.emptyStateTarget.style.display = 'block'
        }
        if (controller.hasContentTarget) {
          controller.contentTarget.style.display = 'none'
        }
        return
      }
      
      // Re-set currentStepId to ensure it's preserved
      if (stepIdString) {
        controller.currentStepId = stepIdString
        // Also store in data attribute as backup
        controller.element.setAttribute('data-current-step-id', stepIdString)
        console.log('[StepSelectorController] Re-set currentStepId to:', controller.currentStepId)
        console.log('[StepSelectorController] Also stored in data attribute')
      }
      
      // Verify contentTarget exists before updating
      if (!controller.hasContentTarget) {
        console.error('[StepSelectorController] contentTarget is missing! Cannot update content.')
        if (controller.hasLoadingStateTarget) {
          controller.loadingStateTarget.style.display = 'none'
        }
        if (controller.hasEmptyStateTarget) {
          controller.emptyStateTarget.style.display = 'block'
        }
        return
      }
      
      controller.contentTarget.style.width = '100%'
      controller.contentTarget.style.maxWidth = '100%'
      controller.contentTarget.style.minWidth = '0'
      controller.contentTarget.style.overflowX = 'hidden'
      controller.contentTarget.style.boxSizing = 'border-box'

      const autoRunId = controller._extractAnalysisAutoOpenRunIdFromHtml(html)
      const allowAutoRunPanel =
        controller._analysisStepQueryAllowsAutoOpenRunPanel(query) &&
        controller._analysisUriAllowsAutoOpenRunPanel()
      const existingPanel = document.getElementById('run_result_summary_panel')
      const existingRunId = existingPanel && existingPanel.getAttribute('data-run-id')
      const canLoadRunPanel = typeof loadRunInRightPanel === 'function'

      if (autoRunId && allowAutoRunPanel && canLoadRunPanel && !controller.isParsingStepId(stepIdString) && !controller.stepUsesCustomResultsView(stepIdString)) {
        if (existingRunId && existingRunId === autoRunId) {
          if (controller.hasLoadingStateTarget) {
            controller.loadingStateTarget.style.display = 'none'
          }
          if (controller.hasEmptyStateTarget) {
            controller.emptyStateTarget.style.display = 'none'
          }
          controller.showRightPanelContent()
          if (typeof window.setPipelineHeaderButtonMode === 'function') {
            window.setPipelineHeaderButtonMode('graph')
          }
          if (stepIdString && typeof controller.refreshStepsPanel === 'function') {
            controller.refreshStepsPanel()
          }
          controller.showStepPanelFlashFromQuery(query)
        } else {
          controller.contentTarget.innerHTML = ''
          if (controller.hasEmptyStateTarget) {
            controller.emptyStateTarget.style.display = 'none'
          }
          if (controller.hasLoadingStateTarget) {
            controller.loadingStateTarget.style.display = 'block'
          }
          controller.contentTarget.style.display = 'none'
          if (typeof window.setPipelineHeaderButtonMode === 'function') {
            window.setPipelineHeaderButtonMode('graph')
          }
          loadRunInRightPanel(`/runs/${autoRunId}`, stepIdString)
          controller.showStepPanelFlashFromQuery(query)
        }
      } else {
        console.log('[StepSelectorController] Inserting HTML into content target')
        controller._insertHtmlWithScripts(html).then(() => {
        if (window.Stimulus && window.Stimulus.router) {
          console.log('[StepSelectorController] Triggering Stimulus scan for new controllers...')
          try {
            setTimeout(() => {
              if (window.Stimulus.router && typeof window.Stimulus.router.scan === 'function') {
                console.log('[StepSelectorController] Calling Stimulus router.scan()')
                window.Stimulus.router.scan()
              }
            }, 0)

            setTimeout(() => {
              if (window.Stimulus.router && typeof window.Stimulus.router.scan === 'function') {
                console.log('[StepSelectorController] Calling second Stimulus router.scan()')
                window.Stimulus.router.scan()
              }
            }, 100)
          } catch (e) {
            console.warn('[StepSelectorController] Error triggering Stimulus scan:', e)
          }
        }

        console.log('[StepSelectorController] Applying UI updates (showing content, hiding loading/empty states)')
        if (controller.hasLoadingStateTarget) {
          controller.loadingStateTarget.style.display = 'none'
        }
        if (controller.hasEmptyStateTarget) {
          controller.emptyStateTarget.style.display = 'none'
        }
        controller.showRightPanelContent()
        if (typeof window.setPipelineHeaderButtonMode === 'function') {
          window.setPipelineHeaderButtonMode('graph')
        }

        controller._analysisAutoOpenSingleRunAfterStepResults(stepIdString, query)

        controller._analysisRestoreRunPanelFromCanonicalUrl(stepIdString, query)

        controller.showStepPanelFlashFromQuery(query)
        })
      }

      const skippedStepHtmlForAutoRunPanel = Boolean(
        autoRunId && allowAutoRunPanel && canLoadRunPanel
      )
      if (skippedStepHtmlForAutoRunPanel) {
        console.log('[StepSelectorController] Content updated (run panel direct or kept)')
        console.log('[StepSelectorController] Final currentStepId:', controller.currentStepId)
      } else {
        if (typeof window !== 'undefined' && window.Stimulus) {
        // Log information about controllers in the loaded content for debugging
        // Stimulus's MutationObserver should automatically detect and connect them
        const checkControllerStatus = (delay = 0) => {
          setTimeout(() => {
            const elementsWithControllers = controller.contentTarget.querySelectorAll('[data-controller]')
            console.log(`[StepSelectorController] Checking controller status (delay: ${delay}ms), found ${elementsWithControllers.length} elements with data-controller`)
            
            if (elementsWithControllers.length === 0) {
              console.log('[StepSelectorController] No elements with data-controller found in loaded content')
              return
            }
            
            elementsWithControllers.forEach((element, index) => {
              const controllerNames = element.getAttribute('data-controller').split(' ').filter(name => name.trim())
              console.log(`[StepSelectorController] Element ${index + 1}: data-controller="${element.getAttribute('data-controller')}"`)
              
              // Log all data attributes for debugging
              const dataAttributes = Array.from(element.attributes)
                .filter(attr => attr.name.startsWith('data-'))
                .map(attr => `${attr.name}="${attr.value}"`)
              console.log(`[StepSelectorController] Element ${index + 1} data attributes:`, dataAttributes)
              
              controllerNames.forEach((controllerName) => {
                try {
                  // Check if controller is connected
                  const connectedController = window.Stimulus.getControllerForElementAndIdentifier(element, controllerName.trim())
                  if (!connectedController) {
                    console.log(`[StepSelectorController] Controller "${controllerName.trim()}" NOT connected yet (delay: ${delay}ms)`)
                  } else {
                    console.log(`[StepSelectorController] Controller "${controllerName.trim()}" IS connected (delay: ${delay}ms)`)
                    
                    // For queue-position, log detailed information
                    if (controllerName.trim() === 'queue-position') {
                      console.log('[StepSelectorController] Queue position controller details:', {
                        runId: connectedController.runIdValue,
                        slurmJobId: connectedController.slurmJobIdValue,
                        projectId: connectedController.projectIdValue,
                        hasPositionTarget: connectedController.hasPositionTarget,
                        hasQueueInfoTarget: connectedController.hasQueueInfoTarget,
                        hasEmptyQueueTarget: connectedController.hasEmptyQueueTarget,
                        pollInterval: connectedController.pollInterval ? 'active' : 'not set'
                      })
                      
                      // Check if targets exist in DOM
                      if (connectedController.hasPositionTarget) {
                        console.log('[StepSelectorController] Position target element:', connectedController.positionTarget)
                        console.log('[StepSelectorController] Position target content:', connectedController.positionTarget.innerHTML)
                      }
                      if (connectedController.hasQueueInfoTarget) {
                        console.log('[StepSelectorController] QueueInfo target element:', connectedController.queueInfoTarget)
                        console.log('[StepSelectorController] QueueInfo target classes:', connectedController.queueInfoTarget.className)
                      }
                      if (connectedController.hasEmptyQueueTarget) {
                        console.log('[StepSelectorController] EmptyQueue target element:', connectedController.emptyQueueTarget)
                        console.log('[StepSelectorController] EmptyQueue target classes:', connectedController.emptyQueueTarget.className)
                      }
                    }
                  }
                } catch (e) {
                  console.warn(`[StepSelectorController] Error checking controller "${controllerName.trim()}":`, e)
                }
              })
            })
          }, delay)
        }
        
        // Check multiple times with increasing delays to see when controllers connect
        checkControllerStatus(0)   // Immediate
        checkControllerStatus(50)  // After 50ms
        checkControllerStatus(100) // After 100ms
        checkControllerStatus(200) // After 200ms
        checkControllerStatus(500) // After 500ms
        checkControllerStatus(1000) // After 1 second (final check)
        }

        console.log('[StepSelectorController] Content updated')
        if (controller.hasContentTarget) {
          console.log('[StepSelectorController] Content target element:', controller.contentTarget)
          console.log('[StepSelectorController] Content target display after update:', window.getComputedStyle(controller.contentTarget).display)
          console.log('[StepSelectorController] Content target innerHTML length:', controller.contentTarget.innerHTML.length)
          console.log('[StepSelectorController] Content target innerHTML preview:', controller.contentTarget.innerHTML.substring(0, 200))

          if (window.getComputedStyle(controller.contentTarget).display === 'none') {
            console.warn('[StepSelectorController] Content is still hidden! Revealing via showRightPanelContent...')
            controller.showRightPanelContent()
          }
        }
        console.log('[StepSelectorController] currentStepId AFTER update:', controller.currentStepId)
        console.log('[StepSelectorController] Data attribute value:', controller.element.getAttribute('data-current-step-id'))
        console.log('[StepSelectorController] Verifying currentStepId is still set correctly...')
        if (!controller.currentStepId && stepId) {
          console.warn('[StepSelectorController] WARNING: currentStepId was null, resetting to:', stepId)
          controller.currentStepId = stepId.toString()
          controller.element.setAttribute('data-current-step-id', stepId.toString())
        }
        console.log('[StepSelectorController] Final currentStepId:', controller.currentStepId)
      }
    })
    .catch(error => {
      console.error('[StepSelectorController] ===== ERROR LOADING STEP RESULTS =====')
      console.error('[StepSelectorController] Error:', error)
      console.error('[StepSelectorController] Error message:', error.message)
      console.error('[StepSelectorController] Error stack:', error.stack)
      if (controller.hasLoadingStateTarget) {
        controller.loadingStateTarget.style.display = 'none'
      }
      controller._hasLoadedInitialStep = true
      controller._isBootstrapping = false
      if (controller._pendingLoadStepId && stepIdString && controller._pendingLoadStepId.toString() === stepIdString.toString()) {
        controller._pendingLoadStepId = null
      }
      if (controller.hasContentTarget) {
        controller.contentTarget.innerHTML = `
          <div class="alert alert-danger">
            <i class="fas fa-exclamation-triangle me-2"></i>
            Error loading step results: ${error.message}. Please try again.
          </div>
        `
        controller.showRightPanelContent()
      }
      if (controller.hasEmptyStateTarget) {
        controller.emptyStateTarget.style.display = 'none'
      }
    })
  }

  // Update a specific run's status and time without reloading the whole panel
  updateRunStatus(runId) {
    console.log(`[StepSelectorController] Updating run status for run ${runId}`)
    
    if (!this.hasContentTarget) {
      console.warn('[StepSelectorController] No content target available for updating run status')
      return
    }
    
    const runRow = this.contentTarget.querySelector(`tr[data-run-id="${runId}"]`)
    if (!runRow) {
      console.warn(`[StepSelectorController] Run row not found for run ${runId}`)
      return
    }

    const rid = String(runId)
    const nextSeq = (this._runStatusFetchSeqByRunId.get(rid) || 0) + 1
    this._runStatusFetchSeqByRunId.set(rid, nextSeq)
    const requestSeq = nextSeq

    // Fetch updated run status from server
    fetch(`/projects/${this.projectIdentifier}/run_status?run_id=${runId}`, {
      method: 'GET',
      headers: {
        'Accept': 'application/json',
        'X-Requested-With': 'XMLHttpRequest'
      },
      credentials: 'same-origin'
    })
    .then(response => {
      if (!response.ok) {
        throw new Error(`HTTP error! status: ${response.status}`)
      }
      return response.json()
    })
    .then(data => {
      if (this._runStatusFetchSeqByRunId.get(rid) !== requestSeq) {
        return
      }
      const row = this.contentTarget.querySelector(`tr[data-run-id="${runId}"]`)
      if (!row) {
        return
      }
      console.log(`[StepSelectorController] Received run status for run ${runId}:`, data)
      this.updateRunStatusInDOM(row, data)
    })
    .catch(error => {
      console.error(`[StepSelectorController] Error fetching run status for run ${runId}:`, error)
    })
  }

  // Update the DOM for a specific run row with new status/time data
  updateRunStatusInDOM(runRow, data) {
    console.log(`[StepSelectorController] Updating DOM for run ${data.run_id} with status ${data.status_id}`)
    
    // Status column index varies (e.g. clustering adds a column before status); use a stable marker from the template.
    const statusCell = runRow.querySelector('td[data-run-table-status-cell]')
    if (!statusCell) {
      console.warn('[StepSelectorController] Status cell not found in run row (missing data-run-table-status-cell)')
      return
    }

    this.updateRunClustersCellInDOM(runRow, data)
    
    // Update status badge
    const statusBadge = statusCell.querySelector('.inline-flex.items-center')
    if (statusBadge) {
      const statusConfig = this.getStatusConfig(data.status_id)
      statusBadge.className = `inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium ${statusConfig.bg} ${statusConfig.text}`
      statusBadge.textContent = data.status_name
      console.log(`[StepSelectorController] Updated status badge to: ${data.status_name}`)
    } else {
      console.warn('[StepSelectorController] Status badge not found')
    }
    
    // Update duration/timer section
    const durationContainer = statusCell.querySelector('.flex.flex-col.gap-1')
    if (durationContainer) {
      // First, disconnect any existing run-timer controllers before removing elements
      // Search for timer controllers in the entire status cell to catch nested ones
      const allTimerElements = statusCell.querySelectorAll('[data-controller*="run-timer"]')
      allTimerElements.forEach(el => {
        // Get the controller instance and disconnect it properly
        if (window.Stimulus) {
          try {
            const controller = window.Stimulus.getControllerForElementAndIdentifier(el, 'run-timer')
            if (controller && typeof controller.disconnect === 'function') {
              controller.disconnect()
              console.log(`[StepSelectorController] Disconnected run-timer controller for run ${data.run_id}`)
            }
          } catch (e) {
            // Controller might not be connected yet, that's okay
            console.log(`[StepSelectorController] Timer controller not found or already disconnected`)
          }
        }
      })
      
      // Remove all existing duration/timer elements (there might be multiple)
      // Remove elements that contain timers or are timer containers
      // Escape dots in Tailwind fractional classes (mt-0.5, space-y-0.5) so querySelectorAll parses valid selectors
      const existingDurations = durationContainer.querySelectorAll(
        '.text-xs.text-gray-500.mt-0\\.5, .text-xs.text-gray-500.space-y-0\\.5, [data-controller*="run-timer"]'
      )
      existingDurations.forEach(el => {
        el.remove()
      })
      
      // Also remove any queue-position controllers that might be in waiting status
      const queuePositionElements = durationContainer.querySelectorAll('[data-controller*="queue-position"]')
      queuePositionElements.forEach(el => {
        if (window.Stimulus) {
          try {
            const controller = window.Stimulus.getControllerForElementAndIdentifier(el, 'queue-position')
            if (controller && typeof controller.disconnect === 'function') {
              controller.disconnect()
            }
          } catch (e) {
            // Controller might not be connected, that's okay
          }
        }
        el.remove()
      })
      
      // Add new duration/timer based on status
      if (data.status_id === 3 && data.duration) {
        // Completed: show duration
        const durationDiv = document.createElement('div')
        durationDiv.className = 'text-xs text-gray-500 mt-0.5'
        durationDiv.innerHTML = `<i class="fas fa-clock text-gray-400 mr-1"></i><span>${this.formatDuration(data.duration)}</span>`
        durationContainer.appendChild(durationDiv)
        console.log(`[StepSelectorController] Added completed duration: ${this.formatDuration(data.duration)}`)
      } else if (data.status_id === 2 && data.start_time) {
        // Running: show live timer (will be updated by run-timer controller)
        const timerDiv = document.createElement('div')
        timerDiv.className = 'text-xs text-gray-500 mt-0.5'
        timerDiv.setAttribute('data-controller', 'run-timer')
        timerDiv.setAttribute('data-run-timer-start-time-value', data.start_time)
        timerDiv.innerHTML = `<i class="fas fa-clock text-gray-400 mr-1"></i><span data-run-timer-target="elapsedTime">--:--</span>`
        durationContainer.appendChild(timerDiv)
        console.log(`[StepSelectorController] Added running timer with start_time: ${data.start_time}`)
        
        // Trigger Stimulus to connect the new controller
        if (window.Stimulus && window.Stimulus.router) {
          setTimeout(() => {
            if (window.Stimulus.router && typeof window.Stimulus.router.scan === 'function') {
              window.Stimulus.router.scan()
            }
          }, 0)
        }
      } else if (data.status_id === 1) {
        // Waiting: show waiting timer
        const waitingDiv = document.createElement('div')
        waitingDiv.className = 'text-xs text-gray-500 mt-0.5 space-y-0.5'
        
        if (data.submitted_at) {
          const timerDiv = document.createElement('div')
          timerDiv.setAttribute('data-controller', 'run-timer')
          timerDiv.setAttribute('data-run-timer-submitted-at-value', data.submitted_at)
          timerDiv.innerHTML = `<i class="fas fa-clock text-gray-400 mr-1"></i><span data-run-timer-target="elapsedTime">--:--</span>`
          waitingDiv.appendChild(timerDiv)
          console.log(`[StepSelectorController] Added waiting timer with submitted_at: ${data.submitted_at}`)
        }
        
        durationContainer.appendChild(waitingDiv)
        
        // Trigger Stimulus to connect the new controller
        if (window.Stimulus && window.Stimulus.router) {
          setTimeout(() => {
            if (window.Stimulus.router && typeof window.Stimulus.router.scan === 'function') {
              window.Stimulus.router.scan()
            }
          }, 0)
        }
      }
    } else {
      console.warn('[StepSelectorController] Duration container not found')
    }
  }

  // Clustering runs table: patch the Clusters column when finish broadcasts nber_clusters.
  updateRunClustersCellInDOM(runRow, data) {
    const clustersCell = runRow.querySelector('td[data-run-table-clusters-cell]')
    if (!clustersCell) return

    const raw = data.nber_clusters
    const count = raw == null || raw === '' ? 0 : parseInt(raw, 10)
    if (!Number.isFinite(count) || count <= 0) return

    clustersCell.setAttribute('data-sort-value', String(count))
    clustersCell.innerHTML =
      `<span class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-indigo-100 text-indigo-800">${count}</span>`
  }

  // Run row badge label + classes from server (Status#ui_label + Tailwind).
  getStatusConfig(statusId) {
    const id = String(statusId)
    const map = this.runStatusBadgesValue
    const row = map && (map[id] || map[statusId])
    if (row && row.ui_label) {
      return { name: row.ui_label, bg: row.bg, text: row.text }
    }
    return { name: "Unknown", bg: "bg-gray-100", text: "text-gray-800" }
  }

  // Format duration in seconds to HH:MM:SS or MM:SS
  formatDuration(seconds) {
    if (!seconds && seconds !== 0) return '0s'
    
    const hours = Math.floor(seconds / 3600)
    const minutes = Math.floor((seconds % 3600) / 60)
    const secs = seconds % 60
    
    if (hours > 0) {
      return `${hours}:${String(minutes).padStart(2, '0')}:${String(secs).padStart(2, '0')}`
    } else {
      return `${minutes}:${String(secs).padStart(2, '0')}`
    }
  }

  // Get status icon configuration by status name
  getStatusIconConfig(statusName) {
    if (!this.hasStatusIconsValue || !this.statusIconsValue) {
      console.error('[StepSelectorController] Status icons config not available - run the migration')
      return null
    }
    return this.statusIconsValue.find(s => s.key === statusName)
  }

  // Patch the multi-run 2x2 pipeline icon grid from live websocket counts.
  // Keys on the icons are waiting/running/completed/failed (see _steps_panel).
  updateMultiRunStatusGrid(stepElement, hNberAnalyses) {
    if (!stepElement || !hNberAnalyses || typeof hNberAnalyses !== 'object') return

    let icons = Array.from(stepElement.querySelectorAll('i[data-pipeline-status-key]'))
    // Fallback for panels rendered before data-pipeline-status-key existed:
    // the multi-run grid is always waiting/running/completed/failed in that order.
    if (!icons.length) {
      const iconContainer = stepElement.querySelector('.flex-shrink-0')
      const candidates = iconContainer
        ? Array.from(iconContainer.querySelectorAll('i')).filter((el) => !el.closest('button'))
        : []
      if (candidates.length !== 4) return
      const fallbackKeys = ['waiting', 'running', 'completed', 'failed']
      icons = candidates
      icons.forEach((el, idx) => {
        el.setAttribute('data-pipeline-status-key', fallbackKeys[idx])
      })
    }

    const nberCount = (statusId) => {
      const v = hNberAnalyses[statusId] ?? hNberAnalyses[String(statusId)]
      return parseInt(v, 10) || 0
    }

    const countForKey = (key) => {
      if (key === 'waiting' || key === 'pending') return nberCount(1)
      if (key === 'running') return nberCount(2)
      if (key === 'completed' || key === 'success') return nberCount(3)
      if (key === 'failed') return nberCount(4) + nberCount(5)
      return 0
    }

    const configKeyFor = (key) => {
      if (key === 'waiting') return 'pending'
      if (key === 'completed') return 'success'
      return key
    }

    // Same labels as the server-rendered grid (ApplicationHelper#run_summary_tooltip_label)
    const labelFor = (key) => {
      if (key === 'waiting' || key === 'pending') return 'Pending'
      if (key === 'running') return 'Running'
      if (key === 'completed' || key === 'success') return 'Success'
      if (key === 'failed') return 'Failed/Stopped'
      return key
    }

    icons.forEach((iconEl) => {
      const key = iconEl.getAttribute('data-pipeline-status-key')
      if (!key) return
      const count = countForKey(key)
      const prevCount = parseInt(iconEl.getAttribute('data-pipeline-status-count') || '', 10)
      const isActive = count > 0
      const cfg = this.getStatusIconConfig(configKeyFor(key))
      if (!cfg) return

      const spinClass = isActive && cfg.icon_spin ? ` ${cfg.icon_spin}` : ''
      const colorClass = isActive ? cfg.active_color : cfg.inactive_color
      const nextClassName = `${cfg.icon_base}${spinClass} text-sm ${colorClass}`
      if (iconEl.className !== nextClassName) {
        iconEl.className = nextClassName
      }
      if (!Number.isFinite(prevCount) || prevCount !== count) {
        iconEl.setAttribute('data-pipeline-status-count', String(count))
      }

      const tooltipText = `${labelFor(key)} (${count})`
      if (iconEl.getAttribute('title') !== tooltipText) {
        iconEl.setAttribute('title', tooltipText)
      }
      const tip = iconEl.parentElement && iconEl.parentElement.querySelector('div.absolute')
      if (tip) {
        const arrow = tip.querySelector(':scope > div')
        tip.textContent = tooltipText
        if (arrow) {
          tip.appendChild(arrow)
        }
      }
    })
  }

  _stepsPanelStepRows() {
    const roots = []
    if (this.hasStepsPanelTarget) {
      roots.push(this.stepsPanelTarget)
    }
    if (this.hasStepsPanelMobileTarget) {
      roots.push(this.stepsPanelMobileTarget)
    } else {
      const dropdownMenu = document.querySelector('[data-controller~="dropdown"] [data-dropdown-target="menu"]')
      if (dropdownMenu) {
        roots.push(dropdownMenu)
      }
    }

    const contentRoots = Array.from(this.element.querySelectorAll('[data-step-selector-target="content"]'))
    const isInsideContent = (el) => contentRoots.some((root) => root.contains(el))

    const rows = []
    roots.forEach((root) => {
      root.querySelectorAll('.step-item[data-step-id]').forEach((el) => {
        if (!isInsideContent(el)) {
          rows.push(el)
        }
      })
    })
    return rows
  }

  updateActiveStep(activeElementOrStepId) {
    let stepId = null
    if (
      activeElementOrStepId != null &&
      typeof activeElementOrStepId === 'object' &&
      typeof activeElementOrStepId.getAttribute === 'function'
    ) {
      stepId = activeElementOrStepId.getAttribute('data-step-id')
    } else if (activeElementOrStepId != null) {
      stepId = String(activeElementOrStepId)
    }
    if (!stepId) {
      stepId = this.currentStepId || this.element.getAttribute('data-current-step-id')
    }
    if (!stepId) {
      return
    }

    const stepIdStr = String(stepId)
    this._stepsPanelStepRows().forEach((el) => {
      const isSelected = el.getAttribute('data-step-id') === stepIdStr
      el.style.borderLeft = isSelected ? '4px solid #007bff' : '4px solid transparent'
      if (isSelected) {
        el.classList.add('active')
      } else {
        el.classList.remove('active')
      }
    })
    this.updateDropdownListSelection(stepIdStr)
  }
}

