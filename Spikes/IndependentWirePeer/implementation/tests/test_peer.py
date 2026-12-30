"""The state machine in simulated time: rules, then both roles end to end."""

from argparse import Namespace
from uuid import UUID

import pytest

from agent import Observer, Provider
from axo1.cbor import WireError, decode, encode
from axo1.checksum import attachment_for
from axo1.peer import Peer
from axo1.route import live_key, parse_route

A = UUID("aaaaaaaa-1111-4111-8111-111111111111")
B = UUID("bbbbbbbb-1111-4111-8111-111111111111")
KIND = "com.example.Device"


def uid(n):
    return UUID(int=n)


def make_object(object_id=uid(1), kind=KIND, **more):
    return {"objectId": object_id, "objectType": kind, "coreType": "CoatyObject", "name": "x", **more}


def watcher(**options):
    peer = Peer(B, "n", 1, object_types=[KIND], channels=["readings"], **options)
    peer.transport_ready(0)
    return peer


def adv(peer, now, object_id=uid(1), lease=None, epoch=None, source=A, filter=":CoatyObject", **fields):
    fields = {"object": make_object(object_id), **fields}
    if lease is not None:
        fields["leaseMs"] = lease
    if epoch is not None:
        fields["ownerEpoch"] = epoch
    return peer.receive(now, f"axoloty/1/n/ADV{filter}/{source}", encode(fields))


def names(actions):
    return [f"{a.kind}:{a.name}" for a in actions]


def test_announce_renew_expire_return():
    peer = watcher()
    assert names(adv(peer, 0, lease=1000, epoch=7)) == ["deliver:advertise", "state:tracked"]
    assert names(adv(peer, 900, lease=1000, epoch=7)) == ["accept:renewed", "state:renewed"]
    assert peer.tick(1899) == []
    [lost] = peer.tick(1900)
    assert (lost.name, lost["cause"], lost["silentMs"]) == ("expired", "lease", 1000)
    assert peer.tick(5000) == []
    assert names(adv(peer, 5000, lease=1000, epoch=7)) == ["deliver:advertise", "state:tracked"]


def test_renew_takes_the_new_lease():
    peer = watcher()
    adv(peer, 0, lease=1000, epoch=7)
    adv(peer, 500, lease=3000, epoch=7)
    assert peer.tick(3499) == [] and names(peer.tick(3500)) == ["state:expired"]


@pytest.mark.parametrize("first, second, expected", [
    ((1000, 7), (1000, 8), "state:reannounced"), ((1000, 7), (1000, 6), "state:reannounced"),
    ((1000, 7), (None, None), "state:reannounced"), ((None, None), (1000, 7), "state:reannounced"),
    ((None, None), (None, None), "reject:duplicate")])
def test_repeat_table(first, second, expected):
    peer = watcher()
    adv(peer, 0, lease=first[0], epoch=first[1])
    result = names(adv(peer, 1, lease=second[0], epoch=second[1]))
    assert result[-1] == expected
    assert len(peer.peers()) == 1
    if second[0] is None:
        assert peer.tick(10**9) == []


@pytest.mark.parametrize("lease, epoch", [
    (1000, None), (None, 7), (0, 7), (999, 7), (3_600_001, 7), (1000, 0), (1000, 2**31), (1000.0, 7), ("1000", 7),
    (-1, 7), (True, 7), (1000, 1.0)])
def test_bad_lease_changes_nothing(lease, epoch):
    peer = watcher()
    [result] = adv(peer, 0, lease=lease, epoch=epoch)
    assert (result.kind, result.name) == ("reject", "malformedPayload")
    assert peer.peers() == []


def test_lease_bounds_and_null():
    peer = watcher()
    assert adv(peer, 0, lease=3_600_000, epoch=2**31 - 1)[0].kind == "deliver"
    assert names(adv(peer, 0, uid(2), leaseMs=None, ownerEpoch=None)) == ["reject:malformedPayload"]


def test_object_type_route():
    peer = watcher()
    double = f"::{KIND}"
    assert names(adv(peer, 0, lease=1000, epoch=7, filter=double)) == ["ignore:objectTypeRoute"]
    assert peer.peers() == []
    adv(peer, 0, lease=1000, epoch=7)
    assert names(adv(peer, 900, lease=1000, epoch=7, filter=double)) == ["ignore:objectTypeRoute"]
    assert names(peer.tick(1000)) == ["state:expired"]
    assert names(adv(peer, 0, lease=5, epoch=7, filter=double)) == ["ignore:objectTypeRoute"]
    assert names(peer.receive(0, f"axoloty/1/n/ADV{double}/{A}", encode({"object": {}}))) == ["reject:malformedPayload"]


def test_other_types_are_tracked_but_not_delivered():
    peer = watcher()
    payload = encode({"object": make_object(kind="other"), "leaseMs": 1000, "ownerEpoch": 1})
    actions = peer.receive(0, f"axoloty/1/n/ADV:CoatyObject/{A}", payload)
    assert names(actions) == ["accept:notObserved", "state:tracked"]
    assert peer.tick(1000)[0]["observed"] is False


def test_inbound_deadvertise():
    peer = watcher()
    adv(peer, 0, uid(1), 1000, 7)
    adv(peer, 0, uid(2), 1000, 7)
    peer.advertise(0, make_object(uid(3)))

    def dad(source, *ids):
        return names(peer.receive(1, f"axoloty/1/n/DAD/{source}", encode({"objectIds": list(ids)})))

    assert dad(B, uid(1), uid(3)) == ["deliver:deadvertise"]  # another source removes nothing, nor an own echo
    assert dad(A, uid(9), "text", uid(1)) == ["deliver:deadvertise", "state:withdrawn"]
    assert dad(A) == ["deliver:deadvertise"]
    assert dad(A, "") == ["reject:malformedPayload"]
    assert [e.object_id for e in peer.peers()] == [uid(2)] and len(peer.locals()) == 1


def test_full_table():
    peer = watcher(capacity=2)
    adv(peer, 0, uid(1), 5000, 7)
    adv(peer, 10, uid(2), 5000, 7)
    for now in (20, 30):  # delivered each time, never tracked or expired
        assert names(adv(peer, now, uid(3), 5000, 7)) == ["deliver:advertise", "state:untracked"]
    assert names(adv(peer, 40, uid(3), 5, 7)) == ["reject:malformedPayload"]
    adv(peer, 50, uid(1), 5000, 7)
    displaced, *rest = peer.advertise(60, make_object(uid(8)))
    assert (displaced.name, displaced["objectId"]) == ("displaced", str(uid(2)))  # heard least recently
    assert names(rest) == ["state:owned", "publish:ADV", "publish:ADV"]
    peer.advertise(70, make_object(uid(9)))
    with pytest.raises(WireError, match="capacityExceeded"):
        peer.advertise(80, make_object(uid(10)))
    assert names(adv(peer, 90, uid(3), 5000, 7))[-1] == "state:untracked"
    assert len(peer.locals()) == 2


def test_local_object_takes_an_unleased_slot_first():
    peer = watcher(capacity=3)
    adv(peer, 0, uid(1), 5000, 7)
    adv(peer, 5, uid(2))
    adv(peer, 9, uid(3))
    assert peer.advertise(10, make_object(uid(8)))[0]["objectId"] == str(uid(2))


def test_own_advertise_and_echo():
    peer = Peer(A, "n", 7)
    assert names(peer.advertise(0, make_object(), 45_000)) == ["state:owned"]  # not connected yet
    connected, core, by_type = peer.transport_ready(5)
    assert core["route"] == f"axoloty/1/n/ADV:CoatyObject/{A}"
    assert by_type["route"] == f"axoloty/1/n/ADV::{KIND}/{A}"
    assert core["payload"] == by_type["payload"]
    assert core["attachment"] == attachment_for(core["route"], core["payload"])
    fields = decode(core["payload"])
    assert (fields["leaseMs"], fields["ownerEpoch"], fields["object"]["objectId"]) == (45_000, 7, uid(1))
    assert names(peer.receive(6, core["route"], core["payload"], core["attachment"])) == ["reject:duplicate"]
    assert names(peer.receive(6, by_type["route"], by_type["payload"], by_type["attachment"])) == ["ignore:objectTypeRoute"]


def test_canonical_object_uses_one_route():
    peer = Peer(A, "n", 7)
    peer.transport_ready(0)
    actions = peer.advertise(0, {**make_object(kind="coaty.IoSource"), "coreType": "IoSource"})
    assert [a["route"] for a in actions if a.kind == "publish"] == [f"axoloty/1/n/ADV:IoSource/{A}"]


def test_refresh_timing():
    peer = Peer(A, "n", 7)
    peer.transport_ready(0)
    first = next(a for a in peer.advertise(0, make_object(), 45_000) if a.kind == "publish")
    sent = [t for t in range(0, 60_000, 10) for a in peer.tick(t) if a.kind == "publish" and "::" not in a["route"]]
    assert 0 < sent[0] <= 10_000 and {b - a for a, b in zip(sent, sent[1:])} == {10_000}
    late = peer.tick(200_000)  # one frame after a stall
    assert names(late) == ["publish:ADV", "publish:ADV"] and late[0]["payload"] == first["payload"]
    peer.transport_lost(200_001)
    assert peer.tick(300_000) == []
    assert names(peer.transport_ready(300_001)) == ["state:connected", "publish:ADV", "publish:ADV"]
    withdrawn = peer.deadvertise(300_002, [uid(1)])
    assert names(withdrawn) == ["state:withdrawing", "publish:DAD"]
    assert withdrawn[1]["route"] == f"axoloty/1/n/DAD/{A}"
    assert decode(withdrawn[1]["payload"]) == {"objectIds": [uid(1)]}
    assert peer.tick(900_000) == []


def test_transport_loss_suspends_presence():
    peer = watcher()
    adv(peer, 0, uid(1), 1000, 7)
    adv(peer, 0, uid(2))
    assert names(peer.transport_lost(500)) == ["state:disconnected", "state:discarded"]
    assert peer.transport_lost(501) == [] and peer.tick(50_000) == []
    assert names(peer.transport_ready(60_000)) == ["state:connected"]
    assert peer.transport_ready(60_001) == []
    assert peer.tick(60_999) == [] and names(peer.tick(61_000)) == ["state:expired"]


def test_liveliness_token():
    peer = watcher()
    adv(peer, 0, uid(1), 45_000, 7)
    adv(peer, 0, uid(2), 45_000, 7)
    adv(peer, 0, uid(3), 45_000, 7, source=uid(77))
    peer.token_event(10, live_key("n", A, 6), False)  # another epoch
    assert peer.tick(5_000) == []
    peer.token_event(5_000, live_key("n", A, 7), False)
    peer.token_event(7_400, live_key("n", A, 7), True)  # back in time
    assert peer.tick(20_000) == []
    peer.token_event(20_000, live_key("n", A, 7), False)
    peer.token_event(21_000, live_key("n", A, 7), False)
    assert peer.tick(22_499) == []
    assert [(a.name, a["cause"]) for a in peer.tick(22_500)] == [("expired", "token")] * 2
    assert [e.object_id for e in peer.peers()] == [uid(3)]
    assert names(peer.token_event(0, "axoloty/1-live/n/x/7", False)) == ["ignore:malformedLiveKey"]


def test_token_loss_around_a_transport_loss():
    peer = watcher()
    adv(peer, 0, uid(1), 45_000, 7)
    peer.token_event(0, live_key("n", A, 7), False)
    peer.transport_lost(100)
    assert names(peer.token_event(200, live_key("n", A, 7), False)) == ["ignore:suspended"]
    peer.transport_ready(1_000)
    assert peer.tick(10_000) == [] and names(peer.tick(46_000)) == ["state:expired"]


def test_discover_matching():
    peer = Peer(A, "n", 7)
    peer.transport_ready(0)
    peer.advertise(0, make_object(externalId="e"))

    def ask(source=B, **query):
        return peer.receive(1, f"axoloty/1/n/DSC/{source}/c1", encode(query))

    for query in ({}, {"objectTypes": [KIND, "z"]}, {"coreTypes": ["CoatyObject"]}, {"objectId": str(uid(1))},
                  {"externalId": "e"}, {"objectTypes": [KIND], "coreTypes": ["CoatyObject"]}):
        deliver, answer = ask(**query)
        assert answer["route"] == f"axoloty/1/n/RSV/{A}/c1"
        assert decode(answer["payload"]) == {"object": make_object(externalId="e")}
    for query in ({"objectTypes": ["z"]}, {"objectTypes": []}, {"objectId": "x"}, {"externalId": "f"},
                  {"objectTypes": [KIND], "coreTypes": ["Sensor"]}):
        assert names(ask(**query)) == ["ignore:noMatch"]
    assert names(ask(source=A)) == ["ignore:ownRequest"]


def test_resolve_correlation():
    peer = watcher(new_id=iter([uid(100), uid(101)]).__next__)
    sent, _ = peer.start_discover(0, {"objectTypes": [KIND]})
    assert sent["route"] == f"axoloty/1/n/DSC/{B}/{uid(100)}"

    def answer(now, correlation, object_id=uid(1), source=A):
        return names(peer.receive(now, f"axoloty/1/n/RSV/{source}/{correlation}",
                                  encode({"object": make_object(object_id)})))

    assert answer(1, uid(100)) == ["deliver:resolve"]
    assert answer(2, uid(100)) == ["ignore:repeatedResolve"]
    assert answer(2, uid(100), uid(2)) == ["deliver:resolve"]
    assert answer(2, uid(100), source=uid(5)) == ["deliver:resolve"]
    assert answer(2, uid(9)) == ["reject:correlationMismatch"]
    assert peer.peers() == []  # a Resolve is not tracked (I-36)
    assert peer.tick(5_000)[0]["resolved"] == 3
    assert answer(5_001, uid(100)) == ["reject:correlationMismatch"]
    peer.start_discover(6_000, {})
    assert "state:discover-dropped" in names(peer.transport_lost(6_001))
    assert answer(6_002, uid(101)) == ["reject:correlationMismatch"]


def test_channel_and_other_families():
    peer = watcher()
    reading = encode({"object": {"sequence": 1}})
    assert names(peer.receive(0, f"axoloty/1/n/CHN:readings/{A}", reading)) == ["deliver:channel"]
    assert names(peer.receive(0, f"axoloty/1/n/CHN:other/{A}", reading)) == ["ignore:notObserved"]
    assert names(peer.receive(0, f"axoloty/1/n/QRY/{A}/c", encode({}))) == ["ignore:noRole"]
    assert names(peer.receive(0, f"axoloty/1/n/QRY/{A}/c", encode({"objectFilter": 1}))) == ["reject:malformedPayload"]
    assert names(peer.receive(0, f"axoloty/1/m/DAD/{A}", b"")) == ["ignore:foreignNamespace"]
    assert names(peer.receive(0, "other/key", b"", b"foreign")) == ["ignore:foreignPrefix"]


def test_damaged_messages_are_counted():
    peer = watcher()
    route = f"axoloty/1/n/CHN:readings/{A}"
    assert names(peer.receive(0, route, b"\xa0", attachment_for(route, b"\xa1"))) == ["reject:checksumMismatch"]
    assert names(peer.receive(0, route, b"\xa0", b"?")) == ["reject:foreignAttachment"]
    assert peer.damaged == 2
    assert names(peer.receive(0, route, b"\xa0", attachment_for(route, b"\xa0"))) == ["deliver:channel"]
    assert names(peer.receive(0, "axoloty/1/" + "x" * 250, b"")) == ["reject:routeTooLong"]


# --- both roles over a simulated network -------------------------------------


class Node:
    """A role and its peer, run like agent.py runs them, without Zenoh."""

    def __init__(self, role, peer, network):
        self.role, self.peer, self.network, self.events = role, peer, network, []
        self.alive = True
        self.do(role.start(peer, network.now))

    def do(self, actions):
        for action in actions:
            if action.kind == "publish":
                self.network.frames.append((action["route"], action["payload"], action["attachment"]))
            else:
                self.events.append((self.network.now, action.kind, action.name, action.data))
            self.do(self.role.handle(action))

    def link(self, up):
        if up:
            self.do(self.peer.transport_ready(self.network.now))
            self.do(self.role.connected(self.peer, self.network.now))
        else:
            self.do(self.peer.transport_lost(self.network.now))

    def seen(self, name, since=0):
        return [e for e in self.events if e[2] == name and e[0] >= since]


class Network:
    def __init__(self):
        self.now, self.frames, self.nodes, self.log = 0, [], [], []

    def add(self, role, peer):
        node = Node(role, peer, self)
        self.nodes.append(node)
        node.link(True)
        return node

    def deliver(self):
        while self.frames:
            frame = self.frames.pop(0)
            self.log.append((self.now, frame[0]))
            for node in self.nodes:
                if node.alive and node.peer.connected:
                    node.do(node.peer.receive(self.now, *frame))

    def run(self, ms, step=50):
        for _ in range(ms // step):
            self.deliver()
            self.now += step
            for node in self.nodes:
                if node.alive:
                    node.do(node.peer.tick(self.now))
                    node.do(node.role.tick(node.peer, self.now))
        self.deliver()

    def token(self, node, alive):
        for other in self.nodes:
            if other is not node and other.alive:
                other.do(other.peer.token_event(self.now, live_key("n", node.peer.source, node.peer.epoch), alive))


def provider(epoch=7, lease=9_000):
    options = Namespace(object_id=uid(1), object_type=KIND, core_type=None, name="p", channel="readings",
                        interval_ms=500, lease_ms=lease)
    return Provider(options), Peer(A, "n", epoch)


def observer():
    role = Observer(Namespace(object_type=KIND, channel="readings"))
    return role, Peer(B, "n", 1, object_types=role.object_types, channels=role.channels)


def test_late_observer_discovers_then_tracks_and_reads():
    net = Network()
    net.add(*provider())
    net.run(100)
    watch = net.add(*observer())
    net.run(100)
    assert len(watch.seen("resolve")) == 1 and watch.seen("tracked") == []
    net.run(10_000)
    assert len(watch.seen("tracked")) == 1 and len(watch.seen("renewed")) >= 3
    readings = [e[3]["sequence"] for e in watch.seen("reading")]
    assert len(readings) >= 19 and readings == list(range(readings[0], readings[0] + len(readings)))
    assert not [e for e in watch.events if e[1] == "reject"]


def test_silent_loss_and_restart_with_a_new_epoch():
    net = Network()
    watch = net.add(*observer())
    first = net.add(*provider(7))
    net.run(5_000)
    first.alive = False
    stop = net.now
    net.run(9_100)
    [lost] = watch.seen("object-lost")
    assert lost[3]["cause"] == "lease" and 7_000 <= lost[0] - stop <= 9_050
    net.add(*provider(8))
    net.run(200)
    assert len(watch.seen("object-returned")) == 1
    assert watch.peer.peers()[0].epoch == 8


def test_restart_inside_the_lease():
    net = Network()
    watch = net.add(*observer())
    first = net.add(*provider(7))
    net.run(1_000)
    first.alive = False
    net.add(*provider(8))
    net.run(1_000)
    [again] = watch.seen("reannounced")
    assert (again[3]["previousEpoch"], again[3]["epoch"]) == (7, 8)
    net.token(first, False)  # the late loss of the old token ends nothing
    net.run(12_000)
    assert watch.seen("object-lost") == [] and len(watch.seen("advertise")) == 2


def test_token_loss_is_faster_than_the_lease():
    net = Network()
    watch = net.add(*observer())
    first = net.add(*provider(7, lease=45_000))
    net.run(1_000)
    first.alive = False
    net.token(first, False)
    net.run(3_000)
    [lost] = watch.seen("object-lost")
    assert lost[3]["cause"] == "token" and lost[0] == 3_500


def test_clean_withdrawal():
    net = Network()
    watch = net.add(*observer())
    first = net.add(*provider())
    net.run(1_000)
    first.do(first.role.stop(first.peer, net.now))
    net.deliver()
    first.alive = False
    net.token(first, False)
    net.run(20_000)
    assert len(watch.seen("object-left")) == 1 and watch.seen("object-lost") == []
    assert parse_route(net.log[-1][1]).event == "DAD"


def test_observer_reconnect():
    net = Network()
    watch = net.add(*observer())
    net.add(*provider())
    net.run(2_000)
    watch.link(False)
    net.run(30_000)  # longer than the lease
    assert watch.seen("object-lost") == []
    back = net.now
    watch.link(True)
    net.run(5_000)
    assert len(watch.seen("discover-sent")) == 2 and len(watch.seen("resolve", back)) == 1
    assert watch.seen("object-lost") == [] and watch.seen("tracked", back) == [] and watch.seen("renewed", back)


def test_provider_reconnect_inside_and_beyond_the_lease():
    net = Network()
    watch = net.add(*observer())
    first = net.add(*provider())
    net.run(2_000)
    first.link(False)
    sent = first.role.sequence
    net.run(3_000)
    assert first.role.sequence == sent
    first.link(True)
    net.run(500)
    assert watch.seen("object-lost") == [] and len(watch.seen("advertise")) == 1
    first.link(False)
    net.run(12_000)
    assert len(watch.seen("object-lost")) == 1
    first.link(True)
    net.run(500)
    assert len(watch.seen("object-returned")) == 1
    assert all(e[3]["missing"] == 0 for e in watch.seen("reading"))
