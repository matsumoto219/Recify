require "rails_helper"
require_relative "../support/system_test_helpers"

RSpec.describe "実Chrome system test harness", type: :system do
  def browser_reset_probe_state
    page.evaluate_script(<<~JAVASCRIPT)
      [
        document.cookie.split("; ").includes("recify_reset_probe=present"),
        localStorage.getItem("recify_reset_probe"),
        sessionStorage.getItem("recify_reset_probe")
      ]
    JAVASCRIPT
  end

  it "Stimulusを実行し、実ログイン後に完了済みレシートを表示する" do
    chrome_arguments = page.driver.browser.execute_cdp("Browser.getBrowserCommandLine").fetch("arguments")
    disabled_features = chrome_arguments
      .grep(/\A--disable-features=/)
      .flat_map { |argument| argument.split("=", 2).last.split(",") }
    expect(disabled_features).to include("DeferRendererTasksAfterInput")

    user = create_system_test_user
    create(
      :receipt,
      :completed,
      user: user,
      store_name: "システムテスト店",
      purchased_at: Time.zone.local(2026, 7, 12, 12, 0, 0)
    )
    queue_adapter = ActiveJob::Base.queue_adapter
    expect(queue_adapter).to respond_to(:enqueued_jobs)
    queued_job_count = queue_adapter.enqueued_jobs.size

    visit new_user_session_path
    fill_in "user_email", with: user.email
    fill_in "user_password", with: "password"

    wait_for_stimulus_controller("password-reveal")
    reveal_button = find("[data-password-reveal-target='button']")
    reveal_button.click

    expect(page).to have_css("#user_password[type='text']")
    expect(reveal_button["aria-pressed"]).to eq("true")

    click_button I18n.t("auth.sessions.submit")

    expect(page).to have_current_path(receipts_path, ignore_query: true)
    expect(page).to have_content("システムテスト店")
    wait_for_stimulus_controller("receipt-processing-sync")
    expect(queue_adapter.enqueued_jobs.size).to eq(queued_job_count)
    expect_browser_console_clean
  end

  it "セッションの終了処理で次のテストにCookieとストレージを残さない" do
    Capybara.using_session(:browser_reset_probe) do
      visit new_user_session_path
      page.execute_script(<<~JAVASCRIPT)
        document.cookie = "recify_reset_probe=present; Path=/"
        localStorage.setItem("recify_reset_probe", "present")
        sessionStorage.setItem("recify_reset_probe", "present")
      JAVASCRIPT
      expect(browser_reset_probe_state).to eq([ true, "present", "present" ])
    end

    Capybara.reset_sessions!

    Capybara.using_session(:browser_reset_probe) do
      visit new_user_session_path
      expect(browser_reset_probe_state).to eq([ false, nil, nil ])
    end
  end
end
