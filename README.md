# Optimus Trading Bot

Optimus is a KuCoin spot trading loop that outsources directional decisions to xAI's Grok. The bot runs on a fixed cadence, snapshots market data, asks Grok for structured buy/sell guidance, executes the resulting orders, and reconciles positions back to disk. This README summarizes how the system hangs together so you can navigate and extend it confidently.

## High-Level Flow

```
┌────────────┐   fetch candles    ┌────────────────────┐   market exam     ┌───────────────┐
│ KuCoin API │ ─────────────────▶ │ MarketDataService  │ ────────────────▶ │ GrokClient    │
└────────────┘                    └────────────────────┘                    └───────────────┘
       ▲                                   │                                    │
       │                                   │   target zone request               │ target zones
       │                                   ▼                                    ▼
┌────────────┐   buy/sell orders   ┌────────────────────┐   trade signals   ┌───────────────┐
│ KuCoin API │ ◀────────────────── │ TradeExecutor      │ ◀─────────────── │ GrokClient    │
└────────────┘                    └────────────────────┘                    └───────────────┘
       ▲                                   │                                    │
       │  balances/orders                  │ persist/update positions           │
       │                                   ▼                                    ▼
┌────────────┐                        ┌────────────────────┐                ┌────────────┐
│ KuCoin API │ ◀────────────────────── │ Optimus Orchestrator│ ─────────────▶│ PositionStore│
└────────────┘                        └────────────────────┘                └────────────┘
```

1. On boot, `SignalService` performs a one-time market examination per pair (expanded lookback) via Grok.
2. Grok returns support/resistance context which seeds per-pair target zones.
3. Each loop the bot refreshes target zones, then requests trade signals (buy/sell/hold + targets) using the latest price, target zones, positions, and performance stats.
4. `TradeExecutor` places KuCoin orders, reconciles fills, refreshes balances, and mutates in-memory positions.
5. `Optimus` persists positions, syncs against live balances, and logs account value snapshots.

## Core Components

- `run.rb` — entrypoint; loads `.env`, instantiates `Optimus`, and starts the scheduler.
- `lib/optimus.rb` — orchestrator managing the cadence, market-data fetch, signal fetch, trade execution, syncing, and logging.
- `lib/services/market_data_service.rb` — candle retrieval + trend/volatility analytics with optional higher-timeframe snapshots.
- `lib/services/signal_service.rb` — orchestrates the three Grok phases (market exam, target zones, execution signals) using market stats, position context, and realized P&L metrics.
- `lib/grok_client.rb` — Grok API wrapper enforcing JSON-schema responses, handling missing targets, and logging decisions.
- `lib/services/trade_executor.rb` — KuCoin trading CRUD: balance reads, buy/sell execution, liquidation, order-detail reconciliation, Discord trade alerts.
- `lib/discord_notifier.rb` — lightweight Discord webhook helper for streaming balance snapshots and trade alerts.
- `lib/position_store.rb` — JSON-backed persistence for open positions (`positions.json`).
- `lib/kucoin_client.rb` — KuCoin REST wrapper (candles, balances, orders, symbol rules) with request signing.
- `lib/app_config.rb` — typed accessors for `config/config.yml` (pairs, trade sizing, prompt, positions path).
- `lib/bot_logger.rb` — console + file logging with dedicated streams (`optimus.log`, `trades.csv`, `positions.log`, etc.).
- `liquidate.rb` — one-shot script that loads persisted positions, market data, and force sells everything via `TradeExecutor`.

## Configuration (`config/config.yml`)

Key sections:

- `trade_amount_usdt` — per-trade notional (currently 5 USDT).
- `pairs` — roster of tradable symbols (hash keys; commented entries stay out of the loop).
- `risk` — static profit/stop targets used downstream when composing prompts/results.
- `trade_settings` — loop frequency, candle counts, and context intervals used for the primary 1-minute scalping feed (currently 180 minutes ≈ 3 hours).
- `market_exam_settings` — higher-timeframe interval/candle count used once at session start to anchor support/resistance (currently 1-hour × 120 candles ≈ 5 days).
- `notifications.discord_webhook_url` — optional Discord webhook for account value updates (blank to disable).
- `notifications.discord_trade_webhook_url` — optional Discord webhook for executed trade alerts.
- `notifications.discord_signal_webhook_url` — optional Discord webhook for signal summaries/explanations.
- `notifications.discord_alert_webhook_url` — optional Discord webhook for Grok credit/alert messages.
- `grok_settings.prompt` — template interpolated with market stats before each API call. Includes the JSON schema instructions.

Positions persist to `positions.json` (path overridden via `positions_path` if needed). The bot expects KuCoin/Grok credentials in the environment (`KUCOIN_API_KEY`, `KUCOIN_API_SECRET`, `KUCOIN_API_PASSPHRASE`, `GROK_API_KEY`). Use `.env` for local runs.

## Trading Loop Lifecycle

1. **Warmup**: constructor loads `positions.json`, syncs with KuCoin balances (clearing dust below $0.01/min_size), and writes a fresh snapshot.
2. **Market Examination**: immediately after sync, each pair is examined by Grok (one API call per pair) across intraday and multi-hour context to capture bias/support/resistance.
3. **Target Zone Construction**: Grok consumes the exam output plus fresh candles to return structured support/resistance “zones” per pair.
4. **Heartbeat** (`analyze_all_pairs`):
   - Pull market snapshots and refresh target zones.
   - Build per-pair payloads with current price, zones, positions, and realized P&L streaks; Grok replies with buy/sell/hold + targets/stops.
   - Check USDT balance; skip trading if below `trade_amount_usdt`.
   - Execute buys (max 3 per pair) and sells based on signals, enforcing ≥0.5% upside and ≥1:4 risk:reward for new positions, reloading balances after each order.
   - Persist new positions, resync with KuCoin, log account value (and mirror to Discord if configured).

3. **Reconciliation**: `sync_positions_with_kucoin` inspects live balances, refreshes entry price/timestamps from latest candles, and reconciles drift or dust each cycle.
4. **Logging**: `BotLogger` mirrors key events to console and files (`optimus.log`, `trades.csv`, `signals.log`, `positions.log`, `account_value.log`, `grok_decisions.log`).

## Liquidation Workflow

Run `ruby liquidate.rb` to flatten the book:

1. Reload persisted positions and balances.
2. Fetch current prices (for P&L context) and submit market sells for every tracked asset.
3. Save the emptied position set back to disk.

Use this before disabling pairs or shutting the bot down to guarantee the live account matches disk state.

## Extending or Modifying

- **Add/remove pairs**: edit `config/config.yml` and wipe `positions.json` entries for retired symbols.
- **Adjust sizing/loop speed**: modify `trade_amount_usdt` or `trade_settings.frequency`; ensure KuCoin rate limits remain safe.
- **Prompt tweaks**: evolve `grok_settings.prompt` to incorporate extra metrics (realized P&L, fee context, cooldown hints). GrokClient already enforces the JSON schema.
- **Strategy experiments**: hook additional analytics into `MarketDataService` or enrich the Grok payload; tests/backtests are still a TODO per `improvements.md`.

## Operational Notes

- The bot assumes a single-threaded scheduler; long API pauses can stretch the loop.
- KuCoin symbol rules are cached at startup via `fetch_symbol_rules`; failures fall back to permissive defaults.
- `TradeExecutor` reconciles order fills via `get_order`, but still logs/continues if details are missing (risk of stale position size).
- `positions.json` is Git-ignored; keep an eye on it after manual liquidations to avoid reloading stale microcap entries.
- Dust handling: sub-$0.01 holdings or sub-`min_size` amounts are cleared during sync, with one-time notifications.

## Dependencies

- Ruby 3.x (expected)
- Gems: `httparty`, `rufus-scheduler`, `dotenv`, `debug`, `rubocop`
- External services: KuCoin Spot REST API, xAI Grok `chat/completions`

Install dependencies with `bundle install`, then run the bot via `ruby run.rb` once credentials and config are in place.

---

For open work items and strategy improvements, see `improvements.md` and `codex.md`.
