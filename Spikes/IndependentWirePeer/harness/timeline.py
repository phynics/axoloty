"""Prints one merged, compressed timeline per scenario: marks, wire capture and both peers' logs."""
import json, os, pathlib, sys

def rows(path, who):
    for line in open(path, errors="replace"):
        try: r = json.loads(line)
        except ValueError:
            if line.strip(): yield None, who, "RAW " + line.strip()[:160]
            continue
        if isinstance(r, dict) and "wallMs" in r: r["wall_ms"] = r["wallMs"]
        if not isinstance(r, dict) or "wall_ms" not in r: continue
        if who == "wire":
            text = r["kind"] + " " + r.get("op", "").replace("SampleKind.", "") + " " + r.get("route", "").split("/", 3)[-1] if r["kind"] != "ready" else "ready"
            text += "" if r.get("attachment") or r["kind"] != "frame" else " NO-ATTACHMENT"
        elif who == "MARK": text = "**** " + r["mark"]
        else:
            text = " ".join(str(r[k])[:150] for k in ("event", "state", "decision", "reason", "direction", "route", "tracked", "receipt", "answered", "detail", "object") if r.get(k) not in (None, ""))
        yield r["wall_ms"], who, text

for d in map(pathlib.Path, sys.argv[1:]):
    print(f"\n######## {d.name}")
    items = []
    for f in sorted(d.glob("*")):
        who = {"capture": "wire", "marks": "MARK"}.get(f.stem, f.stem)
        if f.suffix == ".jsonl" or f.suffix == ".log" and f.stem not in ("router", "sniffer"): items += rows(f, who)
    raw = [i for i in items if i[0] is None]
    items = sorted((i for i in items if i[0]), key=lambda i: i[0])
    if os.environ.get("BRIEF"):
        # Keep the first refresh, reading and self-delivery only; drop bookkeeping.
        seen, kept = set(), []
        for t, who, text in items:
            if who == "MARK": seen.clear()
            if "requestAccepted" in text or "capabilities" in text: continue
            key = (who, " ".join(text.split()[:3])[:48].rstrip("0123456789"))
            if key in seen: continue
            seen.add(key); kept.append((t, who, text))
        items = kept
    start, last, count = items[0][0], None, 0
    for t, who, text in items + [(None, None, None)]:
        key = (who, "".join(c for c in text if not c.isdigit()) if text else None)
        if key == last: count += 1; continue
        if count: print(f"{'':9} ... {count} more like it")
        if text is None: break
        print(f"{(t-start)/1000:8.2f}s {who:11} {text}")
        last, count = key, 0
    for _, who, text in raw[:8]: print("     raw", who, text)
