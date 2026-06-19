# Architecture

## Flow

```
Schedule ─▶ Binance 24h ─▶ Binance 1h ─▶ Code ─▶ LLM enrich ─▶ Merge + flatten ─▶ Sheets append ─▶ Looker
(cron 1h)   24h ticker     1h Δticker    shape   (env)         join + timestamp    (serviceAccount)   reads
```

Data flows as an array of `{ json: {...} }` items. n8n runs each node once per item, so
no explicit loops are needed. The two Binance calls are joined in the shape step by `symbol`.

## Nodes

### 1. Every hour — Schedule Trigger
Cron `0 * * * *`. Swap for a Manual Trigger while developing.

### 2. Binance 24h — HTTP Request
```
GET https://api.binance.com/api/v3/ticker/24hr?symbols=["BTCUSDT","ETHUSDT","SOLUSDT"]
```
Public, no auth. Returns one array of ticker objects (`lastPrice`, `priceChangePercent`,
`highPrice`, `lowPrice`, `quoteVolume`, …).

### 3. Binance 1h — HTTP Request (`executeOnce`)
```
GET https://api.binance.com/api/v3/ticker?symbols=["BTCUSDT","ETHUSDT","SOLUSDT"]&windowSize=1h
```
The rolling-window ticker. Each object's `priceChange` is the **last-hour price move** →
`hourlyDelta`. `executeOnce` because the symbols are fixed (one call, not one per item).

### 4. Code — shape raw
Maps the 24h ticker objects to clean numeric rows (one item per coin) and joins each
coin's `hourlyDelta` from **Binance 1h** by `symbol` (`$items("Binance 24h")` +
`priceChange` from the 1h call). `hourlyDelta` is what feeds the dashboard waterfall.

### 5. LLM enrich — HTTP Request (provider-agnostic)
```
POST {{ $env.LLM_BASE_URL }}/chat/completions
Auth: Header Auth credential "LLM API"  →  Authorization: Bearer <key>
Body: { model: {{ $env.LLM_MODEL }}, reasoning_effort: "none", response_format: { type: "json_object" }, messages: [...] }
```
The system prompt pins an exact JSON schema; `response_format: json_object` forces the
model to return parseable JSON. The user message is the stringified array of shaped rows.
`reasoning_effort: "none"` (xAI) skips chain-of-thought — this is a cheap classify/summarize
task, so it runs faster and cheaper with zero reasoning tokens. Drop the field for
OpenAI-compatible endpoints that don't support it.

Returns one object:
```json
{
  "marketSummary": "Broad risk-on tone as majors push higher...",
  "coins": [
    { "symbol": "BTCUSDT", "sentiment": "bullish", "commentary": "BTC up on strong volume." }
  ]
}
```

### 6. Merge + flatten — Code
Joins the LLM enrichment back onto the shaped rows by `symbol`, stamps a `timestamp`,
and emits flat rows ready for a spreadsheet (carries `hourlyDelta` through).

### 7. Sheets append — Google Sheets
`Append` with auto-mapping, `authentication: serviceAccount` (credential
`Google Service Account` = `googleApi`). Column headers = JSON keys
(`timestamp, symbol, price, changePct, high, low, quoteVolume, sentiment, commentary, marketSummary, hourlyDelta`).
Each run appends rows → a growing time series.

Auth model: the service account is a robot identity (`...@<project>.iam.gserviceaccount.com`).
It only sees the spreadsheet once you **share that sheet with its email as Editor** —
no OAuth consent screen, no 7-day refresh-token expiry, so it runs unattended. A plain
Google "API key" cannot do this: `append` is a write to a private sheet and needs an identity.

## Looker Studio

1. **Add data → Google Sheets** → spreadsheet + `crypto_snapshots` tab.
2. Set types: `timestamp` → Date/Datetime, numeric fields → Number.
3. Build everything on this **one** data source so a single `symbol` control filters it all:
   - **Waterfall** — `timestamp` (hour) × `hourlyDelta`: cumulative hourly price move, green/red.
   - **Table** — `symbol` / `sentiment` / `commentary` (LLM verdict per coin).
   - **Table** — `marketSummary`, sorted `timestamp` desc, Top N = 1 (latest AI narrative).
   - **Single-select `symbol` control**, default `BTCUSDT`.
4. Sheets connector caches ~15 min — set data freshness on the source if you need it tighter.
   After changing the sheet's columns, **Resource → Manage data sources → Edit → Refresh fields**.

## Production notes

- **Sink:** swap Google Sheets for **BigQuery** (`Insert`) when the ~10M-cell limit or
  refresh latency bites. Looker's BigQuery connector is native and faster.
- **Secrets:** LLM key + Google service-account key as n8n credentials (encrypted with
  `N8N_ENCRYPTION_KEY`); base URL / model via env. Never in the workflow JSON.
- **Resilience:** add retry on the Binance node, and an `IF` guard after the LLM node that
  routes invalid JSON to an alert (e.g. Slack) instead of crashing the run.
- **Housekeeping:** append grows unbounded — prune old rows or partition by day.
- **Self-hosted scale:** for real load run n8n in **queue mode** (main + workers + Redis).
