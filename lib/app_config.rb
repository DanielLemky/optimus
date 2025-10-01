require "yaml"

class AppConfig
  attr_reader :data

  DEFAULT_PATH = "config/config.yml".freeze

  def initialize(path = DEFAULT_PATH)
    @path = path
    @data = YAML.load_file(path)
  end

  def trade_amount_usdt
    data.fetch("trade_amount_usdt", 5)
  end

  def trade_settings
    data.fetch("trade_settings")
  end

  def market_exam_settings
    data.fetch("market_exam_settings", {})
  end

  def market_exam_interval
    market_exam_settings.fetch("interval", "1hour")
  end

  def market_exam_candle_count
    market_exam_settings.fetch("candle_count", 96)
  end

  def context_candle_count
    trade_settings.fetch("context_candle_count", trade_settings.fetch("candle_count", 120))
  end

  def context_intervals
    trade_settings.fetch("context_intervals", [])
  end

  def pairs
    data.fetch("pairs")
  end

  def grok_settings
    data.fetch("grok_settings")
  end

  def grok_prompt
    grok_signal_prompt
  end

  def grok_market_exam_prompt
    grok_settings.fetch("market_exam_prompt")
  end

  def grok_target_zone_prompt
    grok_settings.fetch("target_zone_prompt")
  end

  def grok_signal_prompt
    grok_settings.fetch("signal_prompt")
  end

  def positions_path
    data.fetch("positions_path", "positions.json")
  end

  def notifications
    data.fetch("notifications", {})
  end

  def discord_webhook_url
    notifications.fetch("discord_webhook_url", nil)
  end

  def discord_trade_webhook_url
    notifications.fetch("discord_trade_webhook_url", nil)
  end

  def discord_signal_webhook_url
    notifications.fetch("discord_signal_webhook_url", nil)
  end

  def discord_alert_webhook_url
    notifications.fetch("discord_alert_webhook_url", nil)
  end

  def [](key)
    data[key]
  end
end
