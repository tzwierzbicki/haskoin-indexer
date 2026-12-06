# The addresses of Bitcoin and of Bitcoin Cash, for the scripts of
# bench/check, which run on a node of either chain: the forms of an
# address that they make, and the addresses that a node names.
#
#   cash(prefix, kind, payload) -> "prefix:..."     CashAddr
#   uncash(text) -> (prefix, kind, payload)
#   bech32(prefix, program) -> "prefix1..."         Bech32 of version 0
#   of_script(script) -> [address...]               what the node names
#   never_used(seen, rng) -> address                one made at random
#
# CashAddr is as its specification gives it (cashaddr.md of the
# specifications of Bitcoin Cash). Its kind is the type of the address:
# 0 a public key hash, 1 a script hash, 2 and 3 the same that say that the
# receiver takes tokens (token-aware). A payload has 20, 24, 28, 32, 40,
# 48, 56 or 64 bytes. Bech32 is that of BIP 173. Standard library only.

CHARSET = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"  # of both CashAddr and Bech32
SIZES = {20: 0, 24: 1, 28: 2, 32: 3, 40: 4, 48: 5, 56: 6, 64: 7}


def regroup(values, source, target, pad):
    """Values of `source` bits as values of `target` bits, most significant first."""
    out, acc, bits = [], 0, 0
    for value in values:
        acc, bits = (acc << source) | value, bits + source
        while bits >= target:
            bits -= target
            out.append((acc >> bits) & ((1 << target) - 1))
    if pad and bits:
        out.append((acc << (target - bits)) & ((1 << target) - 1))
    return out


# ---------------------------------------------------------------- CashAddr


def cash_polymod(values):
    """The checksum of CashAddr over 5-bit values: 0 for a valid text."""
    generators = [0x98F2BC8E61, 0x79B76D99E2, 0xF33E5FB3C4, 0xAE2EABE2A8, 0x1E4F43E470]
    check = 1
    for value in values:
        top = check >> 35
        check = ((check & 0x07FFFFFFFF) << 5) ^ value
        for i, generator in enumerate(generators):
            if (top >> i) & 1:
                check ^= generator
    return check ^ 1


def prefixed(prefix):
    """The prefix as the checksum reads it: the low 5 bits of each letter, then 0."""
    return [ord(c) & 0x1F for c in prefix] + [0]


def cash(prefix, kind, payload):
    data = regroup([(kind << 3) | SIZES[len(payload)], *payload], 8, 5, pad=True)
    check = cash_polymod(prefixed(prefix) + data + [0] * 8)
    data += [(check >> 5 * (7 - i)) & 0x1F for i in range(8)]
    return prefix + ":" + "".join(CHARSET[d] for d in data)


def uncash(text):
    """The prefix, the type and the payload of a CashAddr with its prefix."""
    prefix, _, rest = text.lower().rpartition(":")
    data = [CHARSET.index(c) for c in rest]
    if cash_polymod(prefixed(prefix) + data) != 0:
        raise ValueError(f"{text}: wrong checksum")
    version, *payload = regroup(data[:-8], 5, 8, pad=False)
    return prefix, version >> 3, bytes(payload)


# ---------------------------------------------------------------- Bech32


def bech32_polymod(values):
    check = 1
    for value in values:
        top = check >> 25
        check = (check & 0x1ffffff) << 5 ^ value
        for i, g in enumerate([0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]):
            check ^= g if (top >> i) & 1 else 0
    return check


def bech32(prefix, program):
    """The Bech32 address of a witness program of version 0."""
    data = [0] + regroup(program, 8, 5, pad=True)
    expanded = [ord(c) >> 5 for c in prefix] + [0] + [ord(c) & 31 for c in prefix]
    check = bech32_polymod(expanded + data + [0] * 6) ^ 1
    return prefix + "1" + "".join(CHARSET[d] for d in data + [(check >> 5 * (5 - i)) & 31 for i in range(6)])


# ---------------------------------------------------------------- of a node


def of_script(script):
    """The addresses of an output script, as the node gives it in a block
    or a transaction: Bitcoin Core names one, Bitcoin Cash Node a list."""
    return [script["address"]] if "address" in script else script.get("addresses", [])


def never_used(seen, rng):
    """An address of 20 random bytes, of the network of the addresses
    seen: a CashAddr of a public key hash on Bitcoin Cash, whose addresses
    carry their prefix, and else a Bech32 program of version 0."""
    cashaddr = next((a for a in seen if ":" in a), None)
    if cashaddr:
        return cash(cashaddr.split(":")[0], 0, rng.randbytes(20))
    prefix = next(a.split("1")[0] for a in seen if a.lower().startswith(("bc1", "tb1", "bcrt1")))
    return bech32(prefix, rng.randbytes(20))
