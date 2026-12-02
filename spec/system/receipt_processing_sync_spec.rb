require "rails_helper"
require_relative "../support/system_test_helpers"

RSpec.describe "レシート処理カードの実Chrome同期", type: :system do
  include ActiveJob::TestHelper

  def sign_in_through_browser(user)
    visit new_user_session_path
    fill_in "user_email", with: user.email
    fill_in "user_password", with: "password"
    click_button I18n.t("auth.sessions.submit")
    expect(page).to have_current_path(receipts_path, ignore_query: true)
  end

  def processing_card_selector(receipt)
    "##{receipt.dom_target_id}"
  end

  def force_processing_card_sync(require_poll: true)
    result = page.evaluate_async_script(<<~JAVASCRIPT, Capybara.default_max_wait_time * 1000, require_poll)
      const timeoutMilliseconds = arguments[0]
      const requirePoll = arguments[1]
      const done = arguments[arguments.length - 1]
      const deadline = window.performance.now() + timeoutMilliseconds

      const waitForIdleController = (resolve, reject) => {
        const controller = window.Stimulus?.controllers?.find((candidate) => {
          return candidate.identifier === 'receipt-processing-sync' &&
            candidate.element.id === 'receipts-results'
        })

        if (controller && !controller.syncInFlight) {
          resolve(controller)
          return
        }
        if (window.performance.now() >= deadline) {
          reject(new Error('receipt-processing-sync controller did not become idle'))
          return
        }

        window.setTimeout(() => waitForIdleController(resolve, reject), 25)
      }

      new Promise(waitForIdleController)
        .then(async (controller) => {
          const completedBefore = controller.completedPollCount
          await controller.syncNow()
          done({
            ok: !requirePoll || controller.completedPollCount > completedBefore,
            completedPollCount: controller.completedPollCount
          })
        })
        .catch((error) => done({ ok: false, error: error.message }))
    JAVASCRIPT

    expect(result.fetch("ok")).to be(true), result.inspect
  end

  def clear_scheduled_processing_card_sync
    cleared = page.evaluate_async_script(<<~JAVASCRIPT, Capybara.default_max_wait_time * 1000)
      const timeoutMilliseconds = arguments[0]
      const done = arguments[arguments.length - 1]
      const deadline = window.performance.now() + timeoutMilliseconds

      const clearWhenIdle = () => {
        const controller = window.Stimulus?.controllers?.find((candidate) => {
          return candidate.identifier === 'receipt-processing-sync' &&
            candidate.element.id === 'receipts-results'
        })
        if (controller && !controller.syncInFlight) {
          controller.clearPollTimer()
          done(true)
          return
        }
        if (window.performance.now() >= deadline) {
          done(false)
          return
        }

        window.setTimeout(clearWhenIdle, 25)
      }

      clearWhenIdle()
    JAVASCRIPT

    expect(cleared).to be(true)
  end

  def create_processing_fixture(user)
    receipt = create(:receipt, :processing, :with_image, user:, store_name: "処理同期店")
    run = create(
      :receipt_analysis_run,
      :running,
      receipt:,
      stage: "ocr",
      ocr_started_at: Time.current
    )
    [ receipt, run ]
  end

  it "完了通知の表示を保ったまま検索一覧の件数と金額順を更新する" do
    user = create_system_test_user(push_notification_enabled: true)
    listed = create(:receipt, :completed, user:, store_name: "検索対象店", total_amount: 100)
    receipt, = create_processing_fixture(user)
    sign_in_through_browser(user)
    visit receipts_path(q: listed.store_name, sort: "amount_desc")
    %i[receipts receipt_processing_toasts].each do |name|
      stream = Turbo::StreamsChannel.signed_stream_name([ user, name ])
      expect(page).to have_css(%(turbo-cable-stream-source[signed-stream-name="#{stream}"][connected]), visible: :all)
    end
    expect(page).to have_no_css(processing_card_selector(receipt))

    # 独立したbroadcast jobは、カードより先に完了通知が届く場合もある。
    clear_enqueued_jobs
    perform_enqueued_jobs(only: ->(job) { job.is_a?(Turbo::Streams::ActionBroadcastJob) && job.arguments.last[:target] == "toast-stream" }) do
      receipt.update!(status: "completed", store_name: listed.store_name, total_amount: 200)
    end
    message = I18n.t("flash.receipts.analysis_completed")
    toast = find("#toast-stream .notice-surface", text: message)

    perform_enqueued_jobs(only: Turbo::Streams::ActionBroadcastJob)
    expect(page).to have_css("#receipts-list-grid > #{processing_card_selector(receipt)}:first-child")
    expect(page).to have_css("#receipts-page-header", text: I18n.t("dashboard.count", count: 2))
    expect(page).to have_css("#receipts_search_summary [data-summary-key='receipts_count'][data-raw-value='2']", visible: :all)
    expect(find("#toast-stream .notice-surface", text: message).native).to eq(toast.native)
    expect_browser_console_clean
  end

  it "検索中に複数の更新が届いても古い一覧へ戻さず検索完了後に一度だけ再取得する" do
    user = create_system_test_user
    receipt = create(:receipt, :completed, user:)
    sign_in_through_browser(user)
    wait_for_stimulus_controller("search")

    queries = page.evaluate_async_script(<<~JAVASCRIPT, receipt.store_name)
      const query = arguments[0]
      const done = arguments[arguments.length - 1]
      const search = window.Stimulus.controllers.find((candidate) => candidate.identifier === 'search')
      const originalFetch = window.fetch
      const queries = []
      let release
      const barrier = new Promise((resolve) => { release = resolve })
      window.fetch = async (url, options) => {
        if (options?.headers?.['X-Recify-Search']) {
          queries.push(url.searchParams.get('q'))
          if (queries.length === 1) await barrier
        }
        return originalFetch(url, options)
      }

      const pending = search.performSearch({ value: query })
      search.refreshResults()
      search.refreshResults()
      release()
      pending.then(() => done(queries)).finally(() => { window.fetch = originalFetch })
    JAVASCRIPT

    expect(queries).to eq([ receipt.store_name, receipt.store_name ])
    expect(page).to have_current_path(receipts_path(q: receipt.store_name))
    expect(page).to have_css(processing_card_selector(receipt))
    expect_browser_console_clean
  end

  it "revision一致時はDOMを保ち、OCRからAIへの更新時だけカードを置換する" do
    user = create_system_test_user
    receipt, run = create_processing_fixture(user)
    card_selector = processing_card_selector(receipt)

    sign_in_through_browser(user)
    wait_for_stimulus_controller("receipt-processing-sync")
    expect(page).to have_css("#{card_selector}[data-receipt-card-phase='ocr']")

    initial_revision = find(card_selector).native.dom_attribute("data-receipt-card-state-revision")
    expect(initial_revision).to match(/\A\d+\z/)
    page.execute_script("document.querySelector(arguments[0]).dataset.syncSentinel = 'unchanged'", card_selector)
    force_processing_card_sync

    expect(page).to have_css(
      "#{card_selector}[data-sync-sentinel='unchanged']" \
      "[data-receipt-card-state-revision='#{initial_revision}']"
    )

    clear_scheduled_processing_card_sync
    changed_at = [ Time.current, run.updated_at, receipt.updated_at ].max + 2.seconds
    run.update_columns(
      stage: "ai",
      ocr_finished_at: changed_at,
      ai_started_at: changed_at,
      updated_at: changed_at
    )
    force_processing_card_sync

    expect(page).to have_css(
      "#{card_selector}[data-receipt-card-phase='ai'][data-receipt-card-terminal='false']" \
      "[data-receipt-processing-sync-target='card'][data-receipt-card-state-revision]" \
      ":not([data-receipt-card-state-revision='']):not([data-receipt-card-state-revision='#{initial_revision}'])" \
      ":not([data-sync-sentinel])"
    )
    expect_browser_console_clean
  end

  it "processingからcompletedへの更新を反映してpolling対象から外す" do
    user = create_system_test_user
    receipt, run = create_processing_fixture(user)
    card_selector = processing_card_selector(receipt)

    sign_in_through_browser(user)
    wait_for_stimulus_controller("receipt-processing-sync")
    expect(page).to have_css("#{card_selector}[data-receipt-card-phase='ocr']")

    clear_scheduled_processing_card_sync
    terminal_at = [ Time.current, run.updated_at, receipt.updated_at ].max + 2.seconds
    run.update_columns(
      status: "succeeded",
      stage: "completed",
      finalized_at: terminal_at,
      updated_at: terminal_at
    )
    receipt.update_columns(status: "completed", updated_at: terminal_at)
    force_processing_card_sync(require_poll: false)

    terminal_card_selector = "#{card_selector}[data-receipt-card-phase='completed']" \
      "[data-receipt-card-terminal='true']:not([data-receipt-processing-sync-target])"
    expect(page).to have_css(terminal_card_selector)
    terminal_card = find(terminal_card_selector)
    aggregate_failures do
      expect(terminal_card).to have_link(I18n.t("receipt_cards.actions.show"))
      expect(terminal_card).to have_link(I18n.t("receipt_cards.actions.edit"))
    end

    polling_state = page.evaluate_script(<<~JAVASCRIPT)
      (() => {
        const controller = window.Stimulus.controllers.find((candidate) => {
          return candidate.identifier === 'receipt-processing-sync' &&
            candidate.element.id === 'receipts-results'
        })
        return { hasCardTarget: controller.hasCardTarget, pollTimer: controller.pollTimer }
      })()
    JAVASCRIPT
    aggregate_failures do
      expect(polling_state.fetch("hasCardTarget")).to be(false)
      expect(polling_state.fetch("pollTimer")).to be_nil
    end
    expect_browser_console_clean
  end
end
