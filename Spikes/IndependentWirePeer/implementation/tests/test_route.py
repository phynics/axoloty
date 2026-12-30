"""Routes, liveliness keys and the checksum attachment."""

from uuid import UUID

import pytest

from axo1.cbor import WireError
from axo1.checksum import attachment_for, crc32c, problem_with
from axo1.route import Route, build_route, live_key, parse_live_key, parse_route

S = UUID("aaaaaaaa-1111-4111-8111-111111111111")
C = "bbbbbbbb-1111-4111-8111-111111111111"


@pytest.mark.parametrize("text, route", [
    (f"axoloty/1/n/ADV:CoatyObject/{S}", Route("n", "ADV", S, "CoatyObject")),
    (f"axoloty/1/n/ADV::com.x.Y/{S}", Route("n", "ADV", S, "com.x.Y", True)),
    (f"axoloty/1/n/ADV:com.x.Y/{S}", Route("n", "ADV", S, "com.x.Y")),
    (f"axoloty/1/n/CHN:a:b/{S}", Route("n", "CHN", S, "a:b")),
    (f"axoloty/1/n/DAD/{S}", Route("n", "DAD", S)),
    (f"axoloty/1/n/DSC/{S}/{C}", Route("n", "DSC", S, correlation=C)),
    (f"axoloty/1/n/UPD::t/{S}/{C}", Route("n", "UPD", S, "t", True, C)),
])
def test_round_trip(text, route):
    assert parse_route(text) == route
    assert build_route(route) == text


def test_uppercase_source_is_accepted():
    assert parse_route(f"axoloty/1/n/DAD/{str(S).upper()}").source == S


@pytest.mark.parametrize("text", [
    f"coaty/3/n/DAD/{S}", f"axoloty/1/n/ADV/{S}", f"axoloty/1/n/ADV:/{S}", f"axoloty/1/n/ADV::/{S}",
    f"axoloty/1/n/CHN::x/{S}", f"axoloty/1/n/DAD:x/{S}", f"axoloty/1/n/DSC:x/{S}/{C}", f"axoloty/1/n/XYZ/{S}",
    f"axoloty/1/n/adv:x/{S}", f"axoloty/1/n/DAD/{S}/{C}", f"axoloty/1/n/DSC/{S}", f"axoloty/1/n/DAD/{S}/",
    f"axoloty/1/n/DSC/{S}/", f"axoloty/1//DAD/{S}", f"axoloty/1/n/CHN:a*b/{S}",
    f"axoloty/1/n/DSC/{S}/{C}/x", "axoloty/1/n/DAD"])
def test_malformed(text):
    with pytest.raises(WireError) as caught:
        parse_route(text)
    assert caught.value.reason == "malformedRoute"


def test_source_must_be_a_uuid():
    with pytest.raises(WireError) as caught:
        parse_route("axoloty/1/n/DAD/not-a-uuid")
    assert caught.value.reason == "malformedUUID"


def test_route_length_limit():
    head, tail = "axoloty/1/n/CHN:", f"/{S}"
    fits = head + "x" * (256 - len(head) - len(tail)) + tail
    assert len(fits) == 256 and parse_route(fits)
    with pytest.raises(WireError) as caught:
        parse_route(fits.replace("CHN:", "CHN:x"))
    assert caught.value.reason == "routeTooLong"


def test_live_keys():
    key = live_key("n", S, 7)
    assert key == f"axoloty/1-live/n/{S}/7"
    assert parse_live_key("n", key) == (S, 7)
    for other in (live_key("m", S, 7), live_key("n", str(S).upper(), 7), live_key("n", S, "07"), live_key("n", S, 0),
                  live_key("n", S, 2**31), live_key("n", S, "+7"), key + "/x", f"axoloty/1-live/n/{'-' * 36}/7"):
        assert parse_live_key("n", other) is None


def test_checksum():
    assert crc32c(b"123456789") == 0xE3069283
    assert crc32c(b"") == 0
    route, payload = f"axoloty/1/n/DAD/{S}", b"\xa0"
    good = attachment_for(route, payload)
    assert good[:4] == b"AXC1" and len(good) == 8
    assert int.from_bytes(good[4:], "big") == crc32c(route.encode() + b"\0" + payload)
    assert problem_with(route, payload, good) is None
    assert problem_with(route, payload, None) is None
    assert problem_with(route, payload, attachment_for(route, payload, b"later")) is None
    assert problem_with(route, payload + b"\0", good) == "checksumMismatch"
    assert problem_with(route + "x", payload, good) == "checksumMismatch"
    assert problem_with(route, payload, good + b"x") == "checksumMismatch"
    for foreign in (b"", b"AXC1", good[:7], b"AXC2" + good[4:]):
        assert problem_with(route, payload, foreign) == "foreignAttachment"
    assert problem_with("legacy/value", payload, b"foreign") is None
    assert problem_with("legacy/value", payload, good) == "checksumMismatch"
