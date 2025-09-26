# Observations & Next Improvements

- Filter or auto-clear dust positions below KuCoin `min_size` (e.g., recurring SOL-USDT mismatches) instead of logging a warning each cycle.
- After market orders, reconcile filled amounts via KuCoin order detail/balance refresh so tracked size matches the exchange and avoids "adjusting" warnings (see PEPE-USDT example).
- When syncing live balances, estimate entry price/time from recent trades or candles so logs don’t show `@ 0.0000` and P&L math stays meaningful.
- Treat Grok `buy` signals without targets as invalid (re-request or downgrade to `hold`) so stored positions always include a profit objective.
- Switch Grok signal ingestion to structured responses (JSON schema) instead of plain-text parsing for reliability.

## Recommended Order
1. ✅ Switch Grok signal ingestion to structured JSON responses for reliable parsing and schema validation.
2. ✅ Treat Grok `buy` signals missing targets as invalid (retry or downgrade to `hold`) so new positions always have objectives.
3. ✅ Reconcile filled amounts immediately after orders by fetching order details/balances to keep tracked sizes accurate.
4. Auto-clear or ignore dust positions below KuCoin `min_size` to eliminate recurring sync warnings.
5. ✅ When syncing balances, backfill entry price/time estimates (from trades or latest candles) so logs and P&L stay meaningful.
