# Live crypto market intelligence — n8n · LLM · Looker

A small, self-contained n8n workflow that demonstrates a complete data pipeline:

1. **Collect** — pull 24h ticker + 1h price-change data from the public **Binance** REST
   API (no key required).
2. **Enrich** — summarize the market and tag each coin (`sentiment` + one-line `commentary`)
   with an LLM, using **structured JSON output**.
3. **Visualize** — append the enriched rows to **Google Sheets**, which **Looker Studio**
   reads as a data source for a live dashboard.

> **Key architectural fact:** Looker Studio does **not** connect to n8n. It reads from a
> data source (Sheets / BigQuery / Cloud SQL). So n8n's job is to *write* results into a
> Looker-readable sink. Here that sink is a Google Sheet.

The LLM step is **provider-agnostic**: base URL, model, and key come from env / credentials,
so the same workflow runs against xAI (Grok), OpenAI, or any OpenAI-compatible endpoint.

## Architecture

```
Schedule ─▶ Binance 24h ─▶ Binance 1h ─▶ Code ─▶ LLM (env) ─▶ Merge ─▶ Google Sheets ─▶ Looker
(cron 1h)   24h ticker     1h Δticker    shape   enrich       flatten   append            reads it
```

Two Binance calls feed the shape step: the **24h ticker** (price / `changePct` / high / low /
volume) and a **1h-window ticker** whose `priceChange` becomes `hourlyDelta` — the per-hour
price move that drives the dashboard's waterfall.

See [docs/architecture.md](docs/architecture.md) for node-by-node detail and the Looker setup.

## Quick start (local)

```bash
cp .env.example .env          # set N8N_ENCRYPTION_KEY, LLM_API_KEY, GOOGLE_SHEET_ID
#                               GOOGLE_SA_FILE -> secrets/google-service-account.json
docker compose up -d          # n8n on http://localhost:5678
./setup/import-creds.sh       # imports xAI + Google creds AND the workflow into n8n
```

`setup/import-creds.sh` builds two n8n credentials and imports the workflow:

- **`LLM API`** (Header Auth) — `Authorization: Bearer <LLM_API_KEY>`, used by the LLM node.
- **`Google Service Account`** (`googleApi`) — `client_email` + `private_key` from the
  service-account JSON, used by `Sheets append` (`authentication: serviceAccount`).

Secrets stay out of the workflow JSON: the key/private-key live only in n8n's
encrypted credential store (encrypted with `N8N_ENCRYPTION_KEY`).

### Before the first run

1. In **Google Cloud → Library**, enable **Google Sheets API** + **Google Drive API**.
2. **Share the spreadsheet** with the service-account email (Editor) — the
   `client_email` from `secrets/google-service-account.json`. Without this you get
   `403 permission denied` even with a valid key.
3. Create a sheet tab named `crypto_snapshots` with these header columns:
   `timestamp, symbol, price, changePct, high, low, quoteVolume, sentiment, commentary, marketSummary, hourlyDelta`.

Then in the n8n UI: open the workflow → **Execute Workflow** to test → **Activate**
for the hourly schedule.

> Prefer clicking it yourself? Skip the script and create the two credentials in the
> UI, then **Workflows → Import from File** → `workflows/crypto-llm-looker.json`.

A freshly-activated workflow starts with no rows and fills in one snapshot per hour, so
the dashboard populates over time as the hourly schedule runs.

## Connect Looker Studio

1. [lookerstudio.google.com](https://lookerstudio.google.com) → **Create → Report → Add data → Google Sheets**.
2. Pick the spreadsheet + the `crypto_snapshots` tab.
3. Fix field types: `timestamp` → Date/Datetime, numeric fields → Number.
4. Suggested charts (all on the one `crypto_snapshots` source, so a single `symbol`
   filter drives everything):
   - **Waterfall** — dimension `timestamp` (hour granularity), metric `hourlyDelta`:
     the cumulative hourly price move, green up / red down.
   - **Table** — `symbol`, `sentiment`, `commentary` (LLM output straight in the dashboard).
   - **Table** — `marketSummary`, sorted by `timestamp` desc, Top N = 1 (latest AI narrative).
   - **Filter control (single-select)** on `symbol`, default `BTCUSDT`.

## Project layout

```
n8n-demo-flow/
├── README.md
├── docker-compose.yml             # n8n + postgres, local run
├── .env.example                   # LLM + Google + infra config (copy to .env)
├── .gitignore
├── workflows/
│   └── crypto-llm-looker.json     # importable n8n workflow
├── setup/
│   └── import-creds.sh            # builds + imports n8n credentials and workflow
├── secrets/                       # gitignored — service-account JSON lives here
│   └── google-service-account.json
└── docs/
    └── architecture.md            # diagram, node detail, Looker steps, prod notes
```

## Notes

- **Secrets** live in n8n credentials / `.env`, never in the workflow JSON.
- **Append grows forever** — fine for a time series; prune the sheet or switch to BigQuery for scale.
- **Structured output is load-bearing** — without `response_format: { type: "json_object" }`
  the `JSON.parse` in the merge step will choke on prose.
- **Production sink** — swap the final node for BigQuery (`Insert`) when Sheets' ~10M-cell
  limit or refresh latency becomes a problem.
