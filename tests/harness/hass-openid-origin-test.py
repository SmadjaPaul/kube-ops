#!/usr/bin/env python3
"""Exerce _async_validate_client du ui_views.py amont, sans Home Assistant.

Le fichier amont est analyse, et seuls les drapeaux de signature et la fonction
de validation sont executes, avec un faux module indieauth.
"""

import ast
import asyncio
import inspect
import sys
from pathlib import Path
from types import SimpleNamespace

WANTED = {
    "_VERIFY_REDIRECT_ALLOWS_LOOPBACK",
    "_VERIFY_NEEDS_REQUEST_ORIGIN",
    "_uses_pkce",
    "_async_validate_client",
}


class CurrentIndieauth:
    """Signatures de HA 2026.11 et 2026.12."""

    calls: list = []

    def verify_client_id(self, client_id, *, request_scheme, request_netloc):
        self.calls.append((request_scheme, request_netloc))
        return True

    async def verify_redirect_uri(
        self, hass, client_id, redirect_uri, *,
        allow_loopback_port_change=False, request_scheme, request_netloc,
    ):
        self.calls.append((request_scheme, request_netloc))
        return True


class LegacyIndieauth:
    """Signatures d'avant HA 2026.11."""

    calls: list = []

    def verify_client_id(self, client_id):
        self.calls.append(())
        return True

    async def verify_redirect_uri(self, hass, client_id, redirect_uri):
        self.calls.append(())
        return True


def load(source: str, indieauth):
    nodes = [
        node
        for node in ast.parse(source).body
        if (isinstance(node, ast.Assign) and node.targets[0].id in WANTED)
        or (isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name in WANTED)
    ]
    assert len(nodes) == len(WANTED), "fonction ou drapeau absent du fichier amont"
    future = ast.ImportFrom(module="__future__", names=[ast.alias(name="annotations")], level=0)
    module = ast.fix_missing_locations(ast.Module(body=[future, *nodes], type_ignores=[]))
    namespace = {"inspect": inspect, "indieauth": indieauth}
    exec(compile(module, "ui_views.py", "exec"), namespace)
    return namespace["_async_validate_client"]


def main() -> None:
    source = Path(sys.argv[1]).read_text(encoding="utf-8")
    request = SimpleNamespace(scheme="https", host="ha.example.test")
    params = {"client_id": "https://ha.example.test/", "redirect_uri": "https://ha.example.test/cb"}
    for indieauth, expected in (
        (CurrentIndieauth(), [("https", "ha.example.test")] * 2),
        (LegacyIndieauth(), [()] * 2),
    ):
        validate = load(source, indieauth)
        assert asyncio.run(validate(None, request, params)) is None
        assert indieauth.calls == expected, indieauth.calls
    assert source.count("_async_validate_client(self.hass, request, params)") >= 1
    print("hass-openid-origin-test: PASS")


if __name__ == "__main__":
    main()
