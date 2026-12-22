#!/usr/bin/env python3
"""Capture Falco synthétique (format scap 1.2) pour tests/harness/falco-alerting-contract-test.sh.

Un conteneur, un processus, un seul appel système : Falco la rejoue (engine.kind=replay) et le test
lit quelle règle part. Aucun droit noyau, aucun réseau. Usage : falco-capture.py CAS SORTIE [NAMESPACE] [options]
"""
import argparse
import json
import socket
import struct

CONTAINER = "0123456789ab" + "c" * 52
TOKEN = b"/var/run/secrets/kubernetes.io/serviceaccount/token\0"
CGROUPS = f"cpu=/kubepods/pod1/{CONTAINER}\0".encode()
TS = 1_700_000_000_000_000_000
EXECVE, OPENAT, DUP2, CONTAINER_JSON, SOCKET = 293, 307, 363, 324, 19


def block(kind, body):
    body += b"\0" * (-len(body) % 4)
    size = struct.pack("<I", len(body) + 12)
    return struct.pack("<I", kind) + size + body + size


def event(number, kind, *params):
    lens = b"".join(struct.pack("<H", len(p)) for p in params)
    data = lens + b"".join(params)
    header = struct.pack("<QQIHI", TS + number, 100, 26 + len(data), kind, len(params))
    return block(0x216, struct.pack("<H", 0) + header + data)


def text(value):
    raw = value.encode()
    return struct.pack("<H", len(raw)) + raw


def process(comm, path, pid, parent):
    argv = comm.encode() + b"\0"
    body = struct.pack("<5q", pid, pid, parent, pid, pid) + text(comm) + text(comm) + text(path)
    body += struct.pack("<H", len(argv)) + argv + text("/")
    body += struct.pack("<q6I2Q", 1024, 0, 0, 0, 1, 1, 0, 0, 0) + struct.pack("<H", 0)
    body += struct.pack("<2q", pid, pid) + struct.pack("<H", len(CGROUPS)) + CGROUPS + text("/")
    body += struct.pack("<QIIB3QB3QBBq", 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, pid)
    return block(0x215, struct.pack("<I", len(body) + 4) + body)


def tcp_socket(fd, client, server):
    host, port = server.split(":")
    addresses = socket.inet_aton(client) + socket.inet_aton(host)
    body = struct.pack("<qQB", fd, 1, 3) + addresses + struct.pack("<HHB", 40000, int(port), 1)
    return block(0x218, struct.pack("<Q", 100) + struct.pack("<I", len(body) + 4) + body)


def execve(comm, args, flags=0):
    zero32, zero64 = struct.pack("<I", 0), struct.pack("<Q", 0)
    pid, path = struct.pack("<q", 100), b"/bin/" + comm.encode() + b"\0"
    name, argv = comm.encode() + b"\0", b"".join(a.encode() + b"\0" for a in args)
    return event(2, EXECVE, zero64, name, argv, pid, pid, struct.pack("<q", 50), b"/\0", struct.pack("<Q", 1024),
                 zero64, zero64, zero32, zero32, zero32, name, CGROUPS, b"", zero32, pid, zero32, struct.pack("<I", flags), zero64,
                 zero64, zero64, struct.pack("<Q", 1), zero64, zero64, zero32, path, pid, zero32, path)


def container(namespace, name):
    labels = {"io.kubernetes.container.name": name, "io.kubernetes.pod.name": "essai", "io.kubernetes.pod.namespace": namespace,
              "io.kubernetes.pod.uid": "00000000-0000-0000-0000-000000000001"}
    info = {"type": 6, "id": CONTAINER[:12], "full_id": CONTAINER, "name": name, "image": "example/essai:1",
            "imagerepo": "example/essai", "imagetag": "1", "is_pod_sandbox": False, "labels": labels,
            "lookup_state": 1, "created_time": 1, "env": [], "port_mappings": [], "Mounts": []}
    payload = json.dumps({"container": info}).encode() + b"\0"
    header = struct.pack("<QQIHI", TS + 1, 100, 26 + 4 + len(payload), CONTAINER_JSON, 1)
    return block(0x221, struct.pack("<H", 0) + header + struct.pack("<I", len(payload)) + payload)


CASES = {
    # Socket copiée sur la sortie standard : shell relié au réseau, ou `echo > /dev/tcp/hote/port`.
    "stdout-socket": lambda: event(2, DUP2, *(struct.pack("<q", fd) for fd in (1, 5, 1))),
    # Contrôle négatif : la même copie vers un descripteur ordinaire.
    "other-fd-socket": lambda: event(2, DUP2, *(struct.pack("<q", fd) for fd in (7, 5, 7))),
    "token-read": lambda: event(2, OPENAT, struct.pack("<q", 9), struct.pack("<q", -100), TOKEN,
                                *(struct.pack("<I", v) for v in (1, 0, 0)), struct.pack("<Q", 1)),
    # 2 = PPM_EXE_UPPER_LAYER : le binaire n'est pas dans l'image du conteneur.
    "new-binary": lambda: execve("outil", ["outil"], flags=2),
    "miner": lambda: execve("xmrig", ["xmrig", "-o", "stratum+tcp://192.0.2.10:3333"]),
    "miner-upper-layer": lambda: execve("xmrig", ["xmrig", "-o", "stratum+tcp://192.0.2.10:3333"], flags=2),
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("case", choices=[*CASES, "raw-socket"])
    parser.add_argument("output")
    parser.add_argument("namespace", nargs="?", default="demo")
    parser.add_argument("--container", default="essai")
    parser.add_argument("--process")
    parser.add_argument("--exe")
    parser.add_argument("--parent", default="init")
    parser.add_argument("--client", default="10.244.0.5")
    parser.add_argument("--server", default="192.0.2.10:4444")
    args = parser.parse_args()
    name = args.process or ("cat" if args.case == "token-read" else "bash")
    if args.case == "raw-socket":
        # ping de busybox : socket(AF_INET, SOCK_RAW, ICMP), jamais connectee, puis dup2(5, 0).
        events = event(2, SOCKET, struct.pack("<q", 5), *(struct.pack("<I", v) for v in (2, 3, 1, 0)))
        events += event(3, DUP2, *(struct.pack("<q", fd) for fd in (0, 5, 0)))
    else:
        events = CASES[args.case]()
    with open(args.output, "wb") as capture:
        capture.write(block(0x0A0D0D0A, struct.pack("<IHHq", 0x1A2B3C4D, 1, 2, -1)))
        capture.write(block(0x201, struct.pack("<IQQ128s4Q", 1, 1 << 30, 1 << 22, b"essai", 0, 0, 0, 0)))
        capture.write(process(args.parent, "/bin/" + args.parent, 50, 1))
        capture.write(process(name, args.exe or "/bin/" + name, 100, 50))
        if args.case != "raw-socket":
            capture.write(tcp_socket(5, args.client, args.server))
        capture.write(container(args.namespace, args.container) + events)


if __name__ == "__main__":
    main()
