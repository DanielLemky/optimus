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
    grok_settings.fetch("prompt")
  end

  def positions_path
    data.fetch("positions_path", "positions.json")
  end

  def [](key)
    data[key]
  end
end
