class SignalService
  MIN_POSITION_VALUE = 0.01

  def initialize(grok_client:, config:, logger: nil)
    @grok = grok_client
    @config = config
    @logger = logger
  end

  def fetch_signals(market_data, open_positions)
    payload = build_payload(market_data, open_positions)
    @grok.analyze_market(payload)
  rescue GrokClient::MissingTargetsError => e
    @logger&.warning("Grok response missing targets; defaulting to HOLD for: #{e.pairs.join(', ')}")
    hold_all_signals
  end

  private

  def build_payload(market_data, open_positions)
    @config.pairs.keys.each_with_object({}) do |pair, acc|
      pair_str = pair.to_s
      info = market_data[pair] || {}
      acc[pair] = {
        trend: info.fetch(:trend, 0.0),
        volatility: info.fetch(:volatility, 0.0),
        current_price: info.fetch(:current_price, 0.0),
        volume_change: info.fetch(:volume_change, 0.0),
        candles: info[:candles]
      }

      if info[:contexts].is_a?(Hash)
        acc[pair][:contexts] = info[:contexts].each_with_object({}) do |(interval, ctx), context_hash|
          context_hash[interval] = {
            trend: ctx[:trend],
            volatility: ctx[:volatility],
            volume_change: ctx[:volume_change],
            current_price: ctx[:current_price]
          }
        end
      end

      positions = significant_positions(open_positions[pair_str], acc[pair][:current_price])
      if positions.any?
        acc[pair][:positions] = positions.map do |pos|
          {
            entry_price: pos[:entry_price],
            amount: pos[:amount],
            target_price: pos[:target_price],
            entry_time: pos[:time].utc.strftime("%Y-%m-%d %H:%M:%S")
          }
        end
      end
    end
  end

  def significant_positions(positions, current_price)
    return [] unless positions.is_a?(Array)

    positions.select do |pos|
      entry_price = pos[:entry_price] || current_price
      (pos[:amount].to_f * entry_price.to_f) >= MIN_POSITION_VALUE
    end
  end

  def hold_all_signals
    @config.pairs.keys.each_with_object({}) do |pair, acc|
      acc[pair] = { action: "hold", target_price: nil }
    end
  end
end
