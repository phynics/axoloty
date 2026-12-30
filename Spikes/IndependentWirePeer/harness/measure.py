"""Same measurements for every run, from the neutral capture and the observer's own log."""
import json, pathlib, re, sys, uuid

PROV, OBJ = "aaaaaaaa-0000-4000-8000-000000000001", "cccccccc-0000-4000-8000-000000000003"
load = lambda p: [r for r in (json.loads(l) for l in open(p) if l.startswith("{")) if isinstance(r, dict)]
SEQ = re.compile(r"6873657175656e6365(18..|19....|[01].)")   # "sequence" then a CBOR uint


def seq(payload):
    m = SEQ.search(payload)
    if not m: return None
    v = m[1]
    return int(v[2:], 16) if len(v) > 2 else int(v, 16)


def observer(d):
    """Normalised (ms, what) reports, whichever implementation observed."""
    out = []
    if (d / "observer.jsonl").exists():
        for r in load(d / "observer.jsonl"):
            t, e, fam = r["wallMs"], r.get("event"), r.get("route", "").split("/")[3:4]
            if r["dir"] == "state" and e: out.append((t, e, r))
            elif r["dir"] == "in": out.append((t, "in:" + (fam[0] if fam else "?") + ":" + str(r.get("decision")) + ":" + str(r.get("reason")), r))
    else:
        for r in load(d / "observer.log"): out.append((r["wall_ms"], r["event"], r))
    return out


for run in sys.argv[1:]:
    d = pathlib.Path(run)
    cap = [r for r in load(d / "capture.jsonl") if r["kind"] != "ready"]
    marks = {}
    for m in load(d / "marks.jsonl"): marks.setdefault(m["mark"], m["wall_ms"])
    obs, py = observer(d), (d / "observer.jsonl").exists()
    pf = [r for r in cap if r["kind"] == "frame" and PROV in r["route"]]
    fam = lambda r: r["route"].split("/")[3]
    line = [f"{d.name:13}"]
    wire = [seq(r["payload"]) for r in pf if fam(r).startswith("CHN")]
    got = [r for t, e, r in obs if (e.startswith("in:CHN") and ":deliver:" in e if py else e == "channel")]
    line.append(f"readings {len(got)}/{len(wire)}")
    lost = [t for t, e, r in obs if e in (("object-lost",) if py else ("expired",))]
    back = [t for t, e, r in obs if e in ("object-returned",) or (not py and e == "advertise")]
    left = [t for t, e, r in obs if e in ("object-left", "deadvertise")]
    token = [r["wall_ms"] for r in cap if r["kind"] == "token" and r["op"].endswith("DELETE") and PROV in r["route"]]
    if "provider killed" in marks:
        k = marks["provider killed"]
        lastadv = max(r["wall_ms"] for r in pf if fam(r) == "ADV:CoatyObject" and r["wall_ms"] < k + 300)
        line.append(f"loss: token {[t-k for t in token if t < k+3000]} lease-end {lastadv+6000-k} reported {[t-k for t in lost]}")
        adv2 = next(r["wall_ms"] for r in pf if fam(r) == "ADV:CoatyObject" and r["wall_ms"] > k + 3000)
        line.append(f"return after new ADV {[t-adv2 for t in back if t > k+3000]}")
    if "router killed" in marks:
        k, u = marks["router killed"], marks["router restarted"]
        after = [r for r in pf if r["wall_ms"] > u]
        first = lambda f: next((r["wall_ms"] - u for r in after if fam(r).startswith(f)), None)
        line.append(f"lost {[t-k for t in lost]} back {[t-u for t in back if t > k]} first ADV {first('ADV:CoatyObject')} CHN {first('CHN')} RSV {first('RSV')} after router up")
    s = marks["provider asked to stop"]
    line.append(f"withdrawn {[t-s for t in left]}")
    adv = [r["wall_ms"] for r in pf if fam(r) == "ADV:CoatyObject"]
    gaps = sorted(b - a for a, b in zip(adv, adv[1:]) if b - a < 5000)
    line.append(f"refresh median {gaps[len(gaps)//2] if gaps else None}")
    print("  |  ".join(line))
    if py:
        odd = {}
        for t, e, r in obs:
            if e.startswith("in:"): odd[e] = odd.get(e, 0) + 1
        print("              python decisions:", odd)
