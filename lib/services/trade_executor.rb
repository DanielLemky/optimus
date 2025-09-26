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
      signal = signals[pair]
      info = market_data[pair] || {}
      current_price = info[:current_price].to_f

      updated |= execute_buy(pair, signal, current_price, open_positions)
      updated |= execute_sell(pair, signal, current_price, open_positions, balances)
    end

    updated
  end

  private

  def execute_buy(pair, signal, current_price, open_positions)
    return false unless should_buy?(signal, open_positions[pair.to_s])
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
        estimated_amount = (usdt_amount / current_price).round(8)
        open_positions[pair.to_s] << { entry_price: current_price, amount: estimated_amount, time: Time.now }
        @logger&.info("Buy order placed successfully for #{pair}: Order ID #{order_id}, Estimated Amount #{estimated_amount} at #{current_price} (~#{usdt_amount} USDT)")
        @logger&.trade("BOUGHT -- #{estimated_amount} #{pair} at #{current_price} (~#{usdt_amount} USDT)")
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

  def execute_sell(pair, signal, current_price, open_positions, balances)
    return false unless should_sell?(signal, open_positions[pair.to_s])

    pair_str = pair.to_s
    total_amount = open_positions[pair_str].sum { |pos| pos[:amount] }
    actual_balance = balance_for_asset(balances, base_currency(pair_str))
    rules = @kucoin.symbol_rule_for(pair)
    min_size = rules["min_size"]

    @logger&.info("Selling #{pair}: Optimus amount=#{total_amount}, KuCoin balance=#{actual_balance}, min_size=#{min_size}")

    if total_amount > actual_balance
      @logger&.warning("Sell amount exceeds balance for #{pair}: #{total_amount} > #{actual_balance} - Adjusting to #{actual_balance}")
      total_amount = actual_balance
    end

    if total_amount <= 0
      @logger&.warning("No positive amount to sell for #{pair} - Skipping")
      return false
    end

    if total_amount < min_size
      @logger&.warning("Amount below minimum trade size for #{pair}: #{total_amount} < #{min_size} - Clearing position")
      open_positions[pair_str].clear
      return true
    end

    begin
      response = @kucoin.place_order(pair, "sell", total_amount)
      if response.success? && response.parsed_response["code"] == "200000"
        order_id = response.parsed_response["data"]["orderId"]
        total_pnl = open_positions[pair_str].sum { |pos| calculate_pnl(current_price, pos) }
        @logger&.info("Sell order placed successfully for #{pair}: Order ID #{order_id}, Amount #{total_amount} at #{current_price}")
        @logger&.trade("SOLD -- #{total_amount} #{pair} at #{current_price} -- P&L: #{total_pnl}")
        open_positions[pair_str].clear
        true
      else
        error_msg = response.parsed_response ? "#{response.parsed_response['code']} - #{response.parsed_response['msg']}" : "No response"
        @logger&.error("Failed to place sell order for #{pair}: #{error_msg}")
        false
      end
    rescue StandardError => e
      @logger&.error("Failed to place sell order for #{pair}: #{e.message}")
      false
    end
  end

  def should_buy?(signal, positions)
    signal == "buy" && Array(positions).length < 3
  end

  def should_sell?(signal, positions)
    return false unless signal == "sell"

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
end
