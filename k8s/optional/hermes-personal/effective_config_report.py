#!/usr/bin/env python3
"""Read-only, secret-free report of the effective Hermes configuration.

Run inside the pinned Hermes image. A config report does not prove that the
gateway has loaded tools or that OAuth, networking or tools/call works.
"""
import argparse
import json
from pathlib import Path


def summarize(config, managed, expected):
    def names(cfg):
        servers = cfg.get("mcp_servers", {})
        return set(servers) if isinstance(servers, dict) else set()

    effective = names(config)
    managed_names = names(managed)
    agent = config.get("agent", {})
    disabled = agent.get("disabled_toolsets", []) if isinstance(agent, dict) else []
    disabled = disabled if isinstance(disabled, list) else []
    # Only show the requested known connector names, never arbitrary user
    # names, config values, URLs, credentials, headers, environment or tokens.
    return {
        "managed_loaded": bool(managed),
        "effective_mcp_count": len(effective),
        "managed_mcp_count": len(managed_names),
        "expected": {
            name: {"managed": name in managed_names, "effective": name in effective}
            for name in sorted(set(expected))
        },
        "terminal_disabled": "terminal" in disabled,
        "code_execution_disabled": "code_execution" in disabled,
        "browser_disabled": "browser" in disabled,
        "scope": "CONFIG_ONLY",
        "tools_list_and_call": "NOT_PROVEN",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--expect-mcp", action="append", default=[],
                        choices=["home_assistant", "engineering"])
    args = parser.parse_args()
    # Do not print exception messages: parsing failures may contain raw config.
    try:
        from hermes_cli.config import load_config_readonly
        from hermes_cli.managed_scope import get_managed_dir, load_managed_config
        directory = get_managed_dir()
        managed = load_managed_config()
        config = load_config_readonly()
        report = summarize(config, managed or {}, args.expect_mcp)
        report["managed_config_file_present"] = bool(
            directory and (Path(directory) / "config.yaml").is_file())
    except Exception:
        print(json.dumps({"scope": "CONFIG_ONLY", "status": "UNREADABLE"}))
        return 2
    print(json.dumps(report, sort_keys=True))
    return 0 if all(item["effective"] for item in report["expected"].values()) else 1


if __name__ == "__main__":
    raise SystemExit(main())
