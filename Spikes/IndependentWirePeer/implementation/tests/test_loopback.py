"""My own agents over real Zenoh sessions, in this process, on 127.0.0.1.

No router: one side listens in peer mode, the other is a client of it. A Zenoh
peer does not forward between its clients, so each test has two talking agents.
"""

import json
import os
import signal
import socket
import sys
import threading
import time
from uuid import UUID, uuid4

import pytest
import zenoh

from agent import client_config, main, make_agent, parse_args

KIND = "com.example.Device"


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def listener_config(port):
    config = zenoh.Config()
    config.insert_json5("mode", '"peer"')
    config.insert_json5("listen/endpoints", json.dumps([f"tcp/127.0.0.1:{port}"]))
    config.insert_json5("scouting/multicast/enabled", "false")
    config.insert_json5("scouting/gossip/enabled", "false")
    return config


class Running:
    def __init__(self, role, port, path, listen=False, *extra):
        argv = [role, "--endpoint", f"tcp/127.0.0.1:{port}", "--namespace", "loop", "--object-type", KIND,
                "--channel", "readings", "--journal", str(path), *extra]
        self.path = path
        self.agent = make_agent(parse_args(argv), (lambda: listener_config(port)) if listen else None)
        self.thread = threading.Thread(target=self.agent.run, daemon=True)
        self.thread.start()

    def records(self):
        return [json.loads(line) for line in self.path.read_text().splitlines()] if self.path.exists() else []

    def events(self, name):
        return [r for r in self.records() if r.get("event") == name]

    def wait_for(self, name, count=1, timeout=8):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if len(self.events(name)) >= count:
                return self.events(name)
            time.sleep(0.05)
        pytest.fail(f"no {name} x{count}; last: {[r.get('event') or r.get('reason') for r in self.records()][-15:]}")

    def stop(self):
        self.agent.stopping.set()
        self.thread.join(10)
        assert not self.thread.is_alive()

    def crash(self):
        """End without a Deadvertise."""
        self.agent.role.stop = lambda peer, now: []
        self.stop()


OBJECT = ["--object-id", str(UUID(int=1)), "--interval-ms", "100"]


def test_discovery_readings_and_withdrawal(tmp_path):
    port = free_port()
    provider = Running("provider", port, tmp_path / "p", True, *OBJECT)
    provider.wait_for("token-declared")
    observer = Running("observer", port, tmp_path / "o")
    try:
        observer.wait_for("discover-sent")
        observer.wait_for("reading", 5)
        accepted = [r for r in observer.records() if r["dir"] == "in" and r.get("reason") == "resolve"]
        assert len(accepted) == 1 and accepted[0]["decision"] == "deliver"
        assert accepted[0]["attachment"].startswith(b"AXC1".hex())
        assert accepted[0]["encoding"] == "application/cbor"
        assert observer.events("token-seen")
        assert all(r["missing"] == 0 for r in observer.events("reading"))
    finally:
        provider.stop()
        observer.stop()
    left = [r for r in observer.records() if r.get("reason") == "deadvertise"]
    assert len(left) == 1
    assert not [r for r in observer.records() if r.get("decision") == "reject"]


def test_token_loss_then_return_with_a_new_epoch(tmp_path):
    port = free_port()
    observer = Running("observer", port, tmp_path / "o", True)
    time.sleep(0.5)
    idle = zenoh.open(client_config(f"tcp/127.0.0.1:{port}"))  # keeps the observer linked
    try:
        source = ["--source-id", str(uuid4())]
        first = Running("provider", port, tmp_path / "p1", False, *OBJECT, *source, "--owner-epoch", "7")
        observer.wait_for("tracked")
        first.crash()
        [lost] = observer.wait_for("object-lost")
        [token] = observer.events("token-lost")
        assert lost["cause"] == "token" and 2_400 <= lost["monoMs"] - token["monoMs"] <= 2_900
        second = Running("provider", port, tmp_path / "p2", False, *OBJECT, *source, "--owner-epoch", "3")
        observer.wait_for("object-returned")
        second.stop()
        observer.wait_for("object-left")
    finally:
        idle.close()
        observer.stop()


def test_transport_reconnect(tmp_path):
    port = free_port()
    source = ["--source-id", str(uuid4())]
    first = Running("provider", port, tmp_path / "p1", True, *OBJECT, *source, "--owner-epoch", "7",
                    "--lease-ms", "2000")
    first.wait_for("token-declared")
    observer = Running("observer", port, tmp_path / "o")
    try:
        observer.wait_for("tracked")
        first.crash()
        observer.wait_for("disconnected")
        time.sleep(2.5)  # longer than the lease; presence is suspended
        assert not observer.events("object-lost")
        second = Running("provider", port, tmp_path / "p2", True, *OBJECT, *source, "--owner-epoch", "8",
                         "--lease-ms", "2000")
        observer.wait_for("connected", 2)
        observer.wait_for("reannounced")
        assert len(observer.events("discover-sent")) == 2 and not observer.events("object-lost")
        second.stop()
    finally:
        observer.stop()


def test_command_line_withdraws_on_sigterm(tmp_path, monkeypatch):
    """Run main() itself; the signal goes to this process."""
    port = free_port()
    observer = Running("observer", port, tmp_path / "o", True)
    old = {s: signal.getsignal(s) for s in (signal.SIGTERM, signal.SIGINT)}
    monkeypatch.setattr(sys, "argv", [
        "agent.py", "provider", "--endpoint", f"tcp/127.0.0.1:{port}", "--namespace", "loop", "--object-type", KIND,
        "--channel", "readings", "--journal", str(tmp_path / "p"), *OBJECT, "--duration-s", "10"])
    killer = threading.Timer(1.5, os.kill, (os.getpid(), signal.SIGTERM))
    killer.start()
    begin = time.monotonic()
    try:
        main()
        assert time.monotonic() - begin < 6
        observer.wait_for("object-left")
        assert not observer.events("object-lost")
    finally:
        killer.cancel()
        for name, handler in old.items():
            signal.signal(name, handler)
        observer.stop()
