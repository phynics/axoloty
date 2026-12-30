"""The Zenoh checksum attachment (axoloty-1.md, "Checksum on Zenoh")."""

MAGIC = b"AXC1"


def _table():
    table = []
    for byte in range(256):
        for _ in range(8):
            byte = byte >> 1 ^ (0x82F63B78 if byte & 1 else 0)
        table.append(byte)
    return table


_TABLE = _table()


def crc32c(data):
    crc = 0xFFFFFFFF
    for byte in data:
        crc = crc >> 8 ^ _TABLE[(crc ^ byte) & 0xFF]
    return crc ^ 0xFFFFFFFF


def attachment_for(route, payload, reserved=b""):
    crc = crc32c(route.encode("utf-8") + b"\0" + payload + reserved)
    return MAGIC + crc.to_bytes(4, "big") + reserved


def problem_with(route, payload, attachment):
    """Return None if the message is acceptable, else the reason to drop it."""
    if attachment is None:
        return None
    if len(attachment) < 8 or attachment[:4] != MAGIC:
        return "foreignAttachment" if route.startswith("axoloty/1/") else None
    if attachment != attachment_for(route, payload, attachment[8:]):
        return "checksumMismatch"
    return None
