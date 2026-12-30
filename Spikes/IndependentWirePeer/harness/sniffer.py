"""Neutral capture of every axoloty/1 frame and liveliness token (#1386)."""
import json, sys, time, zenoh

endpoint, namespace, out, seconds = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])
log = open(out, "a", buffering=1)


def record(kind, sample):
    log.write(json.dumps({
        "wall_ms": int(time.time() * 1000), "kind": kind, "op": str(sample.kind),
        "route": str(sample.key_expr), "payload": sample.payload.to_bytes().hex(),
        "attachment": sample.attachment.to_bytes().hex() if sample.attachment else None,
    }) + "\n")


config = zenoh.Config()
config.insert_json5("mode", '"client"')
config.insert_json5("connect/endpoints", json.dumps([endpoint]))
config.insert_json5("scouting/multicast/enabled", "false")
with zenoh.open(config) as session:
    session.declare_subscriber(f"axoloty/1/{namespace}/**", lambda s: record("frame", s))
    session.liveliness().declare_subscriber(f"axoloty/1-live/{namespace}/**", lambda s: record("token", s), history=True)
    log.write(json.dumps({"wall_ms": int(time.time() * 1000), "kind": "ready"}) + "\n")
    time.sleep(seconds)
