class TradeExecutor
  def initialize(kucoin:, config:, logger: nil)
    @kucoin = kucoin
    @config = config
    @logger = logger
  end

  def account_balances
    @kucoin.get_account_balances("trade")
  end

  def usdt_balance_from(balances)
    usdt_account = balances.find { |acc| acc[:currency] == "USDT" }
    usdt_account ? usdt_account[:available].to_f : 0.0
  end

  def execute(signals, market_data, open_positions, balances: nil)
    balances ||= account_balances
    updated = false

    @config.pairs.keys.each do |pair|
      pair_key = pair.to_s
      open_positions[pair_key] ||= []
      signal_info = signals[pair] || { action: "hold", target_price: nil }
      info = market_data[pair] || {}
      current_price = info[:current_price].to_f

      if execute_buy(pair, signal_info, current_price, open_positions)
        balances = account_balances
        updated = true
      end

      if execute_sell(pair, signal_info, current_price, open_positions, balances)
        balances = account_balances
        updated = true
      end
    end

    updated
  end

  def liquidate_all(open_positions, balances: nil, market_data: nil)
    balances ||= account_balances
    updated = false

    @config.pairs.keys.each do |pair|
      pair_key = pair.to_s
      positions = open_positions[pair_key]
      next unless positions.is_a?(Array) && positions.any? { |pos| pos[:amount].to_f.positive? }

      current_price = market_data&.dig(pair, :current_price)
      sold = sell_positions(pair, open_positions, balances, current_price: current_price, reason: "liquidation")
      if sold
        updated = true
        balances = account_balances
      end
    end

    updated
  end

  private

  def execute_buy(pair, signal_info, current_price, open_positions)
    return false unless should_buy?(signal_info, open_positions[pair.to_s])
    if current_price <= 0
      @logger&.warning("Cannot place buy order for #{pair} without a valid price")
      return false
    end

    usdt_amount = @config.trade_amount_usdt
    @logger&.info("Attempting to buy #{pair} for #{usdt_amount} USDT")

    begin
      response = @kucoin.place_order(pair, "buy", nil, usdt_amount)
      if response.success? && response.parsed_response["code"] == "200000"
        order_id = response.parsed_response["data"]["orderId"]
        estimated_amount = current_price.positive? ? (usdt_amount / current_price).round(8) : 0.0
        target_price = extract_target_price(signal_info)
        unless target_price
          @logger&.warning("No target price supplied for #{pair} buy signal; storing position without explicit target")
        end
        position = build_position_from_order(pair, order_id, current_price, target_price, estimated_amount)
        open_positions[pair.to_s] << position
        log_target = target_price ? " target=#{target_price}" : ""
        @logger&.info(
          "Buy order placed successfully for #{pair}: Order ID #{order_id}, Amount #{format('%.8f', position[:amount])} at #{format('%.6f', position[:entry_price])} (~#{usdt_amount} USDT)#{log_target}"
        )
        @logger&.trade(
          "BOUGHT -- #{position[:amount]} #{pair} at #{position[:entry_price]} (~#{usdt_amount} USDT)#{log_target}"
        )
        true
      else
        error_msg = response.parsed_response ? "#{response.parsed_response['code']} - #{response.parsed_response['msg']}" : "No response"
        @logger&.error("Failed to place buy order for #{pair}: #{error_msg}")
        false
      end
    rescue StandardError => e
      @logger&.error("Failed to place buy order for #{pair}: #{e.message}")
      false
    end
  end

  def execute_sell(pair, signal_info, current_price, open_positions, balances)
    return false unless should_sell?(signal_info, open_positions[pair.to_s])

    sell_positions(pair, open_positions, balances, current_price: current_price, reason: "signal")
  end

  def should_buy?(signal_info, positions)
    signal_info[:action] == "buy" && Array(positions).length < 3
  end

  def should_sell?(signal_info, positions)
    return false unless signal_info[:action] == "sell"

    positions.is_a?(Array) && positions.any? && positions.sum { |pos| pos[:amount] } > 0
  end

  def base_currency(pair)
    pair.split("-").first
  end

  def balance_for_asset(balances, currency)
    asset = balances.find { |acc| acc[:currency] == currency }
    asset ? asset[:available].to_f : 0.0
  end

  def calculate_pnl(current_price, position)
    entry_price = position[:entry_price] || current_price
    ((current_price - entry_price) * position[:amount]).round(6)
  end

  def extract_target_price(signal_info)
    target = signal_info[:target_price]
    return nil unless target && target.positive?

    target
  end

  def build_position_from_order(pair, order_id, fallback_price, target_price, estimated_amount)
    details = fetch_order_details(order_id)
    if details && details[:size].to_f.positive?
      amount = details[:size].to_f
      entry_price = derive_price(details, fallback_price)
      timestamp = details[:filled_at] ? Time.at(details[:filled_at] / 1000.0) : Time.now
      {
        entry_price: entry_price,
        amount: amount,
        target_price: target_price,
        time: timestamp
      }
    else
      @logger&.warning("Unable to reconcile filled amount for #{pair} order #{order_id}; using estimate")
      {
        entry_price: fallback_price,
        amount: estimated_amount,
        target_price: target_price,
        time: Time.now
      }
    end
  end

  def fetch_order_details(order_id)
    order = @kucoin.get_order(order_id)
    return nil unless order

    {
      size: order["dealSize"]&.to_f,
      funds: order["dealFunds"]&.to_f,
      price: order["dealPrice"]&.to_f,
      filled_at: order["updatedAt"] || order["createdAt"]
    }
  end

  def derive_price(details, fallback_price)
    price = details[:price].to_f
    return price if price.positive?

    funds = details[:funds].to_f
    size = details[:size].to_f
    if funds.positive? && size.positive?
      funds / size
    else
      fallback_price
    end
  end

  def sell_positions(pair, open_positions, balances, current_price:, reason:)
    pair_str = pair.to_s
    positions = open_positions[pair_str]
    unless positions.is_a?(Array) && positions.any?
      @logger&.warning("No tracked positions for #{pair_str} during #{reason} sell attempt")
      return false
    end

    total_amount = positions.sum { |pos| pos[:amount].to_f }
    actual_balance = balance_for_asset(balances, base_currency(pair_str))
    rules = @kucoin.symbol_rule_for(pair)
    min_size = rules["min_size"]

    @logger&.info("Selling #{pair} (reason=#{reason}): Optimus amount=#{total_amount}, KuCoin balance=#{actual_balance}, min_size=#{min_size}")

    if total_amount > actual_balance
      @logger&.warning("Sell amount exceeds balance for #{pair}: #{total_amount} > #{actual_balance} - Adjusting to #{actual_balance}")
      total_amount = actual_balance
    end

    if total_amount <= 0
      @logger&.warning("No positive amount to sell for #{pair} - Clearing tracked position")
      open_positions[pair_str].clear
      return true
    end

    if total_amount < min_size
      @logger&.warning("Amount below minimum trade size for #{pair}: #{total_amount} < #{min_size} - Clearing position")
      open_positions[pair_str].clear
      return true
    end

    sell_price = current_price.to_f
    if sell_price <= 0
      sell_price = fetch_current_price(pair)
      if sell_price <= 0
        @logger&.warning("Unable to determine current price for #{pair}; proceeding with sell without P&L estimate")
      end
    end

    begin
      response = @kucoin.place_order(pair, "sell", total_amount)
      if response.success? && response.parsed_response["code"] == "200000"
        order_id = response.parsed_response["data"]["orderId"]
        order_details = fetch_order_details(order_id)
        if order_details && order_details[:size].to_f.positive?
          filled_amount = order_details[:size].to_f
          sell_price = derive_price(order_details, sell_price)
          if (filled_amount - total_amount).abs > 1e-12
            @logger&.warning("#{pair} #{reason} sell filled #{filled_amount}, requested #{total_amount}")
          end
          total_amount = filled_amount
        end
        total_pnl = positions.sum { |pos| calculate_pnl(sell_price, pos) }
        @logger&.info("Sell order placed successfully for #{pair} (#{reason}): Order ID #{order_id}, Amount #{total_amount} at #{sell_price}")
        @logger&.trade("SOLD -- #{total_amount} #{pair} at #{sell_price} -- P&L: #{total_pnl} (#{reason})")
        open_positions[pair_str].clear
        true
      else
        error_msg = response.parsed_response ? "#{response.parsed_response['code']} - #{response.parsed_response['msg']}" : "No response"
        @logger&.error("Failed to place sell order for #{pair} (#{reason}): #{error_msg}")
        false
      end
    rescue StandardError => e
      @logger&.error("Failed to place sell order for #{pair} (#{reason}): #{e.message}")
      false
    end
  end

  def fetch_current_price(pair)
    trade_settings = @config.trade_settings
    interval = trade_settings["candle_interval"]
    candles = @kucoin.get_candles(pair, interval, 1)
    candles&.first&.dig(:close)&.to_f || 0.0
  rescue StandardError => e
    @logger&.warning("Unable to fetch current price for #{pair}: #{e.message}")
    0.0
  end
end
