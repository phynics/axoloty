"""Deterministic CBOR writer and strict, bounded reader (axoloty-1.md, "Deterministic encoding").

Value model: int, float, str, bytes, bool, None, list, dict, uuid.UUID (tag 37)
and Tagged (tag 1). References such as I-56 point to INFERENCES.md.
"""

import math
import re
import struct
from dataclasses import dataclass
from uuid import UUID

MAX_NESTING = 32
MAX_ROOT_KEYS = 24
MAX_PAYLOAD = 2048

_UUID_TEXT = re.compile(r"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")


class WireError(ValueError):
    """A structured rejection; `reason` uses the documented names where they exist."""

    def __init__(self, reason, detail=""):
        super().__init__(f"{reason}: {detail}" if detail else reason)
        self.reason = reason
        self.detail = detail


@dataclass(frozen=True)
class Tagged:
    number: int
    value: object


def parse_uuid_text(text):
    if not isinstance(text, str) or not _UUID_TEXT.fullmatch(text):
        raise WireError("malformedUUID", repr(text)[:60])
    return UUID(text)


# --- writer ---------------------------------------------------------------

def _head(major, value):
    if value < 24:
        return bytes([major << 5 | value])
    for info, size in ((24, 1), (25, 2), (26, 4), (27, 8)):
        if value < 1 << (8 * size):
            return bytes([major << 5 | info]) + value.to_bytes(size, "big")
    raise WireError("integerOverflow")


def _float(value):
    if math.isnan(value):
        return bytes.fromhex("fa7fc00000")
    try:
        single = struct.pack(">f", value)
        if struct.unpack(">f", single)[0] == value:
            return b"\xfa" + single
    except OverflowError:
        pass
    return b"\xfb" + struct.pack(">d", value)


def encode(value, _level=0):
    if value is None:
        return b"\xf6"
    if isinstance(value, bool):
        return b"\xf5" if value else b"\xf4"
    if isinstance(value, int):
        return _head(0, value) if value >= 0 else _head(1, -1 - value)
    if isinstance(value, float):
        return _float(value)
    if isinstance(value, bytes):
        return _head(2, len(value)) + value
    if isinstance(value, str):
        data = value.encode("utf-8")
        return _head(3, len(data)) + data
    _level += 1
    if _level > MAX_NESTING:
        raise WireError("cborNestingTooDeep")
    if isinstance(value, UUID):
        return _head(6, 37) + _head(2, 16) + value.bytes
    if isinstance(value, Tagged):
        if value.number != 1:
            raise WireError("cborUnsupportedTag", str(value.number))
        return _head(6, 1) + encode(value.value, _level)
    if isinstance(value, (list, tuple)):
        return _head(4, len(value)) + b"".join(encode(v, _level) for v in value)
    if isinstance(value, dict):
        if not all(isinstance(k, str) for k in value):
            raise WireError("cborUnexpectedMajorType", "the writer sends text keys only")
        fields = sorted((encode(k), v) for k, v in value.items())
        return _head(5, len(fields)) + b"".join(k + encode(v, _level) for k, v in fields)
    raise TypeError(f"no CBOR form for {type(value).__name__}")


# --- reader ---------------------------------------------------------------

class _Reader:
    def __init__(self, data):
        self.data = data
        self.at = 0

    def take(self, count):
        end = self.at + count
        if end > len(self.data):
            raise WireError("unexpectedEndOfInput")
        chunk = self.data[self.at:end]
        self.at = end
        return chunk

    def head(self):
        first = self.take(1)[0]
        major, info = first >> 5, first & 31
        if major == 7:
            return major, info, None
        if info < 24:
            return major, info, info
        if info == 31 and 2 <= major <= 5:
            raise WireError("cborIndefiniteLength")
        if info > 27:
            raise WireError("cborInvalidAdditionalInfo", str(info))
        size = 1 << (info - 24)
        value = int.from_bytes(self.take(size), "big")
        if value < (24 if size == 1 else 1 << (4 * size)):
            raise WireError("cborNonMinimalInteger")
        return major, info, value

    def item(self, level):
        """Read one item enclosed by `level` containers or tags."""
        major, info, value = self.head()
        if major == 0:
            return value
        if major == 1:
            return -1 - value
        if major == 2:
            return self.take(value)
        if major == 3:
            try:
                return self.take(value).decode("utf-8")
            except UnicodeDecodeError:
                raise WireError("invalidUTF8") from None
        if major == 7:
            return self.simple_or_float(info)
        level += 1
        if level > MAX_NESTING:
            raise WireError("cborNestingTooDeep")
        if major == 4:
            return [self.item(level) for _ in range(value)]
        if major == 5:
            return self.map(value, level)
        if value == 37:
            content = self.item(level)
            if not isinstance(content, bytes) or len(content) != 16:
                raise WireError("malformedUUID", "tag 37 must wrap 16 bytes")
            return UUID(bytes=content)
        if value == 1:
            return Tagged(1, self.item(level))
        raise WireError("cborUnsupportedTag", str(value))

    def map(self, count, level):
        root = level == 1
        if root and count > MAX_ROOT_KEYS:
            raise WireError("tooManyFields", str(count))
        result = {}
        for _ in range(count):
            if self.at >= len(self.data):
                raise WireError("unexpectedEndOfInput")
            major = self.data[self.at] >> 5
            if major != 3 and (root or major > 2):  # I-56
                raise WireError("cborUnexpectedMajorType", "map key")
            key = self.item(level)
            if key in result:
                raise WireError("duplicateField" if root else "cborDuplicateMapKey", repr(key)[:60])
            result[key] = self.item(level)
        return result

    def simple_or_float(self, info):
        if info in (20, 21, 22):
            return {20: False, 21: True, 22: None}[info]
        if info in (25, 26, 27):
            size, form = {25: (2, ">e"), 26: (4, ">f"), 27: (8, ">d")}[info]
            return struct.unpack(form, self.take(size))[0]
        if info < 25:
            raise WireError("cborUnsupportedSimpleValue", str(info))
        raise WireError("cborInvalidAdditionalInfo", str(info))


def decode(data, max_payload=MAX_PAYLOAD):
    """Decode exactly one CBOR item, or raise WireError."""
    if len(data) > max_payload:
        raise WireError("payloadExceedsLimit", str(len(data)))
    reader = _Reader(bytes(data))
    value = reader.item(0)
    if reader.at != len(reader.data):
        raise WireError("trailingBytes")
    return value


def decode_envelope(data, max_payload=MAX_PAYLOAD):
    value = decode(data, max_payload)
    if not isinstance(value, dict):
        raise WireError("cborUnexpectedMajorType", "the envelope is not a map")
    return value
