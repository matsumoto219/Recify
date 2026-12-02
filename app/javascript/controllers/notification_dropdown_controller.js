import { Controller } from '@hotwired/stimulus'

const CLOSED_CLASSES = ['opacity-0', '-translate-y-2']
const CLOSE_DURATION_MS = 200

export default class extends Controller {
  static targets = ['button', 'panel', 'stream']
  static values = {
    url: String
  }

  connect () {
    this.handleOutsideClick = this.handleOutsideClick.bind(this)
    this.handleKeydown = this.handleKeydown.bind(this)
    this.closeBeforeCache = this.closeBeforeCache.bind(this)
    this.markMenuStale = this.markMenuStale.bind(this)
    this.closeTimer = null
    this.openFrame = null

    this.close({ animated: false })
    document.addEventListener('pointerdown', this.handleOutsideClick)
    document.addEventListener('keydown', this.handleKeydown)
    document.addEventListener('turbo:before-cache', this.closeBeforeCache)
    if (this.hasStreamTarget) {
      this.menuStale = !window.navigator.onLine
      this.streamObserver = new window.MutationObserver((mutations) => this.handleConnectionChange(mutations))
      this.streamObserver.observe(this.streamTarget, { attributeFilter: ['connected'], attributeOldValue: true })
      window.addEventListener('offline', this.markMenuStale)
    }
  }

  disconnect () {
    document.removeEventListener('pointerdown', this.handleOutsideClick)
    document.removeEventListener('keydown', this.handleKeydown)
    document.removeEventListener('turbo:before-cache', this.closeBeforeCache)
    window.removeEventListener('offline', this.markMenuStale)
    this.streamObserver?.disconnect()
    this.menuRequest?.abort()
    this.clearCloseTimer()
    this.cancelOpenFrame()
  }

  toggle (event) {
    event.preventDefault()

    if (this.isOpen()) {
      this.close()
    } else {
      this.open()
    }
  }

  open () {
    const panel = this.panelElement()
    if (!panel) return

    const surface = this.surfaceElement(panel)
    const motion = this.motionElement(panel)
    this.clearCloseTimer()
    this.cancelOpenFrame()
    surface?.classList.remove(...CLOSED_CLASSES)
    panel.classList.remove('hidden')
    this.buttonTarget?.setAttribute('aria-expanded', 'true')

    if (this.prefersReducedMotion()) {
      motion?.classList.remove(...CLOSED_CLASSES)
      return
    }

    this.openFrame = requestAnimationFrame(() => {
      motion?.classList.remove(...CLOSED_CLASSES)
      this.openFrame = null
    })
  }

  close ({ animated = true } = {}) {
    const panel = this.panelElement()
    if (!panel) return

    const surface = this.surfaceElement(panel)
    const motion = this.motionElement(panel)
    this.clearCloseTimer()
    this.cancelOpenFrame()
    this.buttonTarget?.setAttribute('aria-expanded', 'false')

    if (!animated || this.prefersReducedMotion() || panel.classList.contains('hidden')) {
      motion?.classList.add(...CLOSED_CLASSES)
      surface?.classList.remove(...CLOSED_CLASSES)
      panel.classList.add('hidden')
      return
    }

    surface?.classList.add(...CLOSED_CLASSES)

    this.closeTimer = setTimeout(() => {
      motion?.classList.add(...CLOSED_CLASSES)
      surface?.classList.remove(...CLOSED_CLASSES)
      panel.classList.add('hidden')
      this.closeTimer = null
    }, CLOSE_DURATION_MS)
  }

  handleOutsideClick (event) {
    if (!this.isOpen()) return
    if (this.element.contains(event.target)) return
    if (this.panelElement()?.contains(event.target)) return

    this.close()
  }

  handleKeydown (event) {
    if (event.key !== 'Escape') return
    if (!this.isOpen()) return

    this.close()
    this.buttonTarget?.focus()
  }

  closeBeforeCache () {
    this.menuRequest?.abort()
    this.close({ animated: false })
  }

  markMenuStale () {
    this.menuStale = true
    this.menuRequest?.abort()
  }

  handleConnectionChange (mutations) {
    if (!this.hasStreamTarget) return

    // 初回の購読成立では取り直さない。切断と再接続が同じ通知にまとまる場合も扱う。
    if (mutations.some(({ oldValue }) => oldValue !== null)) this.markMenuStale()
    if (!this.menuStale || !this.streamTarget.hasAttribute('connected')) return

    this.menuStale = false
    this.refreshMenu()
  }

  async refreshMenu () {
    const targets = [
      this.element.querySelector('#notifications_unread_badge'),
      this.panelElement()?.querySelector('#notifications_dropdown_content')
    ]
    if (!this.hasUrlValue || targets.some((target) => !target)) return

    const streamName = this.streamTarget.getAttribute('signed-stream-name')
    if (!streamName) return

    const request = new AbortController()
    this.menuRequest = request
    try {
      const response = await window.fetch(this.urlValue, {
        headers: {
          Accept: 'text/html'
        },
        credentials: 'same-origin',
        mode: 'same-origin',
        redirect: 'error',
        cache: 'no-store',
        signal: request.signal
      })
      if (!response.ok || response.redirected || !response.headers.get('content-type')?.startsWith('text/html')) return

      const html = new DOMParser().parseFromString(await response.text(), 'text/html')
      if (request.signal.aborted || !this.element.isConnected || !this.hasStreamTarget ||
        this.streamTarget.getAttribute('signed-stream-name') !== streamName) return

      const wrapper = html.body.firstElementChild
      if (html.body.childElementCount !== 1 || wrapper.dataset.notificationsStreamName !== streamName ||
        wrapper.childElementCount !== targets.length) return

      const replacements = targets.map((target) => wrapper.querySelector(`:scope > #${target.id}`))
      if (replacements.some((replacement) => !replacement)) return

      // 取得中にbroadcastや設定変更で置換された表示は、新しい方を維持する。
      targets.forEach((target, index) => {
        if (target.isConnected) target.replaceWith(replacements[index])
      })
    } catch {
      // 通信失敗やセッション切替時は、表示中のベルを維持する。
    } finally {
      if (this.menuRequest === request) this.menuRequest = null
    }
  }

  isOpen () {
    return this.buttonTarget?.getAttribute('aria-expanded') === 'true'
  }

  clearCloseTimer () {
    if (!this.closeTimer) return

    clearTimeout(this.closeTimer)
    this.closeTimer = null
  }

  cancelOpenFrame () {
    if (this.openFrame === null) return

    cancelAnimationFrame(this.openFrame)
    this.openFrame = null
  }

  prefersReducedMotion () {
    return window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches
  }

  panelElement () {
    if (this.hasPanelTarget) return this.panelTarget

    const panelId = this.buttonTarget?.getAttribute('aria-controls')
    if (!panelId) return null

    return document.getElementById(panelId)
  }

  motionElement (panel) {
    return panel?.querySelector('[data-notification-dropdown-motion]') || panel
  }

  surfaceElement (panel) {
    return panel?.querySelector('[data-notification-dropdown-surface]') || panel
  }
}
