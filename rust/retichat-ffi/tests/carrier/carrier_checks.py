#!/usr/bin/env python3
"""Stage 3 of app-links APPS-NEW-PROTOCOL-PLAN.md on a private network:
LXMF-rust's router through this binding's RFed carrier, on the held link that
says hello, against a node of RFed's standard (RFed-python).

> See DESIGN_PRINCIPLES.md — must be considered on every reply.

Two clients (examples/carrier_check.rs), X and Y, each an LXMF client as the
app runs one, and a node of the standard, all joined to one stock Reticulum
transport (rnsd) on 127.0.0.1, with configs of the run's own and no
AutoInterface. Nothing reaches outside the machine.

    carrier_checks.py --client BIN --rfed-python DIR --python PY --rnsd RNSD --run DIR [--port N]

Exit 0 only if every check passes. Waits are a test's bounds: each outcome
is decided by its own event.
"""

import argparse
import json
import os
import socket
import subprocess
import sys
import threading
import time

BOUND = 60.0


class Child:
    def __init__(self, name, cmd, run, cwd=None, commands=False):
        self.name = name
        self.log = open(os.path.join(run, f"{name}.log"), "w", encoding="utf-8")
        self.proc = subprocess.Popen(cmd, cwd=cwd, text=True, bufsize=1, stdin=subprocess.PIPE if commands else subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.lines, self.events = [], []
        self.more = threading.Condition()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stdout:
            self.log.write(line)
            self.log.flush()
            with self.more:
                self.lines.append(line)
                if line.startswith("@@"):
                    try:
                        self.events.append(json.loads(line[2:]))
                    except ValueError:
                        self.events.append({"event": "unparsed", "line": line})
                self.more.notify_all()

    def mark(self):
        with self.more:
            return len(self.events)

    def wait(self, test, since=0, bound=BOUND):
        end = time.time() + bound
        with self.more:
            while True:
                for event in self.events[since:]:
                    if test(event):
                        return event
                left = end - time.time()
                if left <= 0:
                    return None
                self.more.wait(left)

    def wait_line(self, text, bound=BOUND):
        end = time.time() + bound
        with self.more:
            while True:
                if any(text in line for line in self.lines):
                    return True
                left = end - time.time()
                if left <= 0:
                    return False
                self.more.wait(left)

    def send(self, command):
        since = self.mark()
        self.proc.stdin.write(command + "\n")
        self.proc.stdin.flush()
        return since

    def stop(self):
        if self.proc.poll() is None:
            try:
                if self.proc.stdin:
                    self.proc.stdin.write("QUIT\n")
                    self.proc.stdin.flush()
                self.proc.wait(5)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.terminate()
                try:
                    self.proc.wait(5)
                except subprocess.TimeoutExpired:
                    self.proc.kill()


def rns_config(path, port, transport):
    os.makedirs(path, exist_ok=True)
    iface = (f"type = TCPServerInterface\n    listen_ip = 127.0.0.1\n    listen_port = {port}" if transport else
             f"type = TCPClientInterface\n    target_host = 127.0.0.1\n    target_port = {port}")
    with open(os.path.join(path, "config"), "w") as f:
        f.write(f"""[reticulum]
  enable_transport = {'Yes' if transport else 'No'}
  share_instance = No
  panic_on_interface_error = Yes
  discover_interfaces = No
  respond_to_probes = No

[logging]
  loglevel = 4

[interfaces]
  [[stage3]]
    {iface}
    enabled = Yes
""")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--client", required=True)
    p.add_argument("--rfed-python", required=True)
    p.add_argument("--python", required=True)
    p.add_argument("--rnsd", required=True)
    p.add_argument("--run", required=True)
    p.add_argument("--port", type=int, default=47420)
    a = p.parse_args()
    os.makedirs(a.run)
    with socket.socket() as s:
        try:
            s.bind(("127.0.0.1", a.port))
        except OSError:
            sys.exit(f"port {a.port} on 127.0.0.1 is taken")
    results, children = [], []

    def check(section, what, ok, detail=None):
        results.append(bool(ok))
        print(f"{'PASS' if ok else 'FAIL'}  §{section}  {what}" + (f"  [{detail}]" if not ok and detail is not None else ""), flush=True)
        return ok

    try:
        rns_config(os.path.join(a.run, "hub"), a.port, True)
        children.append(Child("hub", [a.rnsd, "--config", os.path.join(a.run, "hub")], a.run))
        end = time.time() + 30
        while time.time() < end:
            with socket.socket() as s:
                if s.connect_ex(("127.0.0.1", a.port)) == 0:
                    break
            time.sleep(0.1)
        node_dir = os.path.join(a.run, "node")
        os.makedirs(node_dir)
        node_id = subprocess.run([a.python, "-c", "import sys, RNS; i = RNS.Identity(); i.to_file(sys.argv[1]); print(i.hash.hex())",
                                  os.path.join(node_dir, "identity")], capture_output=True, text=True, check=True).stdout.split()[-1]
        rns_config(os.path.join(node_dir, "rns"), a.port, False)
        with open(os.path.join(node_dir, "config"), "w") as f:
            f.write("[node]\nname = stage3\n")
        node = Child("node", [a.python, "-u", "-m", "rfed", "--config", node_dir, "--rnsconfig", os.path.join(node_dir, "rns")],
                     a.run, cwd=a.rfed_python)
        children.append(node)
        if not check("-", "the node of the standard is up", node.wait_line("is up")):
            return 1
        clients = {}
        for name in ("X", "Y"):
            cfg = os.path.join(a.run, name, "rns")
            rns_config(cfg, a.port, False)
            c = Child(name, [a.client, cfg, os.path.join(a.run, name, "state"), node_id], a.run, commands=True)
            children.append(c)
            ready = c.wait(lambda e: e.get("event") == "ready")
            if not check("-", f"client {name} is up: an LXMF client with the RFed carrier", ready, c.lines[-5:]):
                return 1
            c.delivery = ready["delivery"]
            clients[name] = c
        X, Y = clients["X"], clients["Y"]
        for c in (X, Y):
            since = c.send("OPEN")
            hello = c.wait(lambda e: e.get("event") == "hello", since)
            active = c.wait(lambda e: e.get("event") == "status" and e.get("active"), since)
            check("3.1", f"{c.name}'s held link says hello and comes up", hello and hello["answer"].get("ok") and active, hello)

        since = Y.send("ANNOUNCE")
        Y.wait(lambda e: e.get("event") == "announced", since)
        since = Y.send("CLOSE")
        Y.wait(lambda e: e.get("event") == "closed", since)
        time.sleep(1.0)     # test pacing: the close reaches the node before the upload

        since = X.send("TERMS")
        terms = X.wait(lambda e: e.get("event") == "terms", since, bound=100)
        check("8", "X learns LXMF's terms at the node from its lxmf.propagation announce", terms and terms.get("ok"), terms)
        since = X.send(f"SEND {Y.delivery} carried one")
        sent = X.wait(lambda e: e.get("event") == "sent", since, bound=120)
        check("8", "X's router uploads a PROPAGATED message on the carrier, and the node's [true] makes it SENT",
              sent and sent.get("ok"), sent)

        since = Y.send("OPEN")
        hello = Y.wait(lambda e: e.get("event") == "hello", since)
        Y.wait(lambda e: e.get("event") == "status" and e.get("active"), since)
        check("3.2", "Y's hello says LXMF holds one message for it", hello and hello["answer"].get("lxmf_held") == 1, hello)
        since = Y.send("SYNC")
        got = Y.wait(lambda e: e.get("event") == "delivered" and e.get("content") == "carried one", since)
        check("8", "Y's router collects it with its get on the carrier and takes it in", got, Y.events[-4:])
        synced = Y.wait(lambda e: e.get("event") == "synced", since)
        check("8", "Y's router ends its sync", synced, Y.events[-3:])

        since = Y.mark()
        sent = X.wait(lambda e: e.get("event") == "sent", X.send(f"SEND {Y.delivery} carried two"), bound=120)
        check("8", "a second upload on X's carrier: SENT", sent and sent.get("ok"), sent)
        push = Y.wait(lambda e: e.get("event") == "push" and e.get("kept"), since)
        got = Y.wait(lambda e: e.get("event") == "delivered" and e.get("content") == "carried two", since)
        check("8", "Y, holding its link, is pushed it, and its router takes it in", push and got, Y.events[-4:])
        took = [e.get("took") for e in X.events if e.get("event") == "sent" and e.get("took") is not None]
        print(f"      note: each upload's time, its stamp included: {took}", flush=True)
        panics = [l for c in (X, Y) for l in c.lines if "VIOLATION" in l or "panicked" in l]
        check("DP §1", "no §1 assertion fired in either client", not panics, panics[:3])
    finally:
        for child in reversed(children):
            child.stop()
        print(f"\n{sum(results)} of {len(results)} checks passed; logs in {a.run}", flush=True)
    return 0 if results and all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
