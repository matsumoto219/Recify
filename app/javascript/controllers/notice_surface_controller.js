import { Controller } from '@hotwired/stimulus'

// setTimeout の上限は符号付き32bit整数。部分一致や指数表記は受け付けない。
const MAX_TIMER_DELAY = 2147483647

function positiveInteger (value, maximum, fallback) {
  if (!/^[1-9]\d{0,9}$/.test(value)) return fallback

  const number = Number(value)
  return number <= maximum ? number : fallback
}

// Connects to data-controller="notice-surface"
export default class extends Controller {
  static values = {
    animation: String,
    autoDismiss: Boolean,
    autoDismissDelay: String,
    removeBeforeCache: Boolean
  }

  initialize () {
    this.handleBeforeCache = this.handleBeforeCache.bind(this)
  }

  connect () {
    if (this.closing) {
      this.element.remove()
      return
    }

    const container = this.element.closest('[data-notice-surface-container]')
    if (container) this.enforceContainerLimit(container)
    if (!this.element.isConnected) return

    if (this.removeBeforeCacheValue) {
      document.addEventListener('turbo:before-cache', this.handleBeforeCache)
    }

    if (this.element.classList.contains('opacity-0')) {
      if (this.prefersReducedMotion()) {
        this.reveal()
      } else {
        this.enterFrame = requestAnimationFrame(() => {
          this.enterFrame = null
          this.reveal()
        })
      }
    }

    this.startAutoDismissTimer()
  }

  reveal () {
    this.element.classList.remove('opacity-0')
    if (this.animationValue === 'slide_right') this.element.classList.remove('translate-x-full')
    if (this.animationValue === 'slide_down') this.element.classList.remove('-translate-y-4')
  }

  close () {
    if (!this.element.isConnected || this.closing) return

    this.clearCallbacks()
    this.closing = true
    if (this.prefersReducedMotion()) {
      this.element.remove()
      return
    }

    this.element.classList.add('opacity-0', '-translate-y-2')
    this.removeTimeout = setTimeout(() => this.element.remove(), 250)
  }

  disconnect () {
    document.removeEventListener('turbo:before-cache', this.handleBeforeCache)
    this.clearCallbacks()
  }

  handleBeforeCache () {
    this.clearCallbacks()
    this.element.remove()
  }

  prefersReducedMotion () {
    return this.element.closest('[data-notice-surface-container]') && window.matchMedia?.('(prefers-reduced-motion: reduce)').matches
  }

  enforceContainerLimit (container) {
    const maxVisible = positiveInteger(container.dataset.noticeSurfaceMaxVisible, 10, 5)
    const notices = Array.from(container.querySelectorAll('[data-controller~="notice-surface"]')).filter((notice) => (
      notice.closest('[data-notice-surface-container]') === container
    ))
    const excessCount = notices.length - maxVisible
    if (excessCount <= 0) return

    notices.slice(0, excessCount).forEach((notice) => notice.remove())
  }

  startAutoDismissTimer () {
    if (!this.autoDismissValue) return

    const delay = positiveInteger(this.autoDismissDelayValue, MAX_TIMER_DELAY, 4000)
    this.dismissDeadline ||= performance.now() + delay
    const remaining = Math.max(this.dismissDeadline - performance.now(), 0)

    this.dismissTimeout = setTimeout(() => this.close(), remaining)
  }

  clearCallbacks () {
    if (this.enterFrame != null) {
      cancelAnimationFrame(this.enterFrame)
      this.enterFrame = null
    }
    clearTimeout(this.dismissTimeout)
    clearTimeout(this.removeTimeout)
  }
}
