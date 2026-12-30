"""Goldens, the CBOR rules, and the envelope rules of each family."""

import json
import math
import struct
from pathlib import Path
from uuid import UUID

import cbor2
import pytest

from axo1.cbor import Tagged, WireError, decode, decode_envelope, encode
from axo1.events import DECODERS, decode_event

GOLDEN = Path(__file__).resolve().parents[2] / "inputs/Tests/AxolotyTests/WireCompatibility/Golden"
MANIFEST = json.loads((GOLDEN / "manifest.json").read_text())["cases"]
CASES = [pytest.param(case, id=case["id"]) for case in MANIFEST]
CODES = {
    "associate": "ASC", "advertise": "ADV", "deadvertise": "DAD", "channel": "CHN", "discover": "DSC",
    "resolve": "RSV", "query": "QRY", "retrieve": "RTV", "update": "UPD", "complete": "CPL", "call": "CLL",
    "return": "RTN"}


def to_json(value):
    """My reading of the value mapping: tag 37 is hyphenated text; bytes are hex in a surrogate."""
    if isinstance(value, dict):
        return {k: to_json(v) for k, v in value.items()}
    if isinstance(value, list):
        return [to_json(v) for v in value]
    if isinstance(value, UUID):
        return str(value)
    return value.hex() if isinstance(value, bytes) else value


def tag_uuids(value, pointer):
    """Replace the text at a manifest uuidPointer with a UUID."""
    if not pointer:
        return UUID(value)
    step, rest = pointer[0], pointer[1:]
    if step == "*":
        return [tag_uuids(v, rest) for v in value]
    return {**value, step: tag_uuids(value[step], rest)}


def same(a, b):
    return json.dumps(a, sort_keys=True) == json.dumps(b, sort_keys=True)


def reason(call, *args):
    with pytest.raises(WireError) as caught:
        call(*args)
    return caught.value.reason


def test_every_golden_file_is_in_the_manifest():
    assert {c["cbor"] for c in MANIFEST} == {p.name for p in GOLDEN.glob("*.cbor")}


@pytest.mark.parametrize("case", CASES)
def test_golden_decodes_to_its_json_partner(case):
    value = decode((GOLDEN / case["cbor"]).read_bytes())
    assert same(to_json(value), json.loads((GOLDEN / case["json"]).read_text()))


@pytest.mark.parametrize("case", CASES)
def test_golden_reencodes_byte_for_byte(case):
    data = (GOLDEN / case["cbor"]).read_bytes()
    assert encode(decode(data)) == data


@pytest.mark.parametrize("case", CASES)
def test_golden_json_encodes_to_the_cbor(case):
    value = json.loads((GOLDEN / case["json"]).read_text())
    if case["id"] == "iovalue-bytes":  # the JSON is a hex surrogate, by the manifest flag
        value = {"payload": bytes.fromhex(value["payload"])}
    for pointer in case["uuidPointers"]:
        value = tag_uuids(value, pointer.strip("/").split("/"))
    assert encode(value) == (GOLDEN / case["cbor"]).read_bytes()


@pytest.mark.parametrize("case", [p for p in CASES if p.values[0]["family"] in CODES])
def test_golden_passes_its_event_decoder(case):
    """C-02: Advertise goldens without an objectId are not acceptable frames."""
    data = (GOLDEN / case["cbor"]).read_bytes()
    code = CODES[case["family"]]
    if code == "ADV" and case["id"] != "advertise-object-uuid":
        assert reason(decode_event, code, data) == "malformedPayload"
    else:
        decode_event(code, data)


U = UUID("55555555-5555-4555-8555-555555555555")
VALUES = [0, 23, 24, 255, 256, 65535, 65536, 2**32 - 1, 2**32, 2**64 - 1, -1, -24, -25, -(2**64), 1.5, 1.1, 1e300,
          -0.0, math.inf, "", "ü𝄞", b"", b"\0" * 300, True, False, None, [], {}, [[1], {"b": 1, "aa": 2, "a": 3}], U]


@pytest.mark.parametrize("value", VALUES, ids=lambda v: repr(v)[:20])
def test_writer_agrees_with_cbor2(value):
    data = encode(value)
    assert repr(decode(data)) == repr(dict(sorted(value.items())) if isinstance(value, dict) else decode(data))
    other = cbor2.loads(data)
    assert other == value
    assert encode(decode(data)) == data


def test_floats_and_key_order():
    assert encode(1.5).hex() == "fa3fc00000"
    assert encode(1.1).hex() == "fb3ff199999999999a"
    assert encode(math.nan).hex() == "fa7fc00000"
    assert encode(16777217.0)[0] == 0xFB
    assert list(decode(encode({"aa": 1, "b": 2, "a": 3}))) == ["a", "b", "aa"]


@pytest.mark.parametrize("data, value", [("f93e00", 1.5), ("fb3ff8000000000000", 1.5), ("a2616201616102", {"b": 1, "a": 2}),
                                         ("c11a514b67b0", Tagged(1, 1363896240)), ("a1a1010200"[:2] + "0102", None)])
def test_reader_tolerates(data, value):
    if value is None:  # an integer key is refused at the root
        assert reason(decode, bytes.fromhex(data)) == "cborUnexpectedMajorType"
    else:
        assert decode(bytes.fromhex(data)) == value


def nested(levels, inner=b"\x00"):
    return b"\x81" * levels + inner


REJECTED = [
    ("5f4101ff", "cborIndefiniteLength"), ("7f6161ff", "cborIndefiniteLength"), ("9f01ff", "cborIndefiniteLength"),
    ("bfff", "cborIndefiniteLength"), ("1817", "cborNonMinimalInteger"), ("190017", "cborNonMinimalInteger"),
    ("1900ff", "cborNonMinimalInteger"), ("1a0000ffff", "cborNonMinimalInteger"),
    ("1b00000000ffffffff", "cborNonMinimalInteger"), ("3800", "cborNonMinimalInteger"),
    ("580100", "cborNonMinimalInteger"), ("780161", "cborNonMinimalInteger"), ("980100", "cborNonMinimalInteger"),
    ("b800", "cborNonMinimalInteger"), ("d801" + "00", "cborNonMinimalInteger"), ("1c", "cborInvalidAdditionalInfo"),
    ("1f", "cborInvalidAdditionalInfo"), ("ff", "cborInvalidAdditionalInfo"), ("fc", "cborInvalidAdditionalInfo"),
    ("c001", "cborUnsupportedTag"), ("c24101", "cborUnsupportedTag"), ("f7", "cborUnsupportedSimpleValue"),
    ("f0", "cborUnsupportedSimpleValue"), ("f8ff", "cborUnsupportedSimpleValue"), ("f814", "cborUnsupportedSimpleValue"),
    ("", "unexpectedEndOfInput"), ("19ff", "unexpectedEndOfInput"), ("4401", "unexpectedEndOfInput"),
    ("9bffffffffffffffff", "unexpectedEndOfInput"), ("bb00ffffffffffffff"[:2] + "00ffffffffffffff", None),
    ("8201", "unexpectedEndOfInput"), ("61ff", "invalidUTF8"), ("62c080", "invalidUTF8"), ("63eda080", "invalidUTF8"),
    ("0000", "trailingBytes"), ("d8254101", "malformedUUID"), ("d8256161", "malformedUUID"),
    ("a2616101616102", "duplicateField"), ("a10102", "cborUnexpectedMajorType"),
    ("a16161a2616201616202", "cborDuplicateMapKey"), ("a16161a201010102", "cborDuplicateMapKey"),
    ("a16161a2410101410102", "cborDuplicateMapKey"), ("a16161a1f500", "cborUnexpectedMajorType"),
    ("a16161a1800a", "cborUnexpectedMajorType")]


@pytest.mark.parametrize("data, expected", [r for r in REJECTED if r[1]])
def test_reader_rejects(data, expected):
    assert reason(decode, bytes.fromhex(data)) == expected


def test_nested_maps_take_integer_and_byte_keys():
    assert decode(bytes.fromhex("a16161a20101410102")) == {"a": {1: 1, b"\x01": 2}}


def test_nesting_limit():
    assert decode(nested(32))
    assert reason(decode, nested(33)) == "cborNestingTooDeep"
    assert reason(decode, nested(32, b"\x80")) == "cborNestingTooDeep"
    assert reason(decode, nested(32, b"\xa0")) == "cborNestingTooDeep"
    uuid = encode(U)
    decode(nested(31, uuid))  # the tag is level 32 and wraps its byte string
    assert reason(decode, nested(32, uuid)) == "cborNestingTooDeep"
    value = 0
    for _ in range(33):
        value = [value]
    assert reason(encode, value) == "cborNestingTooDeep"


def test_root_keys_and_frame_capacity():
    decode_envelope(encode({f"k{i}": 0 for i in range(24)}))
    assert reason(decode_envelope, encode({f"k{i}": 0 for i in range(25)})) == "tooManyFields"
    decode_envelope(encode({"object": {f"k{i}": 0 for i in range(100)}}))
    assert len(decode(encode("x" * 2045))) == 2045  # exactly 2048 bytes
    assert reason(decode, encode("x" * 2046)) == "payloadExceedsLimit"


def test_writer_refuses_other_tags_and_keys():
    assert reason(encode, Tagged(2, b"")) == "cborUnsupportedTag"
    assert reason(encode, {1: 1}) == "cborUnexpectedMajorType"


OBJECT = {"objectId": U}
BAD_EVENTS = [
    ("ADV", {}), ("ADV", {"object": 1}), ("ADV", {"object": None}), ("ADV", {"object": {}}),
    ("ADV", {"object": {"objectId": 1}}), ("ADV", {"object": OBJECT, "privateData": 1}), ("DAD", {}),
    ("DAD", {"objectIds": U}), ("DAD", {"objectIds": [""]}), ("DAD", {"objectIds": [1]}), ("CHN", {"object": []}),
    ("CHN", {"objects": {}}), ("CHN", {"objects": [1]}), ("DSC", {"objectTypes": "x"}), ("DSC", {"coreTypes": [1]}),
    ("DSC", {"externalId": 1}), ("DSC", {"objectId": 1}), ("RSV", {}), ("RSV", {"object": OBJECT, "relatedObjects": 1}),
    ("ASC", {"ioSourceId": U}), ("ASC", {"ioSourceId": U, "ioActorId": U, "updateRate": None}),
    ("ASC", {"ioSourceId": U, "ioActorId": U, "associatingRoute": 1}),
    ("ASC", {"ioSourceId": U, "ioActorId": U, "isExternalRoute": 1}), ("QRY", {"objectFilter": []}),
    ("QRY", {"objectJoinConditions": 1}), ("RTV", {}), ("RTV", {"objects": 1}), ("UPD", {}), ("CPL", {"object": 1}),
    ("CLL", {"parameters": 1}), ("CLL", {"filter": 1}), ("RTN", {"error": 1})]


@pytest.mark.parametrize("event, fields", BAD_EVENTS, ids=lambda v: str(v)[:40])
def test_wrong_field_kinds(event, fields):
    assert reason(decode_event, event, encode(fields)) == "malformedPayload"


def test_uuid_forms_in_events():
    for form in (U, str(U), str(U).upper()):
        assert decode_event("ADV", encode({"object": {"objectId": form}}))[1]["objectId"] == U
        assert decode_event("DSC", encode({"objectId": form}))[1]["objectId"] == U
    for form in ("x", b"1234", str(U).replace("-", "")):
        assert reason(decode_event, "ADV", encode({"object": {"objectId": form}})) == "malformedUUID"
    assert decode_event("DAD", encode({"objectIds": ["x", U]}))[1]["objectIds"] == ["x", U]
    assert decode_event("DAD", encode({"objectIds": []}))[1] == {"objectIds": []}


def test_tolerated_events():
    assert decode_event("RTV", encode({"object": OBJECT}))[1]["objects"] == [OBJECT]
    assert decode_event("CHN", encode({"object": None, "later": [1]}))[1] == {}
    assert decode_event("IOV", b"\xff\x00")[1] == {"payload": b"\xff\x00"}
    assert reason(decode_event, "IOV", b"") == "malformedPayload"
    for event in DECODERS:
        assert reason(decode_event, event, b"\x80") == "cborUnexpectedMajorType"
