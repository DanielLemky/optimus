# Optimus Trading Bot

Optimus is a KuCoin spot trading loop that outsources directional decisions to xAI's Grok. The bot runs on a fixed cadence, snapshots market data, asks Grok for structured buy/sell guidance, executes the resulting orders, and reconciles positions back to disk. This README summarizes how the system hangs together so you can navigate and extend it confidently.

## High-Level Flow

```
┌────────────┐   fetch candles    ┌────────────────────┐   build payload   ┌───────────────┐   buy/sell orders   ┌────────────┐
│ KuCoin API │ ─────────────────▶ │ MarketDataService  │ ─────────────────▶ │ GrokClient    │ ───────────────────▶ │ KuCoin API │
└────────────┘                    └────────────────────┘                    └───────────────┘                      └────────────┘
       ▲                                   │                                         │                                   │
       │  balances/orders                  │ enrich with positions                   │ JSON signals                     │ order fills
       │                                   ▼                                         ▼                                   ▼
┌────────────┐   reconcile/ persist   ┌────────────────────┐   send signals   ┌────────────────────┐   update state   ┌────────────┐
│ KuCoin API │ ◀────────────────────── │ TradeExecutor      │ ◀─────────────── │ Optimus Orchestrator│ ───────────────▶ │ PositionStore│
└────────────┘                        └────────────────────┘                  └────────────────────┘                  └────────────┘
```

1. `Optimus` scheduler drives the loop every `trade_settings.frequency` seconds.
2. `MarketDataService` pulls fresh candles (primary + context intervals) per configured pair.
3. `SignalService` adds open-position context and asks `GrokClient` for JSON-formatted signals.
4. `TradeExecutor` places KuCoin orders, reconciles fills, refreshes balances, and mutates in-memory positions.
5. `Optimus` persists positions, syncs against live balances, and logs account value snapshots.

## Core Components

- `run.rb` — entrypoint; loads `.env`, instantiates `Optimus`, and starts the scheduler.
- `lib/optimus.rb` — orchestrator managing the cadence, market-data fetch, signal fetch, trade execution, syncing, and logging.
- `lib/services/market_data_service.rb` — candle retrieval + trend/volatility analytics with optional higher-timeframe snapshots.
- `lib/services/signal_service.rb` — prepares Grok payloads (market stats + significant open positions + realized P&L stats) and normalizes responses.
- `lib/grok_client.rb` — Grok API wrapper enforcing JSON-schema responses, handling missing targets, and logging decisions.
- `lib/services/trade_executor.rb` — KuCoin trading CRUD: balance reads, buy/sell execution, liquidation, order-detail reconciliation.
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
- `trade_settings` — loop frequency, candle counts, and context intervals used for both market data and Grok prompt metadata.
- `grok_settings.prompt` — template interpolated with market stats before each API call. Includes the JSON schema instructions.

Positions persist to `positions.json` (path overridden via `positions_path` if needed). The bot expects KuCoin/Grok credentials in the environment (`KUCOIN_API_KEY`, `KUCOIN_API_SECRET`, `KUCOIN_API_PASSPHRASE`, `GROK_API_KEY`). Use `.env` for local runs.

## Trading Loop Lifecycle

1. **Warmup**: constructor loads `positions.json`, syncs with KuCoin balances (clearing dust below $0.01/min_size), and writes a fresh snapshot.
2. **Heartbeat** (`analyze_all_pairs`):
   - Pull market snapshots, fold in realized performance stats, and build the Grok request payload.
   - Call Grok for signals; fallback to HOLDs if the response is malformed or missing targets.
   - Check USDT balance; skip trading if below `trade_amount_usdt`.
   - Execute buys (max 3 per pair) and sells based on signals, reloading balances after each order.
   - Persist new positions, resync with KuCoin, and log account value + cycle summary.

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
