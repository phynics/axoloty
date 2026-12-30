"""Routes and liveliness keys of `axoloty/1` (axoloty-1.md, "Route layout")."""

import re
from dataclasses import dataclass
from uuid import UUID

from .cbor import WireError, parse_uuid_text

PREFIX = "axoloty/1/"
LIVE_PREFIX = "axoloty/1-live/"
MAX_ROUTE = 256
MAX_EPOCH = 2_147_483_647

ONE_WAY = {"ADV", "DAD", "CHN", "ASC", "IOV"}  # I-01
TWO_WAY = {"DSC", "RSV", "QRY", "RTV", "UPD", "CPL", "CLL", "RTN"}
FILTERED = {"ADV", "UPD", "CHN", "CLL", "ASC"}
OBJECT_TYPE_FORM = {"ADV", "UPD"}

_RESERVED = re.compile(r"[/+#*$?\x00-\x1f\x7f]")  # I-05, I-06


@dataclass(frozen=True)
class Route:
    namespace: str
    event: str
    source: UUID
    filter: str | None = None
    by_object_type: bool = False
    correlation: str | None = None


def check_segment(text, what):
    if not text or _RESERVED.search(text):
        raise WireError("malformedRoute", f"{what} {text!r}")
    return text


def build_route(route):
    level = route.event
    if route.filter is not None:
        level += ("::" if route.by_object_type else ":") + route.filter
    text = f"{PREFIX}{route.namespace}/{level}/{route.source}"
    if route.correlation is not None:
        text += "/" + route.correlation
    if parse_route(text) != route:
        raise WireError("malformedRoute", text)
    return text


def parse_route(text):
    if len(text.encode("utf-8")) > MAX_ROUTE:
        raise WireError("routeTooLong")
    if not text.startswith(PREFIX):
        raise WireError("malformedRoute", "prefix")
    parts = text[len(PREFIX):].split("/")
    if len(parts) not in (3, 4):
        raise WireError("malformedRoute", "number of levels")
    namespace = check_segment(parts[0], "namespace")
    event, colon, name = parts[1].partition(":")
    if event not in ONE_WAY | TWO_WAY:
        raise WireError("malformedRoute", f"event {event!r}")
    if bool(colon) != (event in FILTERED):
        raise WireError("malformedRoute", f"filter on {event}")
    by_object_type = name.startswith(":")  # I-07
    if by_object_type:
        if event not in OBJECT_TYPE_FORM:
            raise WireError("malformedRoute", f"object-type filter on {event}")
        name = name[1:]
    if colon:
        check_segment(name, "filter")
    if (len(parts) == 4) != (event in TWO_WAY):
        raise WireError("malformedRoute", f"correlation on {event}")
    correlation = check_segment(parts[3], "correlation") if len(parts) == 4 else None
    source = parse_uuid_text(parts[2])
    return Route(namespace, event, source, name if colon else None, by_object_type, correlation)


def live_key(namespace, source, epoch):
    return f"{LIVE_PREFIX}{namespace}/{source}/{epoch}"


def parse_live_key(namespace, key):
    """Return (source, epoch), or None for a key of another form (I-22)."""
    head = f"{LIVE_PREFIX}{namespace}/"
    match = re.fullmatch(r"([0-9a-f-]{36})/([1-9][0-9]{0,9})", key.removeprefix(head))
    if not key.startswith(head) or not match or int(match[2]) > MAX_EPOCH:
        return None
    try:
        return parse_uuid_text(match[1]), int(match[2])
    except WireError:
        return None
