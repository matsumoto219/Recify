require "rails_helper"
require_relative "../support/system_test_helpers"

RSpec.describe "通知ベルの再同期", type: :system do
  include ActiveJob::TestHelper

  def stream_selector
    'turbo-cable-stream-source[data-notification-dropdown-target="stream"]'
  end

  def open_bell(user)
    visit new_user_session_path
    fill_in "user_email", with: user.email
    fill_in "user_password", with: "password"
    click_button I18n.t("auth.sessions.submit")
    expect(page).to have_current_path(receipts_path, ignore_query: true)
    visit settings_path
    find('[data-notification-dropdown-target="button"]').click
    expect(page).to have_css("#{stream_selector}[connected]", visible: :all)
  end

  def disconnect_bell
    page.execute_script("document.querySelector(arguments[0]).subscription.consumer.disconnect()", stream_selector)
    expect(page).to have_no_css("#{stream_selector}[connected]", visible: :all)
  end

  def reconnect_bell
    page.execute_script("document.querySelector(arguments[0]).subscription.consumer.connect()", stream_selector)
    expect(page).to have_css("#{stream_selector}[connected]", visible: :all)
  end

  it "初回表示では二重取得せず、再接続時に切断中の既読・未読を取り戻す" do
    user = create_system_test_user
    previous = create(:notification, user:, title: "接続中の通知")
    open_bell(user)
    expect(page).to have_css("#notifications_unread_badge", text: "1")
    expect(page.evaluate_script("performance.getEntriesByName(new URL(arguments[0], location.origin).href).length", menu_notifications_path)).to eq(0)
    disconnect_bell

    perform_enqueued_jobs(only: Turbo::Streams::ActionBroadcastJob) do
      previous.mark_as_read!
      create(:notification, user:, title: "切断中の通知その一")
      create(:notification, user:, title: "切断中の通知その二")
    end
    expect(page).to have_css("#notifications_unread_badge", text: "1")
    expect(page).to have_no_css("#notifications_dropdown_content", text: "切断中の通知", wait: 0)
    reconnect_bell

    expect(page).to have_css("#notifications_unread_badge", text: "2")
    expect(page).to have_css("#notifications_dropdown_content", text: "切断中の通知その二")
    expect(page).to have_css("#notifications_dropdown_content", text: "切断中の通知その一")
    expect(page).to have_no_css("#toast-stream .notice-surface")
    expect(user.notifications.unread.count).to eq(2)
    expect_browser_console_clean
  end

  it "再取得の応答が遅れても、その間に届いた新しい通知を上書きしない" do
    user = create_system_test_user
    open_bell(user)
    disconnect_bell
    page.execute_script(<<~JAVASCRIPT, menu_notifications_path)
      const path = arguments[0]
      const originalFetch = window.fetch
      window.fetch = async (url, options) => {
        const response = await originalFetch(url, options)
        if (new URL(url, location.href).pathname !== path) return response

        window.fetch = originalFetch
        const snapshot = new Response(await response.text(), { headers: response.headers })
        return new Promise((resolve) => {
          window.releaseMenuResponse = () => resolve(snapshot)
          document.documentElement.dataset.menuResponse = 'pending'
        })
      }
    JAVASCRIPT
    reconnect_bell
    expect(page).to have_css("html[data-menu-response='pending']")
    perform_enqueued_jobs(only: Turbo::Streams::ActionBroadcastJob) do
      create(:notification, user:, title: "再接続後の新着通知")
    end
    expect(page).to have_css("#notifications_unread_badge", text: "1")
    expect(page).to have_css("#notifications_dropdown_content", text: "再接続後の新着通知")

    page.evaluate_async_script(<<~JAVASCRIPT)
      const done = arguments[arguments.length - 1]
      window.releaseMenuResponse()
      requestAnimationFrame(() => requestAnimationFrame(() => done(true)))
    JAVASCRIPT
    expect(page).to have_css("#notifications_unread_badge", text: "1")
    expect(page).to have_css("#notifications_dropdown_content", text: "再接続後の新着通知")
    expect_browser_console_clean
  end
end
