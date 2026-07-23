# ExecMonitor — measuring real execution quality per deal

`Include/FyrAlgo/ExecMonitor.mqh` turns any chart into an execution-quality monitor: for every deal that lands on the account — placed by this EA, another EA, or manually — it records slippage, execution time, spread at the moment of fill, spread context around the fill, and terminal-to-server ping. Measurements are logged locally to SQLite and, if sharing is enabled, uploaded in anonymised batches to the public broker index backend (`ExecMonitorUpload.mqh`).

## Storage location

`Common\Files\FyrAlgo\exec_monitor.sqlite`, table `executions` — same Common-folder convention as `tester_runs.sqlite` (see [[TesterExport]]), so every terminal instance on the machine accumulates into one file. Unlike `TesterExport`, there is no multi-agent race to avoid here (this runs on a live/demo chart, one writer), so each event is inserted directly and immediately — no frame batching.

## Reference EA

`Experts/ExecMonitor/ExecMonitorEA.mq5` is a thin shell: it places no trades, manages no positions, and can run on its own dedicated chart without interfering with any other EA on the account. It wires `ExecMonitor.mqh` (tracking/persistence) to the dashboards (`ExecMonitorPanel.mqh` / `ExecMonitorStandard.mqh`), per-EA PnL (`ExecMonitorPnL.mqh`) and the upload queue (`ExecMonitorUpload.mqh`).

## Why every deal, not just this EA's

`ORDER_PRICE_OPEN` (the price requested when the order was created) and `ORDER_TIME_SETUP_MSC` / `DEAL_TIME_MSC` are recorded by the terminal for every order regardless of who placed it. That means slippage and execution time can be computed the same way for EA trades, other EAs' trades, and manual clicks — there's no need to distinguish "our own" orders from anyone else's, which is what makes whole-account monitoring possible from one chart.

## Resolution caveat — read before interpreting numbers

- The EA's own chart symbol (`_Symbol`) gets true tick-by-tick sampling via `OnTick()`.
- Every other symbol being tracked (because it has recent trade activity) is sampled by **polling** `SymbolInfoTick()` on a millisecond timer (`InpPollIntervalMs`, default 100 ms). This is a downsampled approximation of the real tick stream, not a live feed — good enough for spread-context aggregates, not a substitute for running the EA on that symbol's own chart if you need true resolution there.
- A symbol's first trade of the session may have little or no pre-trade tick context if it just became active (cold start). Subsequent trades on the same symbol will have proper context since the symbol stays tracked while active.

## Symbol tracking model

Only symbols with recent trade activity are tracked (not the whole Market Watch) — a small ring buffer of ticks per symbol, capped at `InpMaxActiveSymbols` (LRU eviction beyond that), dropped after `InpActiveSymbolIdleMin` minutes of inactivity. A symbol starts being tracked at `TRADE_TRANSACTION_ORDER_ADD` (as early as possible) so pending orders that later fill still have tick context by the time they do.

## What gets stored per event

Two granularities, both attached to the same row so there's one event type instead of a separate tick stream:

- **60-second aggregate** (`spread_avg_60s_points`, `spread_min_60s_points`, `spread_max_60s_points`, `tick_count_60s`) — was the spread normal in the minute before this fill?
- **Tick tail** (`tail_ticks_json`, a compact `[[msc,bid,ask],...]` array) — the actual ticks from `InpTailLookbackMs` before the order was set up through the fill, capped at `InpTailMaxPoints`. This is what distinguishes "price moved against you during a fast market" from "the market stood still and you still got a bad fill."

Raw tick data itself is never persisted beyond this per-event tail — the continuous ring buffers only ever live in memory.

## Integration checklist (per EA that wants to embed monitoring)

```mql5
#include <FyrAlgo\ExecMonitor.mqh>

int OnInit()
  {
   EventSetMillisecondTimer(InpPollIntervalMs);
   EM_Init(tick_buffer_size, max_active_symbols, idle_minutes, tail_lookback_ms, tail_max_points, persist_sqlite);
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason) { EventKillTimer(); EM_Deinit(); }
void OnTick()                   { EM_OnTick(); }
void OnTimer()                  { EM_OnTimer(); }

void OnTradeTransaction(const MqlTradeTransaction &trans, const MqlTradeRequest &request, const MqlTradeResult &result)
  {
   EM_OnTradeTransaction(trans);
  }
```

See `Experts/ExecMonitor/ExecMonitorEA.mq5` for a complete reference implementation, including the Light dashboard wiring via `ExecMonitorPanel.mqh`.

## Schema: table `executions`

**Identity/metadata** — `id`, `event_time`, `account_login`, `broker`, `server`, `currency`, `account_type`, `symbol`, `deal_ticket`, `order_ticket`, `position_id`, `deal_type` (BUY/SELL), `entry_type` (`ENUM_DEAL_ENTRY`), `volume`, `magic`, `comment`. `symbol` is stored **raw** as the broker names it — the same instrument appears under different names across brokers (`XAUUSD`, `XAUUSD-ECN`, `XAUUSDm`; `NAS100`, `USTECH`); normalization to a canonical instrument is a backend concern, so the client never mangles the name. `currency` (`ACCOUNT_CURRENCY`) is needed to interpret `slippage_money`, which is otherwise ambiguous — cent accounts report money in cents. `account_type` is `REAL`/`DEMO`/`CONTEST`/`UNKNOWN` from `ACCOUNT_TRADE_MODE`; **only `REAL` should ever be uploaded to the central backend** — demo/contest fills are not representative. Everything is still logged locally regardless (a demo user testing an EA still gets their panel); the demo filter is applied at the upload boundary, with the server rejecting non-`REAL` as a second line of defense.

**Execution quality** — `requested_price` (from `ORDER_PRICE_OPEN`), `fill_price` (`DEAL_PRICE`), `slippage_points`, `slippage_money` (price difference converted via `SYMBOL_TRADE_TICK_SIZE`/`SYMBOL_TRADE_TICK_VALUE` × volume — a point-in-time approximation, not exact for instruments where tick value varies with price), `order_data_ok` (false when the originating order couldn't be read, in which case slippage/execution-time fields are meaningless zeros, not real measurements), `order_type` (`ENUM_ORDER_TYPE` of the originating order), `exec_metrics_valid`, `setup_time_msc`, `deal_time_msc`, `execution_ms`, `ping_us` (`TERMINAL_PING_LAST`).

Execution time and slippage are only meaningful for **market orders** (`ORDER_TYPE_BUY`/`ORDER_TYPE_SELL`). For pending orders (limit/stop) `ORDER_TIME_SETUP_MSC` is when the order was *placed*, not when it started filling, so `setup_time_msc` → `deal_time_msc` measures resting time, not fill latency; and `ORDER_PRICE_OPEN` is the pending trigger level, not a requested market price. These rows still store `execution_ms`/`slippage_points`/`slippage_money` for completeness, but `exec_metrics_valid` is `0`, and such rows are excluded from the running averages (`EM_GetAggregateStats`) and should be excluded from any backend aggregation too.

`slippage_valid` is a **separate** flag from `exec_metrics_valid`, because slippage and execution time fail independently. `ORDER_PRICE_OPEN` is `0` for some market orders (it depends on how the sending EA constructed the order), and computing `fill / point` against a `0` requested price yields garbage (millions of points). So slippage is only computed — and `slippage_valid` set to `1` — when the order is a market order **and** `requested_price > 0`. Execution time is unaffected by a missing requested price, so `exec_metrics_valid` can be `1` while `slippage_valid` is `0` on the same row. Average slippage is taken only over `slippage_valid = 1` rows; average execution time only over `exec_metrics_valid = 1`. This was found on real backfill data where ~half the account's market orders had `ORDER_PRICE_OPEN = 0`.

**Spread context** — `spread_at_fill_points`, `spread_avg_60s_points`, `spread_median_60s_points`, `spread_min_60s_points`, `spread_max_60s_points`, `tick_count_60s`, `tail_ticks_json`. The 60-second window is referenced at the order's **setup time**, not the fill time — it describes the spread baseline *before* the order, uncontaminated by the execution itself.

**Source flag** — `backfilled` (INTEGER, default 0): `1` for rows reconstructed from history by the backfill import (see below), `0` for rows captured live. Backfilled rows carry real `execution_ms`/`slippage_*`/`order_type` but have **no** ping or spread context — `ping_us = -1` and all `spread_*` fields are `0` placeholders, not measurements. Filter on `backfilled = 0` when you need the full data class, and treat backfilled rows as a thinner "slippage + execution time only" set.

**Upload queue** — `uploaded` (INTEGER, default 0): the durable send queue. `ExecMonitorUpload.mqh` batches rows where `uploaded = 0`, POSTs them, and only marks them `1` on a confirmed `200` — so a failed or blocked upload never loses data, it just leaves the row queued for the next attempt. The queue survives restarts because it lives in SQLite rather than memory.

## History backfill

`EM_BackfillHistory(datetime from_date)` does a one-shot import of the account's past deals, reconstructing the metrics that survive in history — execution time (`ORDER_TIME_SETUP_MSC` → `DEAL_TIME_MSC`), slippage (`ORDER_PRICE_OPEN` vs `DEAL_PRICE`), and order type — for every market/pending deal since `from_date`. It cannot recover ping or the live tick-based spread context, so those are stored as placeholders and the row is flagged `backfilled = 1`.

In the reference EA it is driven by the `InpBackfillFromDate` input (a datetime; `0` = off). Set a date, attach the EA once to run the import, then set it back to `0` — re-running is harmless (idempotent) but re-scans the whole history each launch. The import runs inside a single transaction and is skipped in the Strategy Tester. It does **not** update the live session aggregates or the panel; those remain live-only.

Because of the `UNIQUE(account_login, deal_ticket)` constraint plus `INSERT OR IGNORE`, backfill and live capture are safe to mix in any order: a deal already logged live is never duplicated by a later backfill, and vice versa. Older databases created before the `backfilled` column are migrated automatically on open (`ALTER TABLE ... ADD COLUMN`).

## On-chart dashboards

Three companion modules, selected by `InpDashboardMode` (Off / Light / Standard):

- `ExecMonitorPanel.mqh` — the **Light** panel: a few `OBJ_LABEL` lines, cheap, redrawn each timer tick.
- `ExecMonitorStandard.mqh` — the **Standard** panel: a `CCanvas` bitmap (324×378) with two tabs (Execution / PnL), a clickable symbol/EA list, and a drill-down detail view. Fixed dark theme (a HUD on a dark chart, not a themeable document). Redraws only on the timer tick and on clicks (`CHARTEVENT_CLICK`, mapped to the panel's screen rectangle), never per market tick. Per-symbol aggregation is computed from a **recent-events ring** in `ExecMonitor.mqh` (`EM_RECENT_MAX = 256`, exposed via `EM_RecentCount`/`EM_GetRecentEvent`) that holds only **live** events — backfill goes straight to SQLite and never enters the ring, so the dashboard reflects live session activity. The Total overview instead uses the session-wide `EM_GetAggregateStats`, so a symbol drill-down (rolling last-256 window) and Total (whole session) can differ slightly by design.
- `ExecMonitorUpload.mqh` — the upload queue, and the **sharing status** both panels display (`EM_Upload_GetStatus` / `EM_Upload_StatusText`). Because a missing WebRequest whitelist otherwise fails completely silently — the local queue just grows — the panels show the state (`Sharing on · N queued`, `BLOCKED · whitelist URL · N queued`, `Sharing off`) with the pending-queue depth, so the cost of an un-whitelisted setup is visible rather than invisible. A one-time dialog on first install discloses that sharing is on by default, states that the broker login and P&L are never sent, and carries the whitelist instruction; it is persisted in `client_config` so it appears once per installation, not on every restart.
- `ExecMonitorPnL.mqh` — feeds the Standard panel's **PnL** tab: net PnL (profit + swap + commission) per magic number, today-scoped (seeded from history on attach, then accumulated live). **Deliberately local-only** — a separate structure from the execution pipeline, with no code path that uploads it, since per-strategy PnL is more sensitive than the anonymized execution metrics.

## Slippage sign convention

Positive = worse than requested (unfavorable to the trader): for a BUY, filling above the requested price; for a SELL, filling below it. Negative = price improvement.

## Known caveats

- No backfill: the EA only logs deals that occur after it's attached, not trade history from before it was launched.
- Tick-tail resolution for non-chart symbols is timer-polled, not a true feed — see the resolution caveat above.
- `slippage_money` uses the current `SYMBOL_TRADE_TICK_VALUE`, which can drift slightly from the value at the exact moment of the historical fill for instruments with price-dependent tick value (e.g. some CFDs).
- SQLite writes are skipped entirely inside the Strategy Tester (`MQL_TESTER`) even if `InpPersistToSqlite` is true, so backtesting/visual debugging never pollutes the shared live database. In-memory aggregates and the panel still update normally in the tester.
- The table has a `UNIQUE(account_login, deal_ticket)` constraint and inserts use `INSERT OR IGNORE`, so the same deal is never logged twice even if more than one program (e.g. this EA plus another EA embedding the same library) observes it on the same account.
