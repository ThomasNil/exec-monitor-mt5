# ExecMonitor for MT5

A free, open-source MetaTrader 5 Expert Advisor that measures the real execution quality of
**every deal on your account** — not just its own trades — and shows it to you live on a chart:
slippage, execution time, spread at the moment of fill, and terminal-to-broker ping.

It never places, modifies, or manages a single trade. It only watches and measures.

## Why

Brokers rarely publish real execution numbers, and the ones that do publish their own. This EA
measures what actually happened on *your* account: how far your fills moved from your requested
price, how long orders actually took to execute, and what the spread really looked like around
each fill — sourced straight from your terminal's own trade history, not a marketing page.

## What it measures

- **Slippage** — requested price vs. fill price, in points and in account currency. Only computed
  for market orders with a usable requested price (some brokers/EAs send pending-style orders with
  no price context — those are flagged, not guessed at).
- **Execution time** — the time between an order being sent and the deal actually filling, taken
  from the broker server's own timestamps (millisecond resolution).
- **Spread context** — the spread right at the moment of fill, plus a 60-second window before the
  order (average, median, min, max) so you can tell "the market moved fast" apart from "I just got
  a bad fill in a calm market."
- **Ping** — terminal-to-trade-server latency at the time of each fill.
- **History** — a one-time backfill reconstructs slippage and execution time (not ping or spread,
  which aren't recoverable) for your account's past deals, so you don't start from zero.

All of it is logged locally to a SQLite database (`Common\Files\FyrAlgo\exec_monitor.sqlite`) that
you can query yourself, plus a live on-chart panel.

## Privacy

- Your broker login is **never transmitted**. If you opt into sharing data (see below), only
  `sha256(server|login)` is sent — a one-way hash — and the server applies its own additional
  secret pepper on top before storing anything, so the stored value can't be reversed back to your
  account even if the database were compromised.
- Trade `comment` and `magic` number are **never** uploaded, even if upload is enabled — they can
  leak strategy details, so they stay local-only.
- Everything works, and the dashboard is fully functional, even if you never enable uploading.

## Data sharing (optional, opt-out any time)

By default this EA also uploads your (anonymized) execution data to a shared backend at
`api.fyralgo.com`, which aggregates it into public broker execution-quality rankings — the more
accounts reporting, the more useful the comparison is for everyone. This is entirely optional:

- Set `InpUploadEnabled = false` to keep everything local-only.
- Demo and contest accounts are never included in the public rankings even if upload is enabled
  (the backend filters them out; they're accepted so the EA doesn't keep retrying them, but never
  published).

## Installation

1. Copy `Include/FyrAlgo/*` into your terminal's `MQL5/Include/FyrAlgo/` folder, and
   `Experts/ExecMonitor/ExecMonitorEA.mq5` into `MQL5/Experts/ExecMonitor/`.
2. Compile `ExecMonitorEA.mq5` in MetaEditor (F7).
3. If you want data sharing enabled: in MT5, go to **Tools → Options → Expert Advisors** and add
   `https://api.fyralgo.com` under "Allow WebRequest for listed URL". Without this step the EA
   still works fully locally — you'll just see a one-time log message explaining the step.
4. Attach `ExecMonitorEA` to any chart (any symbol — it watches the whole account, not just that
   chart's symbol). It doesn't need to run on the same chart as any other EA.

## Key settings

| Input | Default | What it does |
|---|---|---|
| `InpDashboardMode` | Light | On-chart panel: Off / Light (text) / Standard (planned, not yet built) |
| `InpBackfillHistory` | true | One-time import of past deals on attach |
| `InpBackfillFromDate` | 0 (auto) | How far back to backfill; 0 = 5 years |
| `InpUploadEnabled` | true | Upload to the shared backend (see Data sharing above) |
| `InpBackendUrl` | `https://api.fyralgo.com` | Where data is sent, if upload is enabled |
| `InpUploadIntervalSec` | 45 | Seconds between upload attempts |

Full architecture, database schema, and design rationale: [`Include/FyrAlgo/ExecMonitor.md`](Include/FyrAlgo/ExecMonitor.md).

## License

MIT — see [LICENSE](LICENSE).
