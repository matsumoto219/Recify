require 'rails_helper'

RSpec.describe 'Notice surface', type: :request do
  let(:key) { 'ui.notice_surface_max_visible' }

  it '共通通知欄の描画時だけ表示上限を1回取得する' do
    create(:system_setting, key: key, value: SystemSettings.stored_value(1))
    queries = []
    subscriber = lambda do |event|
      payload = event.payload
      if payload[:sql].include?('FROM "system_settings"') && payload[:binds].any? { |bind| bind.value_for_database == key }
        queries << payload[:sql]
      end
    end

    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
      get root_path
      expect(response).to have_http_status(:ok)
      expect(Nokogiri::HTML(response.body).at_css('#flash')['data-notice-surface-max-visible']).to eq('1')
      expect(queries.size).to eq(1)

      sign_in create(:user)
      get external_services_status_path, as: :json
      expect(response).to have_http_status(:ok)
      expect(queries.size).to eq(1)
    end
  end

  it '不正な保存値は表示だけを既定件数に戻す' do
    setting = create(:system_setting, key: key, value: SystemSettings.stored_value(1))
    invalid_value = SystemSettings.stored_value(11)
    setting.update_column(:value, invalid_value)

    get root_path

    aggregate_failures do
      expect(response).to have_http_status(:ok)
      expect(Nokogiri::HTML(response.body).at_css('#flash')['data-notice-surface-max-visible']).to eq('5')
      expect(setting.reload.value).to eq(invalid_value)
    end
  end

  it '設定の接続障害を既定件数で隠さない' do
    allow(SystemSettings).to receive(:values_for).and_call_original
    allow(SystemSettings).to receive(:values_for).with([ key ]).and_raise(ActiveRecord::ConnectionNotEstablished)

    expect { get root_path }.to raise_error(ActionView::Template::Error) { |error|
      expect(error.cause).to be_a(ActiveRecord::ConnectionNotEstablished)
    }
  end

  describe 'レシートの処理結果の購読範囲' do
    let(:user) { create(:user) }
    let(:bell_stream) { Turbo::StreamsChannel.signed_stream_name([ user, :notifications ]) }
    let(:toast_stream) { Turbo::StreamsChannel.signed_stream_name([ user, :receipt_processing_toasts ]) }

    def stream_names
      Nokogiri::HTML(response.body).css('turbo-cable-stream-source').map { |source| source['signed-stream-name'] }
    end

    %i[
      new_receipt_path
      select_input_method_receipts_path
      new_upload_receipts_path
      settings_path
      settings_account_path
      settings_security_path
      notifications_path
      contact_path
    ].each do |path|
      it "ログイン後の#{path}は本人のベルと処理トーストだけを購読する" do
        sign_in user
        get public_send(path)

        expect(response).to have_http_status(:ok)
        expect(stream_names).to contain_exactly(bell_stream, toast_stream)
      end
    end

    it 'アカウント設定の入力エラーでセキュリティ画面を再表示しても購読を維持する' do
      sign_in user
      patch user_registration_path, params: { update_context: 'security', user: { password: '' } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(stream_names).to contain_exactly(bell_stream, toast_stream)
    end

    it 'ログイン中でも公開ページには購読を出さない' do
      sign_in user
      get terms_path

      expect(response).to have_http_status(:ok)
      expect(stream_names).to be_empty
    end

    it 'ログイン中の本人確認画面ではベルだけを購読する' do
      sign_in user
      get new_settings_security_reauthentication_path

      expect(response).to have_http_status(:ok)
      expect(stream_names).to contain_exactly(bell_stream)
    end

    it '管理画面では管理者本人のベルだけを購読する' do
      admin = create(:user, :admin)
      sign_in admin
      get admin_announcements_path

      expect(response).to have_http_status(:ok)
      expect(stream_names).to contain_exactly(Turbo::StreamsChannel.signed_stream_name([ admin, :notifications ]))
    end

    %i[contact_path new_user_session_path].each do |path|
      it "未ログインの#{path}には購読を出さない" do
        get public_send(path)

        expect(response).to have_http_status(:ok)
        expect(stream_names).to be_empty
      end
    end

    it 'ログイン中でも専用エラー画面には購読を出さない' do
      sign_in user
      get '/404'

      expect(response).to have_http_status(:not_found)
      expect(stream_names).to be_empty
    end
  end
end
