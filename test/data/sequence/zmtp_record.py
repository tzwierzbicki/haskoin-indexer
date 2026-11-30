# Records the messages of a ZeroMQ publisher (ZMTP 3.0, NULL mechanism) of a
# topic, one JSON line each: the time, the topic, the body in hex, the counter.
import json, socket, struct, sys, time

host, port, topic, out = sys.argv[1], int(sys.argv[2]), sys.argv[3].encode(), sys.argv[4]


def exactly(s, n):
    got = b""
    while len(got) < n:
        chunk = s.recv(n - len(got))
        if not chunk:
            raise EOFError
        got += chunk
    return got


def frame(command, more, payload):
    flags = (4 if command else 0) | (1 if more else 0)
    if len(payload) < 256:
        return bytes([flags, len(payload)]) + payload
    return bytes([flags | 2]) + struct.pack(">Q", len(payload)) + payload


def read_frame(s):
    flags = exactly(s, 1)[0]
    size = struct.unpack(">Q", exactly(s, 8))[0] if flags & 2 else exactly(s, 1)[0]
    return bool(flags & 4), bool(flags & 1), exactly(s, size)


s = socket.create_connection((host, port))
s.sendall(b"\xff" + b"\0" * 8 + b"\x7f" + b"\x03\x00" + b"NULL" + b"\0" * 16 + b"\0" + b"\0" * 31)
theirs = exactly(s, 64)
assert theirs[0] == 0xff and theirs[9] == 0x7f, theirs
ready = b"\x05READY" + bytes([11]) + b"Socket-Type" + struct.pack(">I", 3) + b"SUB"
s.sendall(frame(True, False, ready))
command, _, body = read_frame(s)
assert command and body.startswith(b"\x05READY"), body
s.sendall(frame(False, False, b"\x01" + topic))
with open(out, "a") as log:
    log.write(json.dumps({"subscribed": time.time()}) + "\n")
    log.flush()
    parts = []
    while True:
        command, more, payload = read_frame(s)
        if command:
            continue
        parts.append(payload)
        if not more:
            entry = {"time": time.time(), "topic": parts[0].decode(), "body": parts[1].hex()}
            if len(parts) > 2:
                entry["counter"] = struct.unpack("<I", parts[2])[0]
            log.write(json.dumps(entry) + "\n")
            log.flush()
            parts = []
