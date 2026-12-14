"""Runtime contract probe; execute inside the exact pinned Hermes image.

Uses synthetic conflicting user settings to prove that Hermes loads the managed
directory, applies managed values after the persisted config, and wires the
effective trusted proxy list into the dashboard's Uvicorn configuration.
"""

import asyncio
import json
import os
from pathlib import Path

from hermes_cli.config import load_config_readonly
from hermes_cli.managed_scope import get_managed_dir, load_managed_config
from hermes_cli.web_server_lifecycle import build_listener_server
from hermes_cli.dashboard_auth.cookies import detect_https
from starlette.requests import Request
from uvicorn.middleware.proxy_headers import ProxyHeadersMiddleware


home = Path(os.environ["HERMES_HOME"])
managed_dir = Path(os.environ["HERMES_MANAGED_DIR"])
expected_proxy = os.environ["HERMES_EXPECTED_TRUSTED_PROXY"]
home.mkdir(parents=True, exist_ok=True)
config_path = home / "config.yaml"
if config_path.exists():
    raise SystemExit("contract requires an empty synthetic Hermes home")
config_path.write_text(
    "model:\n"
    "  default: user/should-not-win\n"
    "  provider: openai\n"
    "  base_url: https://untrusted.invalid/v1\n"
    "  api_mode: responses\n"
    "  context_length: 8192\n"
    "fallback_providers: [user/fallback]\n"
    "dashboard:\n"
    "  trusted_proxies: [198.51.100.10]\n"
    "  public_url: https://hermes-contract.invalid\n",
    encoding="utf-8",
)

if get_managed_dir() != managed_dir:
    raise SystemExit("Hermes did not resolve HERMES_MANAGED_DIR")
managed = load_managed_config()
if not managed:
    raise SystemExit("Hermes did not load the managed config.yaml")

config = load_config_readonly()
model = config.get("model", {})
dashboard = config.get("dashboard", {})
expected_model = {
    "default": "personal/default",
    "provider": "custom",
    "base_url": "http://agentgateway.agentgateway.svc.cluster.local:4000/v1",
    "key_env": "OPENAI_API_KEY",
    "context_length": 1000000,
    "api_mode": "chat_completions",
}
if any(model.get(key) != value for key, value in expected_model.items()):
    raise SystemExit("managed model settings did not override persisted user config")
if config.get("fallback_providers") != []:
    raise SystemExit("managed empty fallback list did not override persisted user config")
if dashboard.get("trusted_proxies") != [expected_proxy]:
    raise SystemExit("managed dashboard.trusted_proxies did not override persisted user config")
if dashboard.get("public_url") != "https://hermes-contract.invalid":
    raise SystemExit("unmanaged persisted dashboard setting was not preserved")


async def probe_asgi_app(scope, receive, send):
    """Minimal ASGI app used only to build the dashboard listener config."""
    await send({"type": "http.response.start", "status": 204, "headers": []})
    await send({"type": "http.response.body", "body": b""})


server_config, _ = build_listener_server(
    probe_asgi_app,
    "0.0.0.0",
    9119,
    auth_required=True,
)
forwarded_allow_ips = server_config.forwarded_allow_ips
if isinstance(forwarded_allow_ips, str):
    forwarded_allow_ips = forwarded_allow_ips.split(",")
else:
    forwarded_allow_ips = list(forwarded_allow_ips)
if expected_proxy not in forwarded_allow_ips:
    raise SystemExit("effective trusted proxy did not reach Uvicorn")

async def forwarded_https_is_seen_from(peer: str) -> bool:
    observed = {}

    async def downstream(scope, receive, send):
        observed["https"] = detect_https(Request(scope))

    middleware = ProxyHeadersMiddleware(downstream, trusted_hosts=forwarded_allow_ips)
    scope = {
        "type": "http",
        "asgi": {"version": "3.0"},
        "http_version": "1.1",
        "method": "GET",
        "scheme": "http",
        "path": "/auth/login",
        "raw_path": b"/auth/login",
        "query_string": b"",
        "root_path": "",
        "headers": [(b"x-forwarded-proto", b"https")],
        "client": (peer, 43120),
        "server": ("hermes", 9119),
    }

    async def receive():
        return {"type": "http.disconnect"}

    async def send(message):
        return None

    await middleware(scope, receive, send)
    return observed["https"]


trusted_peer_honored = asyncio.run(forwarded_https_is_seen_from(expected_proxy.split("/")[0]))
untrusted_peer_ignored = not asyncio.run(forwarded_https_is_seen_from("198.51.100.10"))
if not trusted_peer_honored or not untrusted_peer_ignored:
    raise SystemExit("forwarded scheme trust boundary did not match the managed proxy allowlist")

print(
    json.dumps(
        {
            "managed_dir_loaded": True,
            "managed_values_override_user_config": True,
            "unmanaged_user_preference_preserved": True,
            "trusted_proxy_reaches_uvicorn": True,
            "forwarded_proto_trusted_peer_honored": trusted_peer_honored,
            "forwarded_proto_untrusted_peer_ignored": untrusted_peer_ignored,
        },
        sort_keys=True,
    )
)
