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
    context_intervals = @config.context_intervals
    context_count = @config.context_candle_count

    @config.pairs.keys.each_with_object({}) do |pair, acc|
      acc[pair] = fetch_pair_snapshot(pair, trade_settings, context_intervals, context_count)
    end
  end

  def fetch_interval(interval, count, include_candles: true)
    @config.pairs.keys.each_with_object({}) do |pair, acc|
      acc[pair] = snapshot_for(pair, interval, count, include_candles: include_candles)
    end
  end

  private

  def fetch_pair_snapshot(pair, trade_settings, context_intervals, context_count)
    primary = snapshot_for(pair, trade_settings["candle_interval"], trade_settings["candle_count"], include_candles: true)
    contexts = build_context_snapshots(pair, context_intervals, context_count)
    primary[:contexts] = contexts unless contexts.empty?
    primary
  end

  def build_context_snapshots(pair, context_intervals, context_count)
    Array(context_intervals).each_with_object({}) do |interval, acc|
      acc[interval] = snapshot_for(pair, interval, context_count, include_candles: false)
    end
  end

  def analyze_candles(candles, include_candles: true)
    prices = candles.map { |c| c[:close] }
    volumes = candles.map { |c| c[:volume] }
    first_volume = volumes.first.to_f
    volume_change = first_volume.zero? ? 0.0 : ((volumes.last - first_volume) / first_volume * 100).round(2)

    snapshot = {
      trend: percent_change(prices.first, prices.last),
      volatility: percent_change(prices.min, prices.max),
      current_price: prices.last,
      volume_change: volume_change
    }

    snapshot[:candles] = candles if include_candles
    snapshot
  end

  def snapshot_for(pair, interval, count, include_candles: true)
    candles = @kucoin.get_candles(pair, interval, count)
    return DEFAULT_SNAPSHOT.dup unless candles&.any?
    analyze_candles(candles, include_candles: include_candles)
  rescue StandardError => e
    @logger&.warning("Failed to fetch candles for #{pair} (#{interval}): #{e.message}")
    DEFAULT_SNAPSHOT.dup
  end

  def percent_change(base, quote)
    return 0.0 if base.nil? || base.to_f.zero?

    ((quote - base) / base * 100).round(2)
  end
end
