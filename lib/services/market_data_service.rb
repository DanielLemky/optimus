class MarketDataService
  DEFAULT_SNAPSHOT = {
    trend: 0.0,
    volatility: 0.0,
    current_price: 0.0,
    volume_change: 0.0,
    candles: nil
  }.freeze

  def initialize(kucoin:, config:, logger: nil)
    @kucoin = kucoin
    @config = config
    @logger = logger
  end

  def fetch_all
    trade_settings = @config.trade_settings
    @config.pairs.keys.each_with_object({}) do |pair, acc|
      acc[pair] = fetch_pair_data(pair, trade_settings)
    end
  end

  private

  def fetch_pair_data(pair, trade_settings)
    candles = @kucoin.get_candles(pair, trade_settings["candle_interval"], trade_settings["candle_count"])
    return DEFAULT_SNAPSHOT.dup if candles.nil? || candles.empty?

    analyze_candles(candles)
  rescue StandardError => e
    @logger&.warning("Failed to fetch candles for #{pair}: #{e.message}")
    DEFAULT_SNAPSHOT.dup
  end

  def analyze_candles(candles)
    prices = candles.map { |c| c[:close] }
    volumes = candles.map { |c| c[:volume] }
    first_volume = volumes.first.to_f
    volume_change = first_volume.zero? ? 0.0 : ((volumes.last - first_volume) / first_volume * 100).round(2)

    {
      trend: percent_change(prices.first, prices.last),
      volatility: percent_change(prices.min, prices.max),
      current_price: prices.last,
      volume_change: volume_change,
      candles: candles
    }
  end

  def percent_change(base, quote)
    return 0.0 if base.nil? || base.to_f.zero?

    ((quote - base) / base * 100).round(2)
  end
end
