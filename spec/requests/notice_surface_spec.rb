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
end
