#!/usr/bin/env bash
# PLT-985: replays the failover of personal/rakazo with the gateway configuration of this repository and
# two fake providers on the loopback interface. No real provider, no cost, no cluster.
#
#   AGENTGATEWAY_BIN=<agentgateway binary, version of resources.yaml> bash scripts/agentgateway-failover-drill.sh
#
# Expected: DeepSeek-Flash (MiniMax subscription) answers first. 429 and 402 are served by Claude in the same
# request; an invalid request (400), a refused credential (401) and an outage (500) stay visible and never reach
# Claude.
# Every other key keeps its stream: the first event arrives long before the last one.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
bin="${AGENTGATEWAY_BIN:?path of the agentgateway binary}"
[[ "$bin" == /* ]] || bin="$PWD/$bin"
gateway="k8s/applications/platform/agentgateway/resources.yaml"
work="$(mktemp -d "${TMPDIR:-/tmp}/agentgateway-failover.XXXXXX")"
pids=()
cleanup() { local p; for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null || true; done; rm -rf "$work"; }
trap cleanup EXIT

cat >"$work/fake.py" <<'PY'
import json, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
work = sys.argv[1]
LIMIT = "You have reached your specified %sAPI usage limits. You will regain access on 2027-01-01 at 00:00 UTC."
ERRORS = {
    "quota": (429, "rate_limit_error", "This request would exceed your rate limit."),
    "billing": (402, "billing_error", "billing"),
    "budget": (400, "invalid_request_error", LIMIT % ""),
    "workspace-budget": (400, "invalid_request_error", LIMIT % "workspace "),
    "credit": (400, "invalid_request_error", "Your credit balance is too low to access the Anthropic API."),
    "invalid": (400, "invalid_request_error", "messages: at least one message is required"),
    "auth": (401, "authentication_error", "invalid x-api-key"),
    "outage": (500, "api_error", "Internal server error"),
}
def claude(model, stream):
    message = {"id": "msg_1", "type": "message", "role": "assistant", "model": model, "content": [],
               "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 10, "output_tokens": 1}}
    text = {"type": "text", "text": "ok"}
    if not stream:
        return json.dumps({**message, "content": [text], "stop_reason": "end_turn"})
    events = [{"type": "message_start", "message": message},
              {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
              {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "ok"}},
              {"type": "content_block_stop", "index": 0},
              {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 1}},
              {"type": "message_stop"}]
    return "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events)
def minimax(model, stream):
    base = {"id": "c1", "created": 1, "model": model}
    if not stream:
        return json.dumps({**base, "object": "chat.completion", "choices": [
            {"index": 0, "message": {"role": "assistant", "content": "ok"}, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 10, "completion_tokens": 1, "total_tokens": 11}})
    chunk = {**base, "object": "chat.completion.chunk", "choices": [
        {"index": 0, "delta": {"role": "assistant", "content": "ok"}, "finish_reason": "stop"}]}
    return f"data: {json.dumps(chunk)}\n\ndata: [DONE]\n\n"
def handler(role):
    class Fake(BaseHTTPRequestHandler):
        def log_message(self, *args): pass
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))))
            mode = open(f"{work}/mode").read().strip()
            with open(f"{work}/calls", "a") as calls: calls.write(role + "\n")
            stream, status = bool(body.get("stream")), 200
            if role == "minimax" and mode in ERRORS:
                status, kind, message = ERRORS[mode]
                stream, data = False, json.dumps({"type": "error", "error": {"type": kind, "message": message}})
            else:
                data = (claude if role == "claude" else minimax)(body["model"], stream)
            self.send_response(status)
            self.send_header("content-type", "text/event-stream" if stream else "application/json")
            if mode != "slow": self.send_header("content-length", str(len(data)))
            self.end_headers()
            events = data.split("\n\n") if mode == "slow" else [data]
            for event in events:
                self.wfile.write((event + "\n\n" if mode == "slow" else event).encode()); self.wfile.flush()
                if mode == "slow": time.sleep(0.5)
    return Fake
if __name__ == "__main__":
    import socket, threading
    ports = {}
    for role in ("claude", "minimax"):
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler(role))
        ports[role] = server.server_port
        threading.Thread(target=server.serve_forever, daemon=True).start()
    held = [socket.create_server(("127.0.0.1", 0)) for _ in range(4)]
    ports.update(zip(("llm", "admin", "stats", "ready"), (s.getsockname()[1] for s in held)))
    for s in held: s.close()
    with open(f"{work}/ports.tmp", "w") as f: json.dump(ports, f)
    import os; os.rename(f"{work}/ports.tmp", f"{work}/ports")
    threading.Event().wait()
PY
echo ok >"$work/mode"
client_key="$(openssl rand -hex 16)" # throwaway, valid for the local gateway of this run only
python3 "$work/fake.py" "$work" & pids+=("$!")
for _ in $(seq 50); do [[ -s "$work/ports" ]] && break; sleep 0.1; done
port() { jq -r --arg n "$1" '.[$n]' "$work/ports"; }

# The delivered configuration; only the endpoints, the keys and the trace export change.
yq 'select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config") | .data["config.yaml"]' "$gateway" \
  | yq -o=json '.' | jq --arg key "$client_key" --slurpfile p "$work/ports" '$p[0] as $p
      | .config.adminAddr = "127.0.0.1:\($p.admin)" | .config.statsAddr = "127.0.0.1:\($p.stats)"
      | .config.readinessAddr = "127.0.0.1:\($p.ready)" | .config.database.url = "sqlite://data.db"
      | if .gateways then . else error("gateways expected") end
      | .gateways |= map_values(.port = $p.llm | .bindAddress = "127.0.0.1")
      | del(.frontendPolicies)
      | .llm.policies.apiKey.keys |= map(.key = "\($key)-\(.metadata.name)")
      | .llm.models |= map(.params.apiKey = "drill" | .params.baseUrl =
          (if .provider == "anthropic" then "http://127.0.0.1:\($p.claude)" else "http://127.0.0.1:\($p.minimax)/v1" end))
    ' >"$work/config.yaml"
# Read now: the gateway can rewrite its configuration file.
jq -r '.llm.policies.apiKey.keys[] | select(.metadata.name != "rakazo") | [.metadata.name, .allowedModels[0]] | @tsv' \
  "$work/config.yaml" >"$work/other-keys.tsv"
[[ -s "$work/other-keys.tsv" ]] || { echo "FAIL stream: no other key to measure"; exit 1; }

failures=0
ask() { # <stream> -> "<status> <model>"
  local code
  code="$(curl -sS -m 20 -o "$work/out" -w '%{http_code}' "http://127.0.0.1:$(port llm)/v1/chat/completions" \
    -H "authorization: Bearer ${client_key}-rakazo" -H 'content-type: application/json' \
    -d "{\"model\":\"personal/rakazo\",\"stream\":$1,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}")" || true
  echo "$code $(grep -oE 'claude-sonnet-5-6|DeepSeek-Flash' "$work/out" | head -1 || true)"
}
gw=""
start_gateway() { # <mode>
  echo "$1" >"$work/mode"; : >"$work/calls"; rm -f "$work"/data.db*
  (cd "$work" && exec "$bin" -f config.yaml) >"$work/gateway.log" 2>&1 & gw=$!; pids+=("$gw")
  for _ in $(seq 100); do curl -s -o /dev/null "http://127.0.0.1:$(port ready)" && break; sleep 0.1; done
  sleep 0.3
}
stop_gateway() { kill "$gw"; wait "$gw" 2>/dev/null || true; }
scenario() { # <mode> <stream> <expected answer> <expected upstream calls>
  local got calls
  start_gateway "$1"
  got="$(ask "$2")"; calls="$(paste -sd' ' "$work/calls")"
  stop_gateway
  if [[ "${got% }" == "$3" && "$calls" == "$4" ]]; then echo "PASS $1 stream=$2: $got (upstreams: $calls)"
  else echo "FAIL $1 stream=$2: got '$got' ($calls), expected '$3' ($4)"; tail -3 "$work/gateway.log"; failures=$((failures + 1)); fi
}
for stream in false true; do
  scenario ok "$stream" "200 DeepSeek-Flash" "minimax"
  for mode in quota billing; do scenario "$mode" "$stream" "200 claude-sonnet-5-6" "minimax claude"; done
  scenario invalid "$stream" "400" "minimax" # a 400 is no longer replayed: it never reaches Claude
  scenario auth "$stream" "401" "minimax"
  scenario outage "$stream" "500" "minimax"
done
# Delay between the first and the last event of a slow stream, for each key other than rakazo.
cat >"$work/stream.py" <<'PY'
import json, sys, time, urllib.request
port, key, name, model = sys.argv[1:]
body = {"model": model, "stream": True, "messages": [{"role": "user", "content": "hi"}]}
request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(),
                                 {"authorization": f"Bearer {key}-{name}", "content-type": "application/json"})
with urllib.request.urlopen(request, timeout=20) as response:
    times = [time.monotonic() for line in response if line.startswith(b"data:")]
spread = times[-1] - times[0] if times else 0
print(f"{spread:.1f} s between the first and the last event ({name}, {model})")
sys.exit(spread < 0.3)
PY
start_gateway slow
while IFS=$'\t' read -r name model; do
  if got="$(python3 "$work/stream.py" "$(port llm)" "$client_key" "$name" "$model" 2>&1)"; then echo "PASS stream: $got"
  else echo "FAIL stream: $(tail -1 <<<"$got")"; failures=$((failures + 1)); fi
done <"$work/other-keys.tsv"
stop_gateway
((failures == 0)) || { echo "AGENTGATEWAY_FAILOVER_DRILL=FAIL ($failures)"; exit 1; }
echo "AGENTGATEWAY_FAILOVER_DRILL=PASS"
