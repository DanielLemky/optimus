# Codex Notes

## Bot Architecture & Files
- `run.rb` boots `Optimus`, a scheduler orchestrating services for market data, Grok signals, and KuCoin trades.
- Core services: `MarketDataService`, `SignalService`, `TradeExecutor`, `PositionStore`, `AppConfig`, `BotLogger` (emoji/console output).
- Configuration lives in `config/config.yml` (30s loop, 180 1‑min candles, multi-timeframe context, Grok prompt).
- `liquidate.rb` liquidates all positions back to USDT at session end.

-## Grok Integration
- Three-phase pipeline per pair: (1) market examination (bias/support/resistance using 1h × 120 candles ~5 days), (2) target zone construction, (3) execution advisory (buy/sell/hold + targets/stops off the 1m × 180-candle feed).
- All calls enforce JSON schemas; buy signals now require numeric targets and stops. Payloads include trend/volume context, per-pair target zones, positions, and realized P&L stats (win rate, streaks, recent P&L).
- SignalService enforces ≥0.5% upside and ≥1:4 risk:reward before allowing buys; otherwise signals downgrade to HOLD.
- Improvements backlog calls for fee-aware prompts, realized P&L context, signal hysteresis/cooldowns.

## KuCoin Trading
- Orders reconciled via `get_order` to capture actual fill size/price; balances refreshed post-trade.
- Dust positions (<$0.01 or below `min_size`) are now auto-cleared with one-time logging, so sub-size remnants stop triggering cycle warnings.
- Current trade amount per position: 5 USDT; watch fee drag (0.1% per side).
- Discord integrations: account value snapshots (`notifications.discord_webhook_url`), executed trades (`notifications.discord_trade_webhook_url`), and signal summaries (`notifications.discord_signal_webhook_url`).

## Observed Performance (Sep 26 run)
- Account drifted ~‑0.8 USDT in ~100 min primarily from fees; 150 trades (~75 round trips).
- Microcaps (PEPE, SHIB, etc.) churn fees; default roster now majors/high-liquidity pairs with those microcaps excluded.
- Grok frequently flips buy→sell within minutes; need cooldown/fee-aware targets.

## Backlog Highlights (see improvements.md)
1. Signal hysteresis & per-pair trade frequency guards.
2. Feed Grok realized P&L, streaks, fee thresholds.
3. Curate pair roster (core majors + rotating mid-caps) and drop micros.
4. Enhanced risk controls/monitoring and cumulative P&L reporting.
5. Build test/backtest harness.

## Environment & Access
- KuCoin VIP0 rate limit: 4000 spot requests per 30s; current 30s cadence well under quota.
- Bot relies on `.env` for API keys (KuCoin, Grok).
- Logs: `optimus.log`, `trades.csv`, `account_value.log`, `signals.log`, `positions.log`, `grok_decisions.log`.
