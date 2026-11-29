require "capybara"
require "selenium/webdriver"

module SystemTestChromeReset
  module Driver
    attr_writer :reset_origin

    private

    def execute_cdp(command, params = {})
      super
    rescue Selenium::WebDriver::Error::InvalidArgumentError => error
      raise unless @reset_origin &&
        command == "Storage.clearDataForOrigin" &&
        params[:origin] == "*" &&
        error.message.start_with?("invalid argument: * is not a valid URL")

      storage_types = params.fetch(:storageTypes).split(",")
      super("Network.clearBrowserCookies") if storage_types.delete("cookies")
      return if storage_types.empty?

      super(command, params.merge(origin: @reset_origin, storageTypes: storage_types.join(",")))
    end
  end

  module Session
    def reset!
      if server && driver.is_a?(Driver)
        chrome_driver = driver
        chrome_driver.reset_origin = server.base_url
      end

      super
    ensure
      chrome_driver.reset_origin = nil if chrome_driver
    end
  end
end

# Chrome 158でCapybaraのワイルドカードによる消去が拒否される。
# 修正済みのCapybaraに更新できたら削除する (https://github.com/teamcapybara/capybara/issues/2865)。
if Capybara::VERSION == "3.40.0"
  Capybara::Selenium::Driver::ChromeDriver.prepend(SystemTestChromeReset::Driver)
  Capybara::Session.prepend(SystemTestChromeReset::Session)
end
