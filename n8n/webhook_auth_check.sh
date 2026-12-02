#!/usr/bin/env bash
# Proves the shipped agent workflow installs and that its webhook refuses unauthenticated callers,
# without needing an Anthropic key. Expected: 403 / 403 / 502.
# The 502 is the point: with a placeholder model key the agent fails, and the error branch answers
# with a status code instead of returning a silent 200.
set -euo pipefail
cd "$(dirname "$0")/.."
PY=.venv/bin/python
W=${W:-$(mktemp -d)}
N8N=${N8N:-"npx --yes n8n@2.37.10"}
PORT=${PORT:-5799}
export N8N_USER_FOLDER="$W/home" N8N_RUNNERS_ENABLED=false N8N_DIAGNOSTICS_ENABLED=false \
       N8N_ENCRYPTION_KEY=smoke-test-key-not-secret N8N_PORT=$PORT
mkdir -p "$N8N_USER_FOLDER" "$W/wf"

SECRET=$($PY -c 'import secrets; print(secrets.token_hex(32))')
MCP_JWT_SECRET=$SECRET AUDIT_LOG="$W/audit.jsonl" $PY server/docs_mcp.py & MCP_PID=$!
trap 'kill $MCP_PID ${N8N_PID:-} 2>/dev/null || true' EXIT
TOKEN=$(MCP_JWT_SECRET=$SECRET $PY scripts/mint_token.py --sub n8n --ttl 3600)
WEBTOK=$(openssl rand -hex 12)
cat > "$W/creds.json" <<EOF
[{"id":"dlgMcpBearer01","name":"MCP","type":"httpBearerAuth","data":{"token":"$TOKEN"}},
 {"id":"dlgWebhookTok01","name":"Webhook","type":"httpHeaderAuth","data":{"name":"X-Webhook-Token","value":"$WEBTOK"}},
 {"id":"dlgAnthropic01","name":"Anthropic","type":"anthropicApi","data":{"apiKey":"${ANTHROPIC_API_KEY:-sk-ant-placeholder}"}}]
EOF
cp n8n/diligence-agent-mcp.json "$W/wf/"
$N8N import:credentials --input="$W/creds.json" | tail -1
$N8N import:workflow --separate --input="$W/wf" | tail -1
ID=$($N8N list:workflow 2>/dev/null | grep agent-mcp | cut -d'|' -f1)
$N8N publish:workflow --id="$ID" | tail -1          # publish, then start: activation needs the restart
$N8N start > "$W/n8n.log" 2>&1 & N8N_PID=$!
sleep 45

U="http://127.0.0.1:$PORT/webhook/diligence/ask"
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 120 -X POST "$U" -H 'content-type: application/json' "$@" -d '{"question":"What is the base rent in the Parcel 7 lease?"}'; }
echo "no auth:   $(code)"
echo "wrong tok: $(code -H 'X-Webhook-Token: wrong')"
echo "right tok: $(code -H "X-Webhook-Token: $WEBTOK")"
curl -s --max-time 120 -X POST "$U" -H "X-Webhook-Token: $WEBTOK" -H 'content-type: application/json' \
     -d '{"question":"base rent?"}' | head -c 300; echo
