"""Sends the same edge-case frames to the independent and the released peer and compares verdicts (#1386)."""
import json, pathlib, sys, time, uuid
import zenoh
sys.argv = [sys.argv[0], *sys.argv[1:]]
HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "implementation"))
from axo1.checksum import attachment_for
import run_live as live


def head(major, n):
    for limit, info in ((24, None), (1 << 8, 24), (1 << 16, 25), (1 << 32, 26), (1 << 64, 27)):
        if n < limit:
            return bytes([major << 5 | (n if info is None else info)]) + (b"" if info is None else n.to_bytes(1 << (info - 24), "big"))


class Raw(bytes):
    pass


def enc(v):
    if isinstance(v, Raw): return bytes(v)
    if v is None: return b"\xf6"
    if isinstance(v, uuid.UUID): return b"\xd8\x25\x50" + v.bytes
    if isinstance(v, int): return head(0, v) if v >= 0 else head(1, -1 - v)
    if isinstance(v, str): return head(3, len(v.encode())) + v.encode()
    if isinstance(v, list): return head(4, len(v)) + b"".join(map(enc, v))
    if isinstance(v, tuple): return head(5, len(v)) + b"".join(enc(k) + enc(x) for k, x in v)   # given order
    return head(5, len(v)) + b"".join(k + x for k, x in sorted((enc(k), enc(x)) for k, x in v.items()))


def nest(depth):   # `depth` arrays around a number
    return Raw(b"\x81" * depth + b"\x00")


T, CH = live.TYPE, live.CHANNEL
PROBES = []          # (guess, title, family, source, correlation, payload, attachment mode, marker)


def probe(guess, title, family, build, source=None, correlation=None, attach="good"):
    marker = uuid.uuid4()
    source = source or str(uuid.uuid4())
    PROBES.append((guess, title, family, source, correlation, enc(build(marker)), attach, marker))


def obj(m, **extra): return {"objectId": m, "coreType": "CoatyObject", "objectType": T, "name": "probe", **extra}
def adv(m, **extra): return {"object": obj(m), "leaseMs": 60000, "ownerEpoch": 7, **extra}
def chn(m, **extra): return {"object": {"objectId": m, "coreType": "CoatyObject", "objectType": T, "name": "p", **extra}}


ADV, CHN = "ADV:CoatyObject", "CHN:" + CH
probe("control", "plain leased Advertise", ADV, adv)
probe("control", "plain Channel", CHN, chn)
probe("I-01", "Channel with a correlation ID", CHN, chn, correlation=str(uuid.uuid4()))
probe("I-03", "uppercase source ID in the route", ADV, adv, source=str(uuid.uuid4()).upper())
probe("I-03", "source ID that is no UUID", ADV, adv, source="not-a-uuid")
probe("I-07", "core route with a second colon", "ADV:CoatyObject:x", adv)
probe("I-10", "route core type differs from payload", "ADV:Device", adv)
probe("I-10", "object without coreType", ADV, lambda m: {"object": {"objectId": m, "objectType": T, "name": "p"}})
probe("I-14", "empty attachment", CHN, chn, attach="empty")
probe("I-14", "4-byte attachment", CHN, chn, attach="short")
probe("I-14", "wrong checksum", CHN, chn, attach="bad")
probe("I-14", "no attachment", CHN, chn, attach="none")
probe("I-12", "checksum with reserved bytes", CHN, chn, attach="extended")
probe("I-41", "leaseMs null", ADV, lambda m: adv(m, leaseMs=None))
probe("I-41", "both lease fields null", ADV, lambda m: adv(m, leaseMs=None, ownerEpoch=None))
probe("I-41", "leaseMs without ownerEpoch", ADV, lambda m: {"object": obj(m), "leaseMs": 60000})
probe("I-41", "leaseMs 999", ADV, lambda m: adv(m, leaseMs=999))
probe("I-42", "Advertise privateData null", ADV, lambda m: adv(m, privateData=None))
probe("I-42", "Channel privateData null", CHN, lambda m: {**chn(m), "privateData": None})
probe("I-42", "Channel objects null", CHN, lambda m: {**chn(m), "objects": None})
probe("I-43", "Channel object without objectId", CHN, lambda m: {"object": {"name": str(m)}})
probe("I-46", "UUID text for objectId", ADV, lambda m: {**adv(m), "object": {**obj(m), "objectId": str(m), "tag": m}})
probe("I-48", "uppercase UUID text for objectId", ADV, lambda m: {**adv(m), "object": {**obj(m), "objectId": str(m).upper(), "tag": m}})
probe("C-02", "Advertise without objectId", ADV, lambda m: {"object": {"objectType": T, "coreType": "CoatyObject", "name": "p", "tag": m}})
probe("I-49", "Deadvertise of a non-UUID string", "DAD", lambda m: {"objectIds": [str(m) + "-x", m]})
probe("I-49", "Deadvertise with an empty string", "DAD", lambda m: {"objectIds": ["", m]})
probe("I-56", "integer key in a nested map", CHN, lambda m: chn(m, extra={5: 1}))
probe("I-56", "byte-string key in a nested map", CHN, lambda m: chn(m, extra=(( Raw(b"\x41\x01"), 1),)))
probe("I-56", "array key in a nested map", CHN, lambda m: chn(m, extra=((Raw(b"\x81\x01"), 1),)))
probe("I-56", "duplicate nested text key", CHN, lambda m: chn(m, extra=(("a", 1), ("a", 2))))
probe("I-56", "integer key in the root map", CHN, lambda m: {**chn(m), 5: 1})
probe("I-57", "unsorted root map", ADV, lambda m: (("ownerEpoch", 7), ("object", obj(m)), ("leaseMs", 60000)))
probe("I-59", "tag 1 around text", CHN, lambda m: chn(m, extra=Raw(b"\xc1" + enc("x"))))
probe("I-59", "tag 1 around a number", CHN, lambda m: chn(m, extra=Raw(b"\xc1\x1a\x60\x00\x00\x00")))
probe("I-59", "tag 37 around 4 bytes", CHN, lambda m: chn(m, extra=Raw(b"\xd8\x25\x44abcd")))
probe("I-59", "tag 2 (bignum)", CHN, lambda m: chn(m, extra=Raw(b"\xc2\x41\x01")))
probe("I-59", "integer 2^64-1", CHN, lambda m: chn(m, extra=2**64 - 1))
probe("I-59", "integer -2^64", CHN, lambda m: chn(m, extra=-2**64))
probe("I-60", "half-precision float", CHN, lambda m: chn(m, extra=Raw(b"\xf9\x3e\x00")))
probe("I-58", "simple value undefined", CHN, lambda m: chn(m, extra=Raw(b"\xf7")))
probe("I-58", "non-minimal integer", CHN, lambda m: chn(m, extra=Raw(b"\x18\x01")))
probe("I-58", "indefinite-length array", CHN, lambda m: chn(m, extra=Raw(b"\x9f\x01\xff")))
probe("I-58", "trailing byte", CHN, lambda m: Raw(enc(chn(m)) + b"\x00"))
probe("bounds", "nesting of 32 levels", CHN, lambda m: chn(m, extra=nest(30)))
probe("bounds", "nesting of 33 levels", CHN, lambda m: chn(m, extra=nest(31)))
probe("bounds", "24 root keys", CHN, lambda m: {**chn(m), **{f"k{i:02}": 1 for i in range(23)}})
probe("bounds", "25 root keys", CHN, lambda m: {**chn(m), **{f"k{i:02}": 1 for i in range(24)}})
D = "DSC"
corr = lambda: str(uuid.uuid4())
probe("I-50", "Discover by type", D, lambda m: {"objectTypes": [T], "externalId": str(m)}, correlation=corr())
probe("I-50", "Discover by type only (list twice)", D, lambda m: {"objectTypes": [T, T, str(m)]}, correlation=corr())
probe("I-50", "Discover by core type", D, lambda m: {"coreTypes": ["CoatyObject", str(m)]}, correlation=corr())
probe("I-50", "Discover with both type lists", D, lambda m: {"objectTypes": [T, str(m)], "coreTypes": ["CoatyObject"]}, correlation=corr())
probe("I-47", "Discover objectId as tag 37", D, lambda m: {"objectId": m, "objectTypes": [T]}, correlation=corr())
probe("I-47", "Discover objectId non-UUID text", D, lambda m: {"objectId": "x" + str(m), "objectTypes": [T]}, correlation=corr())
probe("I-42", "Discover externalId null", D, lambda m: {"externalId": None, "objectTypes": [T, str(m)]}, correlation=corr())
probe("I-04", "Discover correlation ID that is no UUID", D, lambda m: {"objectTypes": [T, str(m)]}, correlation="request-1")
probe("I-04", "Discover uppercase correlation ID", D, lambda m: {"objectTypes": [T, str(m)]}, correlation=corr().upper())
probe("I-01", "Discover without a correlation ID", D, lambda m: {"objectTypes": [T, str(m)]})


def attachment(mode, route, payload):
    good = attachment_for(route, payload)
    return {"good": good, "none": None, "empty": b"", "short": b"AXC1", "bad": good[:7] + bytes([good[7] ^ 1]),
            "extended": attachment_for(route, payload, b"future")}[mode]


def main(out):
    trial = live.Trial(out)
    try:
        trial.router(); trial.sniff(); trial.wait_frame("ready", "", 0)
        base = trial.common
        trial.agent("py-observer", live.AGENT, "observer", *base(live.OBSERVER), "--journal", trial.dir / "py-observer.jsonl")
        trial.agent("py-provider", live.AGENT, "provider", *base(live.PROVIDER), "--object-id", live.OBJECT, "--interval-ms", "60000",
                    "--lease-ms", "60000", "--owner-epoch", 5, "--journal", trial.dir / "py-provider.jsonl")
        exe = "/workspace/.build/trial/swift/out/Products/Debug-linux-x86_64/WireTrialPeer"
        S_OBS, S_PRO = "dddddddd-0000-4000-8000-000000000004", "eeeeeeee-0000-4000-8000-000000000005"
        trial.docker("sw-observer", exe, "observer", *base(S_OBS), "--lease-ms", "60000")
        trial.docker("sw-provider", exe, "provider", *base(S_PRO), "--object-id", "eeeeeeee-0000-4000-8000-000000000006", "--interval-ms", "60000", "--lease-ms", "60000")
        for f, s in (("DSC", live.OBSERVER), ("ADV:", live.PROVIDER), ("DSC", S_OBS), ("ADV:", S_PRO)): trial.wait_frame(f, s, 0)
        time.sleep(1)
        config = zenoh.Config()
        config.insert_json5("mode", '"client"')
        config.insert_json5("connect/endpoints", json.dumps([f"tcp/127.0.0.1:{trial.port}"]))
        config.insert_json5("scouting/multicast/enabled", "false")
        with zenoh.open(config) as session:
            time.sleep(0.5)
            root = f"axoloty/1/{trial.namespace}/"
            put = lambda route, payload, a: session.put(route, payload, **({} if a is None else {"attachment": a}))
            for guess, title, family, source, correlation, payload, mode, marker in PROBES:
                route = root + family + "/" + source + ("/" + correlation if correlation else "")
                put(route, payload, attachment(mode, route, payload))
                time.sleep(0.04)
            # Sequences on one object: the verdict is how often each observer reports it.
            def frames(name, source, steps):
                for payload in steps:
                    p, r = enc(payload), root + ADV + "/" + source
                    put(r, p, attachment_for(r, p)); time.sleep(0.15)
                sequences.append((name, source, live.time.time()))
            sequences = []
            a = lambda s, m, e, l=60000: {"object": obj(m), "leaseMs": l, "ownerEpoch": e}
            m = [uuid.uuid4() for _ in range(6)]; s = [str(uuid.uuid4()) for _ in range(6)]
            frames("I-34 same epoch, other leaseMs", s[0], [a(0, m[0], 7), a(0, m[0], 7, 30000)])
            frames("I-28 lower epoch", s[1], [a(0, m[1], 7), a(0, m[1], 3)])
            frames("I-35 unleased repeat", s[2], [{"object": obj(m[2])}] * 2)
            frames("I-35 leased, then unleased", s[3], [a(0, m[3], 7), {"object": obj(m[3])}])
            live_key = lambda src, epoch: f"axoloty/1-live/{trial.namespace}/{src}/{epoch}"
            t1 = session.liveliness().declare_token(live_key(s[4], 7)); t2 = session.liveliness().declare_token(live_key(s[5].upper(), 7))
            frames("I-25 token lost, refresh within 2.5 s", s[4], [a(0, m[4], 7)])
            frames("I-22 uppercase token lost", s[5], [a(0, m[5], 7)])
            time.sleep(0.3); t1.undeclare(); t2.undeclare(); time.sleep(1)
            frames("refresh", s[4], [a(0, m[4], 7)])
            time.sleep(3)
        json.dump([[g, t, f, s_, c, p.hex(), a_, str(k)] for g, t, f, s_, c, p, a_, k in PROBES], open(trial.dir / "probes.json", "w"))
        json.dump([[n, src] for n, src, _ in sequences if n != "refresh"], open(trial.dir / "sequences.json", "w"))
        time.sleep(1)
    finally:
        trial.close()


def report(d):
    d = pathlib.Path(d)
    rows = lambda p: [json.loads(l) for l in open(p) if l.startswith("{")]
    pyo, pyp, swo, swp = (rows(d / n) for n in ("py-observer.jsonl", "py-provider.jsonl", "sw-observer.log", "sw-provider.log"))
    cap = [r for r in rows(d / "capture.jsonl") if r["kind"] == "frame"]
    differ = 0
    for guess, title, family, source, correlation, payload, mode, marker in json.load(open(d / "probes.json")):
        seen = any(r["payload"] == payload and r["route"].split("/")[4:5] == [source] for r in cap)
        if family == "DSC":
            py = [r for r in pyp if r.get("dir") == "in" and r.get("payload") == payload]
            pv = f"{py[0]['decision']}:{py[0]['reason']}" if py else "nothing"
            answered = lambda who: any("/RSV/" + who in r["route"] and correlation and r["route"].endswith("/" + correlation) for r in cap)
            pa, sa = answered(live.PROVIDER), answered("eeeeeeee-0000-4000-8000-000000000005")
            sv = "to application" if any(r["event"] == "discover-received" and r["payload"] == payload for r in swp) else "not delivered"
            same = pa == sa
            print(f"{'same  ' if same else 'DIFFER'} {guess:8} {title:42} independent: {'answers' if pa else 'silent'} ({pv}) | released: {'answers' if sa else 'silent'} ({sv}){'' if seen else '  [not on wire]'}")
        else:
            py = [r for r in pyo if r.get("dir") == "in" and r.get("payload") == payload]
            pd = any(r["decision"] == "deliver" for r in py)
            sd = any(r.get("payload") == payload for r in swo)
            same = pd == sd
            print(f"{'same  ' if same else 'DIFFER'} {guess:8} {title:42} independent: {'delivers' if pd else 'refuses'} ({py[0]['reason'] if py else 'nothing'}) | released: {'delivers' if sd else 'refuses'}{'' if seen else '  [not on wire]'}")
        differ += not same
    for name, source in json.load(open(d / "sequences.json")):
        key = source.lower()
        p = [r.get("event") or r.get("reason") for r in pyo if (r.get("dir") == "state" and r.get("source") == key and r.get("event") in ("expired", "object-lost")) or (r.get("dir") == "in" and key in r.get("route", "") and r.get("decision") == "deliver")]
        w = [r["event"] for r in swo if r.get("source") == key]
        print("sequence", name, "| independent:", p, "| released:", w)
    print("frames that differ:", differ)


if __name__ == "__main__":
    if sys.argv[1] == "report": report(sys.argv[2])
    else:
        live.OUT = pathlib.Path(sys.argv[1]).resolve()
        main("probe"); report(live.OUT / "probe")
