#!/usr/bin/env python3
"""A thin Zenoh client around axo1.peer.Peer: `provider` and `observer`.

All protocol decisions are in Peer. This file owns the clock, the session, the
subscriptions, the application data and the journal.
"""

import argparse
import json
import queue
import secrets
import signal
import sys
import threading
import time
from uuid import UUID, uuid4

import zenoh

from axo1.peer import Action, Peer, core_type_for
from axo1.route import LIVE_PREFIX, MAX_EPOCH, PREFIX, live_key

POLL_S = 0.05
LINK_POLL_MS = 100  # I-19
FLUSH_S = 0.2  # I-62


def monotonic_ms():
    return time.monotonic_ns() // 1_000_000


def client_config(endpoint):
    config = zenoh.Config()
    config.insert_json5("mode", '"client"')
    config.insert_json5("connect/endpoints", json.dumps([endpoint]))
    config.insert_json5("connect/timeout_ms", "2000")
    config.insert_json5("scouting/multicast/enabled", "false")
    config.insert_json5("scouting/gossip/enabled", "false")
    return config


def jsonable(value):
    if isinstance(value, dict):
        return {str(k): jsonable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [jsonable(v) for v in value]
    if isinstance(value, bytes):
        return value.hex()
    if value is None or isinstance(value, (bool, int, float, str)):
        return value
    return str(value)


class Journal:
    def __init__(self, path):
        self.file = open(path, "a", encoding="utf-8") if path else sys.stdout

    def write(self, direction, **fields):
        record = {"monoMs": monotonic_ms(), "wallMs": time.time_ns() // 1_000_000, "dir": direction}
        record |= {k: jsonable(v) for k, v in fields.items() if v is not None}
        self.file.write(json.dumps(record, ensure_ascii=False) + "\n")
        self.file.flush()


class Provider:
    """Owns one object and publishes one numbered reading per interval."""

    def __init__(self, options):
        self.options = options
        self.object = {
            "objectId": options.object_id, "objectType": options.object_type,
            "coreType": options.core_type or core_type_for(options.object_type), "name": options.name}
        self.sequence = 0
        self.next_reading = 0
        self.has_token = True
        self.object_types, self.channels = (), ()

    def start(self, peer, now):
        return peer.advertise(now, self.object, self.options.lease_ms)

    def connected(self, peer, now):
        self.next_reading = max(self.next_reading, now)
        return []

    def tick(self, peer, now):
        if not peer.connected or now < self.next_reading:
            return []
        self.next_reading += self.options.interval_ms * (1 + (now - self.next_reading) // self.options.interval_ms)
        self.sequence += 1
        reading = {  # I-45
            "objectId": uuid4(), "objectType": self.options.object_type + ".Reading", "coreType": "CoatyObject",
            "name": f"Reading {self.sequence}", "sequence": self.sequence, "value": 20 + self.sequence % 10 / 2}
        return peer.publish_channel(now, self.options.channel, reading) + [
            Action("state", "reading-sent", {"sequence": self.sequence})]

    def handle(self, action):
        return []

    def stop(self, peer, now):
        return peer.deadvertise(now, [self.options.object_id])


class Observer:
    """Watches one object type and one channel, and reports loss and return."""

    def __init__(self, options):
        self.has_token = False  # I-27
        self.object_types, self.channels = (options.object_type,), (options.channel,)
        self.lost = set()
        self.last_sequence = {}

    def start(self, peer, now):
        return []

    def connected(self, peer, now):
        return peer.start_discover(now, {"objectTypes": list(self.object_types)})  # I-51

    def tick(self, peer, now):
        return []

    def handle(self, action):
        """Derive application reports from one peer action."""
        if action.kind == "state" and action.data.get("observed"):
            key = (action["source"], action["objectId"])
            if action.name == "expired":
                self.lost.add(key)
                return [Action("state", "object-lost", {"source": key[0], "objectId": key[1], "cause": action["cause"]})]
            if action.name == "withdrawn":
                self.lost.discard(key)
                return [Action("state", "object-left", {"source": key[0], "objectId": key[1]})]
            if action.name in ("tracked", "untracked") and key in self.lost:
                self.lost.discard(key)
                return [Action("state", "object-returned", {"source": key[0], "objectId": key[1]})]
        if action.kind == "deliver" and action.name == "channel":
            objects = [action["event"].get("object")] + action["event"].get("objects", [])
            return [self._reading(action["source"], o) for o in objects if o is not None]
        return []

    def _reading(self, source, obj):
        sequence = obj.get("sequence")
        if not isinstance(sequence, int) or isinstance(sequence, bool):
            return Action("state", "reading", {"source": source, "object": obj})
        last = self.last_sequence.get(source)
        self.last_sequence[source] = sequence
        missing = sequence - last - 1 if last is not None and sequence > last else 0
        return Action("state", "reading", {"source": source, "sequence": sequence, "missing": missing, "object": obj})

    def stop(self, peer, now):
        return []


class Agent:
    def __init__(self, role, peer, journal, config):
        self.role, self.peer, self.journal, self.config = role, peer, journal, config
        self.inbox = queue.SimpleQueue()
        self.stopping = threading.Event()
        self.session = None
        self.declared = []

    # Zenoh callbacks run on foreign threads, so they only queue.
    def _on_sample(self, sample):
        self.inbox.put(("sample", str(sample.key_expr), bytes(sample.payload),
                        None if sample.attachment is None else bytes(sample.attachment),
                        sample.kind == zenoh.SampleKind.PUT, str(sample.encoding)))

    def _on_token(self, sample):
        self.inbox.put(("token", str(sample.key_expr), sample.kind == zenoh.SampleKind.PUT))

    def _declare(self):
        """Subscriptions first, then the token, then (in run) the first Advertise (I-20)."""
        base = f"{PREFIX}{self.peer.namespace}"
        self.declared = [
            self.session.declare_subscriber(f"{base}/*/*", self._on_sample),
            self.session.declare_subscriber(f"{base}/*/*/*", self._on_sample),
            self.session.liveliness().declare_subscriber(
                f"{LIVE_PREFIX}{self.peer.namespace}/*/*", self._on_token, history=True)]
        if self.role.has_token:
            key = live_key(self.peer.namespace, self.peer.source, self.peer.epoch)
            self.declared.append(self.session.liveliness().declare_token(key))
            self.journal.write("state", event="token-declared", route=key)

    def _perform(self, actions):
        for action in actions:
            if action.kind == "publish":
                self._publish(action)
            elif action.kind == "state":
                self.journal.write("state", event=action.name, **action.data)
            self._perform(self.role.handle(action))

    def _publish(self, action):
        error = None
        try:
            self.session.put(action["route"], action["payload"], encoding=zenoh.Encoding.APPLICATION_CBOR,
                             attachment=action["attachment"], congestion_control=zenoh.CongestionControl.DROP)
        except zenoh.ZError as problem:
            error = str(problem)
        self.journal.write("out", route=action["route"], payload=action["payload"], attachment=action["attachment"],
                           decision="failed" if error else "publish", reason=error)

    def _handle_inbox(self):
        while True:
            try:
                item = self.inbox.get_nowait()
            except queue.Empty:
                return
            now = monotonic_ms()
            if item[0] == "token":
                _, key, alive = item
                actions = self.peer.token_event(now, key, alive)
                payload = attachment = encoding = None
            else:
                _, key, payload, attachment, is_put, encoding = item
                actions = (self.peer.receive(now, key, payload, attachment) if is_put
                           else [Action("ignore", "zenohDelete")])  # I-18
            first = actions[0]
            decision = "accept" if first.kind == "state" else first.kind
            self.journal.write("in", route=key, payload=payload, attachment=attachment, encoding=encoding,
                               decision=decision, reason=first.name or None, detail=first.data.get("detail") or None)
            self._perform(actions)

    def _linked(self):
        return bool(self.session.info.transports())

    def _open(self):
        try:
            self.session = zenoh.open(self.config())
        except zenoh.ZError as problem:
            self.journal.write("state", event="open-failed", reason=str(problem))
            self.stopping.wait(0.5)
            return
        self._declare()

    def run(self, duration_s=None):
        begin = monotonic_ms()
        end = begin + duration_s * 1000 if duration_s else None
        next_link_check = 0
        self.journal.write("state", event="started", source=self.peer.source, namespace=self.peer.namespace,
                           ownerEpoch=self.peer.epoch if self.role.has_token else None)
        self._perform(self.role.start(self.peer, begin))
        while not self.stopping.is_set() and (end is None or monotonic_ms() < end):
            if self.session is None:
                self._open()
                continue
            now = monotonic_ms()
            if now >= next_link_check:
                next_link_check = now + LINK_POLL_MS
                linked = self._linked()
                if linked and not self.peer.connected:
                    self._perform(self.peer.transport_ready(now))
                    self._perform(self.role.connected(self.peer, now))
                elif not linked:
                    self._perform(self.peer.transport_lost(now))
            self._handle_inbox()
            now = monotonic_ms()
            self._perform(self.peer.tick(now))
            self._perform(self.role.tick(self.peer, now))
            self.stopping.wait(POLL_S)
        self._perform(self.role.stop(self.peer, monotonic_ms()))
        if self.session is not None:
            time.sleep(FLUSH_S)
            for declared in reversed(self.declared):  # the token goes first
                declared.undeclare()
            self.session.close()
        self.journal.write("state", event="stopped", damaged=self.peer.damaged)


def make_agent(options, config=None):
    epoch = getattr(options, "owner_epoch", None) or secrets.randbelow(MAX_EPOCH) + 1  # I-28
    role = Provider(options) if options.role == "provider" else Observer(options)
    peer = Peer(options.source_id, options.namespace, epoch, object_types=role.object_types, channels=role.channels)
    return Agent(role, peer, Journal(options.journal), config or (lambda: client_config(options.endpoint)))


def parse_args(argv=None):
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--endpoint", required=True, help="tcp/HOST:PORT of a Zenoh router (client mode)")
    common.add_argument("--namespace", required=True)
    common.add_argument("--source-id", type=UUID, default=None, help="default: a random UUID")
    common.add_argument("--journal", help="JSON Lines file; default: standard output")
    common.add_argument("--duration-s", type=float)
    common.add_argument("--object-type", required=True)
    common.add_argument("--channel", required=True)
    parser = argparse.ArgumentParser(description=__doc__)
    roles = parser.add_subparsers(dest="role", required=True)
    provider = roles.add_parser("provider", parents=[common])
    provider.add_argument("--object-id", type=UUID, required=True)
    provider.add_argument("--core-type", help="default: CoatyObject, or X for the object type coaty.X")
    provider.add_argument("--name", default="Clean-room provider")
    provider.add_argument("--interval-ms", type=int, default=1000)
    provider.add_argument("--lease-ms", type=int, default=45_000)
    provider.add_argument("--owner-epoch", type=int)
    roles.add_parser("observer", parents=[common])
    options = parser.parse_args(argv)
    options.source_id = options.source_id or uuid4()
    return options


def main():
    options = parse_args()
    agent = make_agent(options)
    for name in (signal.SIGTERM, signal.SIGINT):
        signal.signal(name, lambda *_: agent.stopping.set())
    agent.run(options.duration_s)


if __name__ == "__main__":
    main()
