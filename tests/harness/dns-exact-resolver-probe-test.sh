#!/usr/bin/env bash
# PLT-149: offline contract of scripts/plt149/check_resolver_nodata.py against a fake
# DNS server on an ephemeral localhost port. No cluster, no real DNS.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
python3 -I - "$repo_root/scripts/plt149/check_resolver_nodata.py" <<'PY'
import contextlib, importlib.util, io, socket, struct, sys, threading

spec = importlib.util.spec_from_file_location("probe", sys.argv[1])
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)

# name -> {qtype: [(rtype, rdata)]}; a name absent from the table answers NODATA.
ZONE = {}


def serve(sock):
    while True:
        msg, peer = sock.recvfrom(512)
        end = probe.skip_name(msg, 12)
        labels, off = [], 12
        while msg[off]:
            labels.append(msg[off + 1:off + 1 + msg[off]].decode())
            off += 1 + msg[off]
        qtype = struct.unpack(">H", msg[end:end + 2])[0]
        answers = ZONE.get(".".join(labels), {}).get(qtype, [])
        out = msg[:2] + struct.pack(">HHHHH", 0x8180, 1, len(answers), 0, 0) + msg[12:end + 4]
        for rtype, rdata in answers:
            out += b"\xc0\x0c" + struct.pack(">HHIH", rtype, 1, 5, len(rdata)) + rdata
        sock.sendto(out, peer)


sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.bind(("127.0.0.1", 0))
threading.Thread(target=serve, args=(sock,), daemon=True).start()
base = ["--server", "127.0.0.1", "--port", str(sock.getsockname()[1]), "--control", "",
        "--names", "app.example.test"]
vip = (1, socket.inet_aton(probe.VIP))
public = (1, socket.inet_aton("203.0.113.7"))


def check(label, zone, args, code, needle=""):
    ZONE.clear()
    ZONE.update(zone)
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        got = probe.main(base + args)
    if got != code or needle not in out.getvalue() + err.getvalue():
        sys.exit(f"DNS_EXACT_RESOLVER_PROBE_TEST=FAIL {label}: exit={got} {err.getvalue()}")


ok = {"app.example.test": {1: [vip]}}
check("delegated name passes", ok, ["--via-unifi"], 0, "PASS")
check("short TTL still fails without --via-unifi", ok, ["--skip-sentinel"], 1, "template TTL")
check("leaked AAAA fails", {"app.example.test": {1: [vip], 28: [(28, bytes(16))]}},
      ["--via-unifi"], 1, "AAAA")
check("name not delegated fails", {**ok, "plt149-probe.app.example.test": {1: [public]}},
      ["--via-unifi"], 1, "not delegated")
print("DNS_EXACT_RESOLVER_PROBE_TEST=PASS")
PY
