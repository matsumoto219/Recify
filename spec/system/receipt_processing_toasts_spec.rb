require "rails_helper"
require_relative "../support/system_test_helpers"

RSpec.describe "レシート処理結果のトースト", type: :system do
  include ActiveJob::TestHelper

  let(:user) { create_system_test_user(push_notification_enabled: true) }
  let(:toast_source) do
    stream = Turbo::StreamsChannel.signed_stream_name([ user, :receipt_processing_toasts ])
    %(turbo-cable-stream-source[signed-stream-name="#{stream}"])
  end

  before do
    visit new_user_session_path
    fill_in "user_email", with: user.email
    fill_in "user_password", with: "password"
    click_button I18n.t("auth.sessions.submit")
    expect(page).to have_current_path(receipts_path, ignore_query: true)
  end

  def expect_only_toast(message)
    within "#toast-stream" do
      expect(page).to have_css(".notice-surface p", exact_text: message.squish, normalize_ws: true)
      expect(page).to have_css(".notice-surface", count: 1)
    end
  end

  it "別レシートの詳細・編集でも、本人の処理結果だけを一度ずつ表示する" do
    displayed = create(:receipt, :completed, user:)
    completed = create(:receipt, :processing, :with_image, user:)
    review = create(:receipt, :processing, :with_image, user:)
    other = create(:receipt, :processing, :with_image, user: create(:user, push_notification_enabled: true))
    visit receipt_path(displayed)
    expect(page).to have_css("#{toast_source}[connected]", count: 1, visible: :all)

    perform_enqueued_jobs(only: Turbo::Streams::ActionBroadcastJob) do
      other.update!(status: "failed")
      completed.update!(status: "completed")
    end
    expect_only_toast(I18n.t("flash.receipts.analysis_completed"))

    click_link I18n.t("common.edit"), href: edit_receipt_path(displayed, from: "show")
    expect(page).to have_current_path(edit_receipt_path(displayed), ignore_query: true)
    expect(page).to have_css("#{toast_source}[connected]", count: 1, visible: :all)
    perform_enqueued_jobs(only: Turbo::Streams::ActionBroadcastJob) do
      review.update!(status: "review_needed")
    end
    expect_only_toast(I18n.t("flash.receipts.analysis_review_needed"))
    expect_browser_console_clean
  end

  it "ログイン中のお問い合わせで、再接続しても切断中の結果を再送せず新しい結果だけを表示する", :mobile do
    missed = create(:receipt, :processing, :with_image, user:)
    failed = create(:receipt, :processing, :with_image, user:)
    visit contact_path
    expect(page).to have_css("#{toast_source}[connected]", visible: :all)
    page.execute_script("document.querySelector(arguments[0]).subscription.consumer.disconnect()", toast_source)
    expect(page).to have_no_css("#{toast_source}[connected]", visible: :all)
    perform_enqueued_jobs(only: Turbo::Streams::ActionBroadcastJob) do
      missed.update!(status: "completed")
    end

    page.execute_script("document.querySelector(arguments[0]).subscription.consumer.connect()", toast_source)
    expect(page).to have_css("#{toast_source}[connected]", visible: :all)
    perform_enqueued_jobs(only: Turbo::Streams::ActionBroadcastJob) do
      failed.update!(status: "failed")
    end
    expect_only_toast(I18n.t("flash.receipts.analysis_failed"))
    expect_browser_console_clean
  end
end
