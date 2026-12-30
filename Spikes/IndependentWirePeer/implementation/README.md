# Clean-room `axoloty/1` peer

Written from the protocol documents only. Every guess is in `INFERENCES.md`. It
has not been tested against any other implementation.

| File | Content |
|---|---|
| `axo1/cbor.py` | deterministic writer and strict reader |
| `axo1/route.py` | routes and liveliness keys |
| `axo1/checksum.py` | the `AXC1` attachment |
| `axo1/events.py` | envelope checks for all families |
| `axo1/peer.py` | the state machine, without clock or network |
| `agent.py` | the Zenoh client with `provider` and `observer` |

## Install and test

```sh
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
.venv/bin/python -m pytest tests
```

`tests/test_loopback.py` opens Zenoh sessions on 127.0.0.1 only. The golden tests
read `../inputs`.

## Run

```sh
.venv/bin/python agent.py provider --endpoint tcp/HOST:7447 --namespace NAME \
  --object-id UUID --object-type com.example.Device --channel readings \
  --interval-ms 1000 --lease-ms 45000 --journal provider.jsonl
.venv/bin/python agent.py observer --endpoint tcp/HOST:7447 --namespace NAME \
  --object-type com.example.Device --channel readings --journal observer.jsonl
```

`--source-id`, `--owner-epoch` (provider) and `--duration-s` are optional. The
provider also has `--core-type` and `--name`. SIGTERM withdraws the object.

A journal line has `monoMs`, `wallMs` and `dir` (`in`, `out` or `state`). For
messages it adds `route`, `payload`, `attachment`, `decision` and `reason`; for
state changes `event` and its data. Reports for an operator are `object-lost`,
`object-returned`, `object-left` and `reading`.
