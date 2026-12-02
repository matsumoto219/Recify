# frozen_string_literal: true

require "json"
require "open3"
require "spec_helper"

RSpec.describe "Notice surface Stimulus controller" do
  def run_controller_script(script)
    source = File.read(File.expand_path("../../app/javascript/controllers/notice_surface_controller.js", __dir__))
      .sub("import { Controller } from '@hotwired/stimulus'", "class Controller {}")
      .sub("export default class extends Controller", "class NoticeSurfaceController extends Controller")
    harness = <<~JAVASCRIPT
      #{source}
      let now = 0
      let sequence = 0
      const timers = new Map()
      const frames = new Map()
      globalThis.performance = { now: () => now }
      globalThis.setTimeout = (callback, delay) => {
        timers.set(++sequence, { callback, delay })
        return sequence
      }
      globalThis.clearTimeout = (id) => timers.delete(id)
      globalThis.requestAnimationFrame = (callback) => { frames.set(++sequence, callback); return sequence }
      globalThis.cancelAnimationFrame = (id) => frames.delete(id)
      globalThis.document = new EventTarget()
      globalThis.window = { matchMedia: () => ({ matches: false }) }
      const delays = () => Array.from(timers.values(), (timer) => timer.delay)

      const nodes = []
      const stack = {
        dataset: { noticeSurfaceMaxVisible: '5' },
        querySelectorAll: () => nodes.filter((element) => element.isConnected)
      }
      function notice (delay, container = stack) {
        const classes = new Set(['opacity-0'])
        const element = {
          dataset: {}, isConnected: true, closest: () => container,
          classList: {
            add: (...names) => names.forEach((name) => classes.add(name)),
            remove: (...names) => names.forEach((name) => classes.delete(name)),
            contains: (name) => classes.has(name)
          },
          remove () { this.isConnected = false }
        }
        nodes.push(element)
        const controller = Object.assign(new NoticeSurfaceController(), {
          element, autoDismissValue: delay !== false, autoDismissDelayValue: delay ?? ''
        })
        controller.initialize()
        return controller
      }
      #{script}
    JAVASCRIPT
    stdout, stderr, status = Open3.capture3("node", stdin_data: harness)
    raise stderr unless status.success?

    JSON.parse(stdout)
  end

  it "falls back to five for invalid container limits and only evicts from the closest stack" do
    result = run_controller_script(<<~JAVASCRIPT)
      const nested = notice(false, {}).element
      const retained = [undefined, '0', '-1', '11', '2junk', '1.5', '1', '10'].map((limit) => {
        nodes.splice(1)
        stack.dataset.noticeSurfaceMaxVisible = limit
        for (let i = 0; i < 11; i++) notice(false).connect()
        return nodes.slice(1).filter((element) => element.isConnected).length
      })
      process.stdout.write(JSON.stringify([retained, nested.isConnected]))
    JAVASCRIPT

    expect(result).to eq([ [ 5, 5, 5, 5, 5, 5, 1, 10 ], true ])
  end

  it "enforces FIFO even when a persistent notice reconnects to a full stack" do
    result = run_controller_script(<<~JAVASCRIPT)
      stack.dataset.noticeSurfaceMaxVisible = '1'
      const returning = notice(false)
      returning.connect()
      returning.element.remove()
      returning.disconnect()
      const oldest = notice(false)
      oldest.connect()
      nodes.push(nodes.shift())
      returning.element.isConnected = true
      returning.connect()
      process.stdout.write(JSON.stringify([oldest.element.isConnected, returning.element.isConnected, delays()]))
    JAVASCRIPT

    expect(result).to eq([ false, true, [] ])
  end

  it "uses four seconds for invalid delays while preserving valid independent deadlines" do
    result = run_controller_script(<<~JAVASCRIPT)
      const configured = [undefined, '', '0', '-1', '1.5', '1e2', '5junk', 'Infinity', '2147483648',
        '9007199254740993', '1', '7000', '2147483647']
      const scheduled = configured.map((value) => {
        const controller = notice(value)
        controller.connect()
        const [delay] = delays()
        controller.disconnect()
        controller.element.remove()
        return delay
      })
      process.stdout.write(JSON.stringify(scheduled))
    JAVASCRIPT

    expect(result).to eq([ 4000 ] * 10 + [ 1, 7000, 2_147_483_647 ])
  end

  it "resumes the remaining time once, independently of another notice" do
    result = run_controller_script(<<~JAVASCRIPT)
      const first = notice('4000')
      first.connect()
      now = 100
      first.disconnect()
      notice('7000').connect()
      now = 1500
      first.connect()
      process.stdout.write(JSON.stringify(delays()))
    JAVASCRIPT

    expect(result).to eq([ 7000, 2500 ])
  end

  it "does not reveal a closing notice or leave callbacks after Turbo caches the page" do
    result = run_controller_script(<<~JAVASCRIPT)
      const controller = notice('4000')
      controller.removeBeforeCacheValue = true
      controller.connect()
      controller.close()
      controller.close()
      frames.forEach((callback) => callback())
      const closing = [controller.element.classList.contains('opacity-0'), timers.size]
      document.dispatchEvent(new Event('turbo:before-cache'))
      process.stdout.write(JSON.stringify([closing, controller.element.isConnected, timers.size, frames.size]))
    JAVASCRIPT

    expect(result).to eq([ [ true, 1 ], false, 0, 0 ])
  end

  it "skips motion in the stack without changing the deadline or inline notice transitions" do
    result = run_controller_script(<<~JAVASCRIPT)
      window.matchMedia = () => ({ matches: true })
      const stacked = notice('7000')
      const inline = notice('7000', null)
      stacked.connect()
      inline.connect()
      const initial = [stacked, inline].map((controller) => controller.element.classList.contains('opacity-0'))
      const scheduled = delays()
      now = 7000
      Array.from(timers.values()).forEach((timer) => timer.callback())
      process.stdout.write(JSON.stringify([initial, scheduled, stacked.element.isConnected, inline.element.isConnected, delays()]))
    JAVASCRIPT

    expect(result).to eq([ [ false, true ], [ 7000, 7000 ], false, true, [ 250 ] ])
  end
end
