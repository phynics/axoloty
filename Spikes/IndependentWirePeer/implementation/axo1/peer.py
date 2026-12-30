"""Transport-free `axoloty/1` peer.

Every method takes the current time in milliseconds and returns a list of
Action. The peer reads no clock and touches no network. Action.kind is one of

  publish            send route + payload + attachment
  deliver            an inbound message for the application
  accept             an inbound message that changed state or renewed a lease only
  ignore, reject     an inbound message without effect, with a reason
  state              a local change: tracked, renewed, reannounced, expired, ...

`receive` always returns exactly one of deliver/accept/ignore/reject, first.
References such as I-25 point to INFERENCES.md.
"""

from dataclasses import dataclass, field
from uuid import UUID, uuid4

from . import checksum
from .cbor import MAX_PAYLOAD, WireError, encode
from .events import MAX_EPOCH, MAX_LEASE, MIN_LEASE, decode_event, lease_of
from .route import Route, build_route, check_segment, parse_live_key, parse_route

TOKEN_GRACE_MS = 2_500
DISCOVER_TIMEOUT_MS = 5_000  # I-53


@dataclass
class Action:
    kind: str
    name: str = ""
    data: dict = field(default_factory=dict)

    def __getitem__(self, key):
        return self.data[key]


@dataclass
class Entry:
    source: UUID
    object_id: UUID
    object: dict
    local: bool
    lease: int | None = None
    epoch: int | None = None
    last_seen: int = 0
    refresh_every: int = 0
    next_refresh: int = 0


@dataclass
class Request:
    deadline: int
    seen: set = field(default_factory=set)


def core_type_for(object_type):
    """I-09"""
    prefix, _, name = object_type.partition(".")
    return name if prefix == "coaty" and name else "CoatyObject"


def matches_discover(obj, object_id, query):
    """I-50: every present field must match."""
    return (
        ("externalId" not in query or query["externalId"] == obj.get("externalId"))
        and ("objectId" not in query or query["objectId"] == object_id)
        and ("objectTypes" not in query or obj.get("objectType") in query["objectTypes"])
        and ("coreTypes" not in query or obj.get("coreType") in query["coreTypes"])
    )


class Peer:
    def __init__(self, source, namespace, epoch, *, capacity=256, object_types=(), channels=(),
                 new_id=uuid4):
        if not 1 <= epoch <= MAX_EPOCH:
            raise ValueError("owner epoch out of range")
        self.source = source
        self.namespace = check_segment(namespace, "namespace")
        self.epoch = epoch
        self.object_types = set(object_types)
        self.channels = set(channels)
        self.new_id = new_id
        self.slots = [None] * capacity
        self.requests = {}
        self.token_losses = {}
        self.connected = False
        self.damaged = 0

    # --- table ------------------------------------------------------------

    def find(self, source, object_id):
        return next((e for e in self.slots if e and (e.source, e.object_id) == (source, object_id)), None)

    def peers(self):
        return [e for e in self.slots if e and not e.local]

    def locals(self):
        return [e for e in self.slots if e and e.local]

    def _remove(self, entry):
        self.slots[self.slots.index(entry)] = None

    def _state(self, name, entry, **more):
        return Action("state", name, {
            "source": str(entry.source), "objectId": str(entry.object_id),
            "objectType": entry.object.get("objectType"), "epoch": entry.epoch, "leaseMs": entry.lease,
            "observed": self._observes(entry.object), **more})

    def _observes(self, obj):
        return obj.get("objectType") in self.object_types

    # --- local operations ---------------------------------------------------

    def _publish(self, event, fields, name=None, by_object_type=False, correlation=None):
        route = build_route(Route(self.namespace, event, self.source, name, by_object_type, correlation))
        payload = encode(fields)
        if len(payload) > MAX_PAYLOAD:
            raise WireError("payloadExceedsLimit", str(len(payload)))
        return Action("publish", event, {
            "route": route, "payload": payload, "attachment": checksum.attachment_for(route, payload)})

    def _advertise_frames(self, entry):
        """Core route first, then the object-type route for a noncanonical type (I-61)."""
        fields = {"object": entry.object}
        if entry.lease is not None:
            fields |= {"leaseMs": entry.lease, "ownerEpoch": entry.epoch}
        core, kind = entry.object["coreType"], entry.object["objectType"]
        frames = [self._publish("ADV", fields, core)]
        if kind != f"coaty.{core}":
            frames.append(self._publish("ADV", fields, kind, by_object_type=True))
        return frames

    def advertise(self, now, obj, lease=None):
        """Own `obj` and announce it, now or when the transport is ready."""
        for name in ("objectType", "coreType", "name"):
            if not isinstance(obj.get(name), str):
                raise WireError("malformedPayload", name)
        if lease is not None and not MIN_LEASE <= lease <= MAX_LEASE:
            raise WireError("malformedPayload", "leaseMs")
        object_id = obj["objectId"]
        entry = Entry(self.source, object_id, obj, True, lease, self.epoch if lease else None, now)
        if lease:
            entry.refresh_every = int(lease / 4.5)  # I-29
            phase = checksum.crc32c(self.source.bytes + object_id.bytes) % entry.refresh_every  # I-30
            entry.next_refresh = now + (phase or entry.refresh_every)
        frames = self._advertise_frames(entry)  # all checks happen before the table changes
        actions = []
        held = self.find(self.source, object_id)
        if held:
            slot = self.slots.index(held)
        elif None in self.slots:
            slot = self.slots.index(None)
        else:
            victims = [e for e in self.slots if not e.local]
            if not victims:
                raise WireError("capacityExceeded")
            # Unleased first, then least recently heard; min keeps the lowest slot (I-39).
            victim = min(victims, key=lambda e: (e.lease is not None, e.last_seen if e.lease else 0))
            slot = self.slots.index(victim)
            actions.append(self._state("displaced", victim))
        self.slots[slot] = entry
        actions.append(self._state("owned", entry))
        return actions + (frames if self.connected else [])

    def deadvertise(self, now, object_ids):
        """Stop refreshing, then publish one Deadvertise."""
        held = [e for e in self.locals() if e.object_id in object_ids]
        if not held:
            raise WireError("malformedPayload", "no such local object")
        for entry in held:
            self._remove(entry)
        actions = [self._state("withdrawing", e, sent=self.connected) for e in held]
        if self.connected:
            actions.append(self._publish("DAD", {"objectIds": [e.object_id for e in held]}))
        return actions

    def publish_channel(self, now, channel, obj):
        frame = self._publish("CHN", {"object": obj}, channel)
        return [frame] if self.connected else []

    def start_discover(self, now, query, timeout=DISCOVER_TIMEOUT_MS):
        if not self.connected:
            return []
        correlation = str(self.new_id())
        frame = self._publish("DSC", query, correlation=correlation)
        self.requests[correlation] = Request(now + timeout)
        return [frame, Action("state", "discover-sent", {"correlation": correlation, "timeoutMs": timeout})]

    # --- transport edges ------------------------------------------------------

    def transport_ready(self, now):
        """Resume presence and announce all own objects again (I-31)."""
        if self.connected:
            return []
        self.connected = True
        actions = [Action("state", "connected", {"retained": len(self.peers())})]
        for entry in self.peers():
            entry.last_seen = now
        for entry in self.locals():
            actions += self._advertise_frames(entry)
        return actions

    def transport_lost(self, now):
        """Suspend presence: keep leased peers, drop unleased ones, end requests."""
        if not self.connected:
            return []
        self.connected = False
        self.token_losses.clear()  # I-23
        actions = [Action("state", "disconnected", {})]
        actions += [Action("state", "discover-dropped", {"correlation": c}) for c in self.requests]
        self.requests.clear()
        for entry in self.peers():
            if entry.lease is None:
                self._remove(entry)
                actions.append(self._state("discarded", entry))  # I-38
        return actions

    def token_event(self, now, key, alive):
        token = parse_live_key(self.namespace, key)
        if token is None:
            return [Action("ignore", "malformedLiveKey")]
        data = {"source": str(token[0]), "epoch": token[1]}
        if alive:
            returned = self.token_losses.pop(token, None) is not None
            return [Action("state", "token-returned" if returned else "token-seen", data)]
        if not self.connected:
            return [Action("ignore", "suspended", data)]
        self.token_losses.setdefault(token, now + TOKEN_GRACE_MS)
        return [Action("state", "token-lost", data)]

    def tick(self, now):
        actions = []
        if self.connected:
            gone = {t for t, end in self.token_losses.items() if now >= end}
            for token in gone:
                del self.token_losses[token]
            for entry in self.peers():
                if entry.lease is None:
                    continue
                by_token = (entry.source, entry.epoch) in gone  # I-25
                if by_token or now >= entry.last_seen + entry.lease:
                    self._remove(entry)
                    actions.append(self._state("expired", entry, cause="token" if by_token else "lease",
                                               silentMs=now - entry.last_seen))
        for entry in self.locals():
            if entry.lease and now >= entry.next_refresh:
                late = now - entry.next_refresh  # one frame, however many periods were missed
                entry.next_refresh += (late // entry.refresh_every + 1) * entry.refresh_every
                if self.connected:
                    actions += self._advertise_frames(entry)
        for correlation in [c for c, r in self.requests.items() if now >= r.deadline]:
            found = len(self.requests.pop(correlation).seen)
            actions.append(Action("state", "discover-ended", {"correlation": correlation, "resolved": found}))
        return actions

    # --- inbound ----------------------------------------------------------------

    def receive(self, now, route_text, payload, attachment=None):
        """Handle one message. A rejection changes no state (order of checks: I-15)."""
        try:
            if len(route_text.encode("utf-8")) > 256:
                raise WireError("routeTooLong")
            problem = checksum.problem_with(route_text, payload, attachment)
            if problem:
                self.damaged += 1
                raise WireError(problem)
            if not route_text.startswith("axoloty/1/"):
                return [Action("ignore", "foreignPrefix")]
            route = parse_route(route_text)
            if route.namespace != self.namespace:
                return [Action("ignore", "foreignNamespace")]  # I-11
            fields, event = decode_event(route.event, payload)
            handler = {"ADV": self._on_advertise, "DAD": self._on_deadvertise, "CHN": self._on_channel,
                       "DSC": self._on_discover, "RSV": self._on_resolve}.get(route.event)
            if handler is None:
                return [Action("ignore", "noRole")]
            return handler(now, route, fields, event)
        except WireError as error:
            return [Action("reject", error.reason, {"detail": error.detail})]

    def _on_advertise(self, now, route, fields, event):
        obj, object_id = event["object"], event["objectId"]
        if route.by_object_type:
            return [Action("ignore", "objectTypeRoute")]
        lease, epoch = lease_of(fields) or (None, None)
        held = self.find(route.source, object_id)
        if held and (held.local or (lease is None and held.lease is None)):
            return [Action("reject", "duplicate")]
        if held and lease is not None and held.epoch == epoch:
            held.last_seen, held.lease = now, lease  # I-33, I-34
            return [Action("accept", "renewed"), self._state("renewed", held)]

        entry = Entry(route.source, object_id, obj, False, lease, epoch, now)
        if held:
            self.slots[self.slots.index(held)] = entry
            state = self._state("reannounced", entry, previousEpoch=held.epoch)
        elif None in self.slots:
            self.slots[self.slots.index(None)] = entry
            state = self._state("tracked", entry)
        else:
            state = self._state("untracked", entry)
        if self._observes(obj):
            return [Action("deliver", "advertise", {"event": event}), state]
        return [Action("accept", "notObserved"), state]  # I-37

    def _on_deadvertise(self, now, route, fields, event):
        actions = [Action("deliver", "deadvertise", {"event": event})]
        for entry in self.peers():
            if entry.source == route.source and entry.object_id in event["objectIds"]:
                self._remove(entry)
                actions.append(self._state("withdrawn", entry))
        return actions

    def _on_channel(self, now, route, fields, event):
        if route.filter not in self.channels:
            return [Action("ignore", "notObserved")]
        return [Action("deliver", "channel", {"event": event, "source": str(route.source)})]

    def _on_discover(self, now, route, fields, event):
        if route.source == self.source:
            return [Action("ignore", "ownRequest")]
        found = [e for e in self.locals() if matches_discover(e.object, e.object_id, event)]
        if not found:
            return [Action("ignore", "noMatch")]
        return [Action("deliver", "discover", {"event": event})] + [
            self._publish("RSV", {"object": e.object}, correlation=route.correlation) for e in found]

    def _on_resolve(self, now, route, fields, event):
        request = self.requests.get(route.correlation)
        if request is None or now >= request.deadline:
            return [Action("reject", "correlationMismatch")]
        key = (route.source, event.get("objectId"))
        if key[1] is not None and key in request.seen:
            return [Action("ignore", "repeatedResolve")]  # I-54
        request.seen.add(key)
        return [Action("deliver", "resolve", {"event": event, "source": str(route.source)})]
