# personal/rakazo: DeepSeek-Flash, then Claude

Part of PLT-985. The personal agent Rakazo calls one Agentgateway alias, `personal/rakazo`. DeepSeek-Flash
(MiniMax subscription) answers first. Claude (`claude-sonnet-5-6`, 50 USD per month, D-2026-12-22-10) answers when the
MiniMax quota is exhausted (429 or 402). Before the change of 30/12/2026 the order was Claude, then MiniMax; the
reason for the change is the cost of a conversation with a long context (the token cost of Claude was ~17 times that
of a cache read on DeepSeek-Flash). The failover drill was rewritten for the new order and not yet run on a gateway binary.

Configuration: `k8s/applications/platform/agentgateway/resources.yaml` (key `rakazo`, models
`personal/rakazo-claude` and `personal/rakazo-minimax`, virtual model `personal/rakazo`, policy `rakazo-retry`).

## Rule: personal services, no platform tool

The personal agent (`mcp-paul-agent`, route `paul-agent`) may receive the personal services of its owner, and no
platform tool (D-2026-12-23-05). This replaces the earlier rule, which admitted Home Assistant only.
`tests/harness/agentgateway-rakazo-route-test.sh` lists the upstreams of each route: add a new one there first.

The agent of a relative (`mcp-<name>-agent`, route `<name>-agent`, D-2026-12-25-02) is a separate identity too. It
receives Home Assistant only; a personal service is added with that person's own key, never the owner's.

The platform agent (`mcp-plateforme-rakazo`, route `plateforme-rakazo`) is a separate identity. It receives the
observation of the platform and no personal service. The same test refuses an upstream of one domain on the other.

## Family share: personal/famille

The key `rakazo-famille` (`llm-rakazo--famille`) admits `personal/famille` and `images/rakazo` (next section). `personal/famille` is `DeepSeek-Flash`, served
by the MiniMax subscription (text and images; it weighs less than M4 on the weekly quota, see `minimax-quota.md`). On
an exhausted MiniMax quota (429, 402), DeepSeek V4.1 Flash of OpenCode Go answers (`agentgateway-opencode-essai.md`). 10,000,000 tokens per 24 h. The `rolling` window of Agentgateway is fixed and restarts at 00:00 UTC; it does
not slide (this applies to every key). Cached tokens count in the cap. Reason (measured 25/12/2026): a call takes
17,400 input tokens on average, so 2,000,000 tokens allowed only about 110 calls a day for the whole family. Known
limit: the Factory shares the MiniMax plan. The namespace `rakazo` holds its copy (Secret `rakazo-llm-famille`).
The API and the worker mount it: `personal/famille` is the default model of the instance, for every account
without a connection of its own. Only the PostSync Job `rakazo-owner-model` mounts the key `rakazo`, to copy it into
the personal connection of the owner.

## Images: images/rakazo

The native tool `generate_image` of Rakazo makes a new picture, or edits up to 4 pictures: attached to the
chat, made earlier by the bot, or files of the bot's computer. It is
set for the whole instance (`MEDIA_GENERATION_*`, API and worker), so every bot of every account has it: no key to
paste. In Auto mode (default), the approval model (`personal/famille`) can accept a picture alone; a person confirms each
picture only in Ask mode or with an Ask rule on `generate_image`. A person can disable the tool for one bot.

| Limit | Value |
| --- | --- |
| Model | `MiniMax-H3-Image`, MiniMax subscription shared with the Factory |
| Paths | `/v1/images/generations` (text only), `/v1/images/edits` (pictures sent inline; a URL is refused) |
| Size | `1K`, imposed by the gateway (the MiniMax default is 4K) |
| Cap | 40 requests per 24 h for the whole instance, in memory (a restart resets it); tokens count in the daily budget |

Postmill keeps its own model (`chatgpt-image-latest`): it needs a `size` and a `data:` prefix that Rakazo refuses.
The pictures given for an edit go to MiniMax. `NOT_TESTED`: a real picture from
MiniMax through this alias, and the quality of an edit.

## What triggers the fallback

| Answer of DeepSeek-Flash (MiniMax) | Result for the client |
| --- | --- |
| 429 | Same request served by Claude |
| 402 | Same request served by Claude |
| Any 400 | Error visible, no fallback |
| 401, 403 | Error visible, no fallback |
| 5xx | Error visible, no fallback |

Two native mechanisms work together. The `health` policy of the DeepSeek-Flash target (429 or 402) evicts it for 60 s,
so the next requests go directly to Claude. The `retry` policy (codes 429 and 402, key `rakazo` only) sends the refused
request again, so the client does not see the error.

- The gateway replays request bodies up to 64 KiB only. A request of Rakazo with tools and a long history is larger
  (about 57,000 tokens per call on 30/12/2026): when MiniMax is out of quota, the first long request returns the
  error, and the following ones go to Claude until the eviction ends. The client must retry on these errors.
- The retry uses status codes only, because its route serves every key: a policy that reads the response body there
  would hold back the streams of all the keys. The drill measures this.
- The eviction lasts 60 s, multiplied by the number of successive evictions. A restart of the gateway resets it.
- Before 30/12/2026 (D-2026-12-22-10) Claude answered first, and its budget messages (400) triggered the fallback;
  they no longer matter, because Claude is the second target.


## What each limit guarantees

- **Claude** (fallback only): the monthly spend limit of the Claude console (50 USD) is the only cap of Claude alone. It covers
  every use of the same console organization, not Rakazo only. A dedicated workspace with its own limit would
  isolate Rakazo.
- **Key `rakazo`**: 10,000,000 tokens per 24 h, DeepSeek-Flash and Claude together. The window is fixed and restarts at
  00:00 UTC. Above the cap, the gateway blocks the key, fallback included. Agentgateway has no budget per provider. The count includes cache reads,
  which cost 20 times less than input on Claude: 5.25 M tokens cost about 4 USD on 2026-12-24.
- 50 USD buys about 15 M uncached input tokens (30 USD) and 2 M output tokens (20 USD) per month, at 2 and
  10 USD/M ([prices](https://platform.claude.com/docs/en/about-claude/pricing), read on 2026-12-23). The token budget
  of the key allows a much higher spend than 50 USD per month: the console limit is the one that stops it.

The Agentgateway dashboard shows tokens per `api_key` and the estimated cost per model. The metrics carry the
provider model (`DeepSeek-Flash` or `claude-sonnet-5-6`), so each fallback is visible.

## Connection of Rakazo

The Rakazo application copies the two keys with one `ExternalSecret` each (store `k8s-agentgateway`), opens its
egress to `agentgateway:4000`, and sets on the API and the worker:

```text
RAKAZO_LOCAL_MODELS=personal/famille
RAKAZO_LOCAL_VISION_MODELS=personal/famille
RAKAZO_LOCAL_MODELS_URL=http://agentgateway.agentgateway.svc.cluster.local:4000/v1
RAKAZO_LOCAL_MODELS_API_KEY=<from the Secret rakazo-llm-famille>
PI_DEFAULT_PROVIDER=local
PI_DEFAULT_MODEL=personal/famille
PI_DEFAULT_CREDENTIALS=host
MEDIA_GENERATION_PROVIDER=openai
MEDIA_GENERATION_BASE_URL=http://agentgateway.agentgateway.svc.cluster.local:4000/v1
MEDIA_GENERATION_IMAGE_MODEL=images/rakazo
MEDIA_GENERATION_API_KEY=<same Secret and key as above>
```

The owner reaches `personal/rakazo` through a personal model connection (`rakazo-plt-985.md`, « Modèle »).

Do not send `temperature`, `top_p`, `top_k` or a forced `tool_choice`: Sonnet 5.6 answers 400 to non-default values.

## Proof without cost

The drill runs the configuration of this repository with two fake providers on the loopback interface:

```bash
AGENTGATEWAY_BIN=<agentgateway binary, version of resources.yaml> bash scripts/agentgateway-failover-drill.sh
```

Expected last line: `AGENTGATEWAY_FAILOVER_DRILL=PASS`.

## Proof on the cluster

From the `homelab-infra` clone. The command tests the default model and prints the status and the model only.
Expected: `200 DeepSeek-Flash`.

```bash
just kubectl -n rakazo exec deploy/rakazo-api -- node -e 'fetch(process.env.RAKAZO_LOCAL_MODELS_URL+"/chat/completions",{method:"POST",headers:{"content-type":"application/json",authorization:"Bearer "+process.env.RAKAZO_LOCAL_MODELS_API_KEY},body:JSON.stringify({model:"personal/famille",max_tokens:64,messages:[{role:"user",content:"Reply OK"}]})}).then(async r=>console.log(r.status,(await r.json()).model))'
```

Answer of `personal/rakazo`, with a bot of the owner:

1. Send a message, then check in Prometheus (step 2). Expected: `DeepSeek-Flash` only.
2. `sum by (gen_ai_request_model, gen_ai_response_model, gen_ai_token_type) (increase(agentgateway_gen_ai_client_token_usage_sum{api_key="rakazo"}[15m]))`.
3. Ask for an action with a tool and an approval: the call must finish with `DeepSeek-Flash` as the answering model.

The fallback to Claude is proved by `scripts/agentgateway-failover-drill.sh` (fake providers), not on the cluster: the
console limit of Claude no longer forces it, and forcing a real MiniMax quota error would cost the shared plan.

## Rollback

Revert the pull request. The other keys and aliases do not depend on it. To go back to Claude first, revert the PR of 30/12/2026 (kube-ops#3412). To stop only the fallback, remove the
`personal/rakazo-claude` target and the `rakazo-retry` policy: an exhausted MiniMax quota is then a visible error.
