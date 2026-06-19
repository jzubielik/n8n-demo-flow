#!/usr/bin/env bash
# Build n8n credentials (xAI Header Auth + Google Service Account) from .env and
# the service-account JSON, then import them — plus the workflow — into the
# running n8n container. n8n encrypts the secrets with N8N_ENCRYPTION_KEY on import.
#
# Usage:  docker compose up -d   &&   ./setup/import-creds.sh
set -euo pipefail

cd "$(dirname "$0")/.."   # repo root

[ -f .env ] || { echo "✗ .env not found. Copy .env.example to .env first."; exit 1; }
set -a; . ./.env; set +a

: "${LLM_API_KEY:?LLM_API_KEY missing in .env}"
: "${GOOGLE_SA_FILE:?GOOGLE_SA_FILE missing in .env}"
[ -f "$GOOGLE_SA_FILE" ] || { echo "✗ service-account file not found: $GOOGLE_SA_FILE"; exit 1; }
case "$LLM_API_KEY" in *PASTE*) echo "✗ LLM_API_KEY is still the placeholder — paste your xAI key into .env"; exit 1;; esac

CREDS_FILE=setup/credentials.import.json
WF_SRC=workflows/crypto-llm-looker.json
WF_FILE=setup/workflow.import.json

# --- build the credentials import file ---
python3 - "$LLM_API_KEY" "$GOOGLE_SA_FILE" "$CREDS_FILE" <<'PY'
import json, sys
llm_key, sa_path, out = sys.argv[1], sys.argv[2], sys.argv[3]
sa = json.load(open(sa_path))
creds = [
    {"id": "llm-api-cred", "name": "LLM API", "type": "httpHeaderAuth",
     "data": {"name": "Authorization", "value": f"Bearer {llm_key}"}},
    {"id": "google-sa-cred", "name": "Google Service Account", "type": "googleApi",
     "data": {"email": sa["client_email"], "privateKey": sa["private_key"]}},
]
json.dump(creds, open(out, "w"), indent=2)
print(f"  built {out}: {', '.join(c['name'] for c in creds)}")
PY

# --- inject the sheet id into a workflow copy (if provided) ---
python3 - "$WF_SRC" "$WF_FILE" "${GOOGLE_SHEET_ID:-}" <<'PY'
import json, sys
src, out, sheet_id = sys.argv[1], sys.argv[2], sys.argv[3]
wf = json.load(open(src))
wf.setdefault("id", "crypto-llm-looker")   # n8n CLI import requires a non-null id
for n in wf["nodes"]:
    if n["name"] == "Sheets append" and sheet_id:
        n["parameters"]["documentId"]["value"] = sheet_id
json.dump(wf, open(out, "w"), indent=2)
print(f"  built {out}" + (f" (sheet id set)" if sheet_id else " (sheet id blank — set it in the UI)"))
PY

# --- copy into the container and import ---
echo "→ importing into n8n container…"
docker compose cp "$CREDS_FILE" n8n:/tmp/credentials.import.json
docker compose cp "$WF_FILE"   n8n:/tmp/workflow.import.json
docker compose exec -T n8n n8n import:credentials --input=/tmp/credentials.import.json
docker compose exec -T n8n n8n import:workflow    --input=/tmp/workflow.import.json
docker compose exec -T n8n rm -f /tmp/credentials.import.json /tmp/workflow.import.json

echo "✓ done. Credentials + workflow imported. Open http://localhost:5678"
echo "  (restart n8n if the workflow list doesn't refresh: docker compose restart n8n)"
