# Refactor Notes

## Completed Architecture Work
- Split `Optimus` orchestration from market data, signal, and trade execution concerns via `MarketDataService`, `SignalService`, `TradeExecutor`, `AppConfig`, and `PositionStore` (see `lib/optimus.rb`, `lib/services/*`).
- Added `KucoinClient#symbol_rule_for` so higher layers no longer reach into `@symbol_rules` internals.
- Rebuilt `GrokClient` to encapsulate prompt construction and eliminate the leaked global helper.
- Centralized configuration access behind `AppConfig`, removing repeated YAML loads and making dependency injection trivial for tests.
- Consolidated per-cycle balance usage by snapshotting once per trading loop (still room to share snapshots with account valuation if needed).
- Replaced the bespoke logger with `BotLogger` (a thin wrapper around Ruby's `Logger`) and routed API diagnostics through it, removing stray `puts` calls.

## Remaining Opportunities
- Extend the balance snapshot so account valuation and position sync reuse the same data to avoid multiple KuCoin requests per cycle.
- Consider extracting a dedicated position-sync service to isolate reconciliation logic from `Optimus`.
