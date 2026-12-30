"""Envelope checks for each family (axoloty-1.md, CDDL and the text below it).

A decoder returns a dict with the known fields that are present; unknown fields
are skipped, after the CBOR reader has checked them.
"""

from uuid import UUID

from .cbor import WireError, decode_envelope, parse_uuid_text

MIN_LEASE, MAX_LEASE = 1_000, 3_600_000
MAX_EPOCH = 2_147_483_647


def _fail(name):
    raise WireError("malformedPayload", name)


def _is_uint(value):
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def _uuid(value, name):
    if isinstance(value, UUID):
        return value
    if isinstance(value, bytes):
        raise WireError("malformedUUID", name)
    if not isinstance(value, str):
        _fail(name)
    return parse_uuid_text(value)


def _object(value, name):
    return value if isinstance(value, dict) else _fail(name)


def _objects(value, name):
    if not isinstance(value, list) or not all(isinstance(v, dict) for v in value):
        _fail(name)
    return value


def _text(value, name):
    return value if isinstance(value, str) else _fail(name)


def _texts(value, name):
    if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
        _fail(name)
    return value


def _object_or_list(value, name):
    return value if isinstance(value, (dict, list)) else _fail(name)


def _any(value, name):
    return value


def _fields(fields, required=(), **checks):
    """Check known fields. `null` counts as absent for an optional one (I-42)."""
    result = {}
    for name, check in checks.items():
        if name in required and name not in fields:
            _fail(f"{name} is missing")
        if name in fields and (fields[name] is not None or name in required):
            result[name] = check(fields[name], name)
    return result


def decode_advertise(fields):
    result = _fields(fields, ("object",), object=_object, privateData=_object)
    if "objectId" not in result["object"]:
        _fail("object.objectId is missing")
    result["objectId"] = _uuid(result["object"]["objectId"], "object.objectId")
    return result


def lease_of(fields):
    """Return (leaseMs, ownerEpoch) or None; both or neither, in range (I-41)."""
    if "leaseMs" not in fields and "ownerEpoch" not in fields:
        return None
    lease, epoch = fields.get("leaseMs"), fields.get("ownerEpoch")
    if not _is_uint(lease) or not MIN_LEASE <= lease <= MAX_LEASE:
        _fail("leaseMs")
    if not _is_uint(epoch) or not 1 <= epoch <= MAX_EPOCH:
        _fail("ownerEpoch")
    return lease, epoch


def decode_deadvertise(fields):
    ids = fields.get("objectIds")
    if not isinstance(ids, list):
        _fail("objectIds")
    for item in ids:
        if not isinstance(item, UUID) and not (isinstance(item, str) and item):
            _fail("objectIds element")
    result = []
    for item in ids:  # I-49: other text is valid and matches nothing
        try:
            result.append(_uuid(item, "objectIds"))
        except WireError:
            result.append(item)
    return {"objectIds": result}


def decode_channel(fields):
    return _fields(fields, object=_object, objects=_objects, privateData=_object)


def decode_discover(fields):
    result = _fields(fields, externalId=_text, objectTypes=_texts, coreTypes=_texts, objectId=_any)
    wanted = result.get("objectId")
    if wanted is not None and not isinstance(wanted, UUID):
        try:
            result["objectId"] = parse_uuid_text(_text(wanted, "objectId"))
        except WireError as error:
            if error.reason != "malformedUUID":
                raise  # I-47: other text stays text and matches nothing
    return result


def decode_resolve(fields):
    result = _fields(fields, ("object",), object=_object, relatedObjects=_objects, privateData=_object)
    if result["object"].get("objectId") is not None:
        result["objectId"] = _uuid(result["object"]["objectId"], "object.objectId")
    return result


def decode_associate(fields):
    result = _fields(fields, ("ioSourceId", "ioActorId"), ioSourceId=_uuid, ioActorId=_uuid)
    for name, valid in (
        ("associatingRoute", lambda v: isinstance(v, str)),
        ("isExternalRoute", lambda v: isinstance(v, bool)),
        ("updateRate", _is_uint),
    ):
        if name in fields:  # here a present null is malformed
            result[name] = fields[name] if valid(fields[name]) else _fail(name)
    return result


def decode_query(fields):
    return _fields(fields, objectTypes=_texts, coreTypes=_texts, objectFilter=_object,
                   objectJoinConditions=_object_or_list)


def decode_retrieve(fields):
    if fields.get("objects") is None and "object" in fields:  # the legacy form
        fields = {**fields, "objects": [fields["object"]]}
    return _fields(fields, ("objects",), objects=_objects, privateData=_object)


def decode_update(fields):
    return _fields(fields, ("object",), object=_object)


def decode_complete(fields):
    return _fields(fields, object=_object, privateData=_object)


def decode_call(fields):
    return _fields(fields, parameters=_object_or_list, filter=_object)


def decode_return(fields):
    return _fields(fields, result=_any, executionInfo=_any, error=_object)


DECODERS = {
    "ADV": decode_advertise, "DAD": decode_deadvertise, "CHN": decode_channel,
    "ASC": decode_associate, "DSC": decode_discover, "RSV": decode_resolve,
    "QRY": decode_query, "RTV": decode_retrieve, "UPD": decode_update,
    "CPL": decode_complete, "CLL": decode_call, "RTN": decode_return,
}


def decode_event(event, payload):
    """Return (raw fields, checked fields). An IOV payload is any nonempty bytes."""
    if event == "IOV":
        if not payload:
            _fail("empty IoValue")
        return {}, {"payload": payload}
    fields = decode_envelope(payload)
    return fields, DECODERS[event](fields)
