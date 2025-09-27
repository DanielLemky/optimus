require "dotenv/load"
require_relative "lib/app_config"
require_relative "lib/bot_logger"
require_relative "lib/position_store"
require_relative "lib/kucoin_client"
require_relative "lib/services/market_data_service"
require_relative "lib/services/trade_executor"
require_relative "lib/discord_notifier"

config = AppConfig.new
logger = BotLogger.new
position_store = PositionStore.new(path: config.positions_path, logger: logger)
kucoin = KucoinClient.new(logger: logger)
market_data_service = MarketDataService.new(kucoin: kucoin, config: config, logger: logger)
trade_notifier = DiscordNotifier.new(webhook_url: config.discord_trade_webhook_url, logger: logger)
trade_executor = TradeExecutor.new(kucoin: kucoin, config: config, logger: logger, trade_notifier: trade_notifier)

begin
  open_positions = position_store.load(config.pairs.keys)
  logger.positions("Positions loaded for liquidation: #{open_positions.inspect}")

  if open_positions.values.all? { |positions| !positions.any? { |pos| pos[:amount].to_f.positive? } }
    puts "No open positions to liquidate."
    exit 0
  end

  market_data = market_data_service.fetch_all
  balances = trade_executor.account_balances

  if trade_executor.liquidate_all(open_positions, balances: balances, market_data: market_data)
    position_store.save(open_positions)
    logger.positions("Positions after liquidation: #{open_positions.inspect}")
    puts "Submitted sell orders for all tracked positions."
    exit 0
  else
    puts "Failed to submit liquidation orders. Check logs for details."
    exit 1
  end
rescue StandardError => e
  logger.error("Liquidation run failed: #{e.message}") if logger
  puts "Liquidation aborted: #{e.message}"
  exit 1
end
