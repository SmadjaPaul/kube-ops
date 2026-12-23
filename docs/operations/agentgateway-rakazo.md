# personal/rakazo: Claude, then MiniMax

Part of PLT-985. The personal agent Rakazo calls one Agentgateway alias, `personal/rakazo`. Claude
(`claude-sonnet-5-6`) answers first. MiniMax (`MiniMax-M4`) answers when the Claude quota or budget is exhausted.

Configuration: `k8s/applications/platform/agentgateway/resources.yaml` (key `rakazo`, models
`personal/rakazo-claude` and `personal/rakazo-minimax`, virtual model `personal/rakazo`, policy `rakazo-retry`).

## Rule: no mail, no finances, no health

While a MiniMax fallback exists, the MCP identity of this agent (`mcp-paul-agent`, route `paul-agent`) must not
receive mail, finance or health services. Paperless is refused too, because it can hold such documents.
`tests/harness/agentgateway-rakazo-route-test.sh` admits Home Assistant only, on every MCP route that is not in
its list of routes of the other agents. One exception, on route `paul-agent`: Linear tickets
(D-2026-12-22-09).

What then reaches MiniMax: the request of the conversation, with what the agent read: Linear text (tickets, comments,
projects, milestones) and Home Assistant results, calendar events included. This happens when Claude answers 429, 402
or one of the two budget 400s, and until the eviction ends (see below). D-2026-12-22-10 sets this fallback.
D-2026-12-22-09 places the personal model at MiniMax (point 2), gives the agent the Linear tickets (point 3) and
allows no personal data in a ticket (point 6). Neither entry names ticket text as such: this is their combined
effect. Mail, finances and health stay closed: the route test above admits no such service.

Ticket creation uses the Linear write key of route `engineering`. On `paul-agent`, the gateway admits one Linear write tool,
`save_issue`, for a creation with the two hold labels ([result of the test](rakazo-plt-985.md#tickets-linear)).
The scope of the key at Linear is NOT_PROVEN.

## What triggers the fallback

| Answer of Claude | Result for the client |
| --- | --- |
| 429 | Same request served by MiniMax |
| 402 | Same request served by MiniMax |
| 400 with `You have reached your specified API usage limits` (or `workspace API usage limits`) | Same request served by MiniMax |
| 400 with `credit balance is too low` | Same request served by MiniMax |
| Any other 400 | Error visible, no fallback. The gateway sends the request twice to Claude |
| 401, 403 | Error visible, no fallback |
| 5xx, 529 | Error visible, no fallback |
| Connection failure | Sent again to Claude once, then error visible, no fallback |

Two native mechanisms work together. The `health` policy evicts Claude, so the next requests go directly to
MiniMax. The `retry` policy sends the refused request again, so the client does not see the error.

- The gateway replays request bodies up to 64 KiB. Above this size, the refused request returns the Claude error
  and the next one goes to MiniMax. This repeats at the end of each eviction, as long as the budget is exhausted:
  the first long request returns the error again. An agent with tools reaches this size quickly, so its client
  must retry on these errors.
- The retry uses status codes only, because its route serves every key. A policy that reads the response body there
  would hold back the streams of all the keys. The drill measures this.
- Rakazo alone receives each answer in one block, not as a stream: the `health` policy of its Claude target reads
  the body to recognize a budget error.
- The eviction lasts 60 s, multiplied by the number of successive evictions. After a long exhaustion, the return
  to Claude can take hours. A restart of the gateway resets it.
- The texts come from the [Claude API errors](https://platform.claude.com/docs/en/api/errors), the
  [spend limits](https://platform.claude.com/docs/en/api/rate-limits) and the
  [subscriber credits](https://platform.claude.com/docs/en/about-claude/api-credits-for-subscribers).
  If the provider changes a text, the error becomes visible; it does not become a silent fallback.

## What each limit guarantees

- **Claude**: the monthly spend limit of the Claude console (50 USD) is the only cap of Claude alone. It covers
  every use of the same console organization, not Rakazo only. A dedicated workspace with its own limit would
  isolate Rakazo.
- **Key `rakazo`**: 5,000,000 tokens per rolling 24 h, Claude and MiniMax together. Above it, the gateway blocks
  the key, fallback included. Agentgateway has no budget per provider.
- 50 USD buys about 15 M uncached input tokens (30 USD) and 2 M output tokens (20 USD) per month, at 2 and
  10 USD/M ([prices](https://platform.claude.com/docs/en/about-claude/pricing), read on 2026-12-23). The token budget
  of the key allows a much higher spend than 50 USD per month: the console limit is the one that stops it.

The Agentgateway dashboard shows tokens per `api_key` and the estimated cost per model. The metrics carry the
provider model (`claude-sonnet-5-6` or `MiniMax-M4`), so each fallback is visible.

## Connection of Rakazo

The Rakazo application copies `RAKAZO_AGENTGATEWAY_KEY` from the Secret `llm-rakazo` with an `ExternalSecret`
(store `k8s-agentgateway`), opens its egress to `agentgateway:4000`, and sets on the API and the worker:

```text
RAKAZO_LOCAL_MODELS=personal/rakazo
RAKAZO_LOCAL_MODELS_URL=http://agentgateway.agentgateway.svc.cluster.local:4000/v1
RAKAZO_LOCAL_MODELS_API_KEY=<from the copied Secret>
PI_DEFAULT_PROVIDER=local
PI_DEFAULT_MODEL=personal/rakazo
PI_DEFAULT_CREDENTIALS=host
```

Do not send `temperature`, `top_p`, `top_k` or a forced `tool_choice`: Sonnet 5.6 answers 400 to non-default values.

## Proof without cost

The drill runs the configuration of this repository with two fake providers on the loopback interface:

```bash
AGENTGATEWAY_BIN=<agentgateway binary, version of resources.yaml> bash scripts/agentgateway-failover-drill.sh
```

Expected last line: `AGENTGATEWAY_FAILOVER_DRILL=PASS`.

## Proof on the cluster

After the merge and the connection of Rakazo, from the `homelab-infra` clone. The command prints the status and
the model only.

```bash
just kubectl -n rakazo exec deploy/rakazo-api -- node -e 'fetch(process.env.RAKAZO_LOCAL_MODELS_URL+"/chat/completions",{method:"POST",headers:{"content-type":"application/json",authorization:"Bearer "+process.env.RAKAZO_LOCAL_MODELS_API_KEY},body:JSON.stringify({model:"personal/rakazo",max_tokens:64,messages:[{role:"user",content:"Reply OK"}]})}).then(async r=>console.log(r.status,(await r.json()).model))'
```

1. Expected: `200 claude-sonnet-5-6`.
2. The owner sets the console spend limit below the amount already used this month. No other consumer of this
   console may need Claude during the test.
3. Same command. Expected: `200 MiniMax-M4`.
4. The owner sets the limit back to 50 USD.
5. Check in Prometheus:
   `sum by (gen_ai_request_model) (increase(agentgateway_gen_ai_client_token_usage_sum{api_key="rakazo"}[15m]))`.

## Rollback

Revert the pull request. The other keys and aliases do not depend on it. To stop only the fallback, remove the
`personal/rakazo-minimax` target and the `rakazo-retry` policy: an exhausted Claude budget is then a visible error.
