# Makes the unconfirmed transactions of the tests of the mempool layer
# (test/Haskoin/Indexer/MempoolTxs.hs): their bytes, by hand, and their ids,
# as the double SHA-256 of the bytes, reversed. Nothing of the indexer or of
# haskoin-core is used. They have no signature: the layer does not check
# scripts, and neither does a test.
#
#   python3 -B test/data/mempool/make_txs.py
import hashlib, struct


def sha256d(data):
    return hashlib.sha256(hashlib.sha256(data).digest()).digest()


def transaction(inputs, outputs, version=2, lock_time=0):
    """A transaction without witness: inputs of (id, index, sequence), with
    an empty script, and outputs of (satoshis, script in hex)."""
    data = struct.pack("<I", version) + bytes([len(inputs)])
    for txid, index, sequence in inputs:
        data += bytes.fromhex(txid)[::-1] + struct.pack("<I", index) + b"\x00" + struct.pack("<I", sequence)
    data += bytes([len(outputs)])
    for satoshis, script in outputs:
        script = bytes.fromhex(script)
        data += struct.pack("<Q", satoshis) + bytes([len(script)]) + script
    return data + struct.pack("<I", lock_time)


def base58check(payload):
    alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
    data = payload + sha256d(payload)[:4]
    number, text = int.from_bytes(data, "big"), ""
    while number:
        number, rest = divmod(number, 58)
        text = alphabet[rest] + text
    return "1" * (len(data) - len(data.lstrip(b"\0"))) + text


# mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx, which output 1 of 831a3f... pays
# 2,499,990,000 in block 206, and mh5C..., the address of the hash 11...11
MQXI = "76a9147290b1f3b73e06d05ba2ee5334b1a3e65e8e7cb388ac"
MH5C = "76a914" + "11" * 20 + "88ac"
SPENT = "831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b"

spend = transaction([(SPENT, 1, 0xFFFFFFFD)], [(1000000000, MQXI), (1499980000, MH5C)])
spend_id = sha256d(spend)[::-1].hex()
child = transaction([(spend_id, 0, 0xFFFFFFFD)], [(999990000, MH5C)])
rival = transaction([(SPENT, 1, 0xFFFFFFFD)], [(2499980000, MH5C)])
# doomed spends output 0 of 033f3d..., 19,999,990,000 to bcrt1qf8my, which
# input 0 of 6d2fd30c... spends in block 216
DOOMED_SPENT = "033f3db57cf768ff15e7876f84ab46e1670ea764a3fea0d12168aa19f2346d7a"
doomed = transaction([(DOOMED_SPENT, 0, 0xFFFFFFFD)], [(19999980000, MH5C)])
doomed_child = transaction([(sha256d(doomed)[::-1].hex(), 0, 0xFFFFFFFD)], [(19999970000, MH5C)])
# A family on what spend and rival spend: fan pays three outputs; fan_a
# spends its output 1; fan_b spends its output 0 and the output of fan_a,
# so it is both a child and a grandchild of fan; fan_c spends its output 2,
# and fan_d the output of fan_c.
fan = transaction([(SPENT, 1, 0xFFFFFFFD)], [(700000000, MH5C), (800000000, MQXI), (999980000, MH5C)])
fan_id = sha256d(fan)[::-1].hex()
fan_a = transaction([(fan_id, 1, 0xFFFFFFFD)], [(799990000, MH5C)])
fan_b = transaction([(fan_id, 0, 0xFFFFFFFD), (sha256d(fan_a)[::-1].hex(), 0, 0xFFFFFFFD)], [(1499980000, MH5C)])
fan_c = transaction([(fan_id, 2, 0xFFFFFFFD)], [(999970000, MH5C)])
fan_d = transaction([(sha256d(fan_c)[::-1].hex(), 0, 0xFFFFFFFD)], [(999960000, MH5C)])
for name, data in [("spend", spend), ("child", child), ("rival", rival), ("doomed", doomed), ("doomed child", doomed_child), ("fan", fan), ("fan a", fan_a), ("fan b", fan_b), ("fan c", fan_c), ("fan d", fan_d)]:
    print(name, sha256d(data)[::-1].hex(), data.hex())
print("mh5C", base58check(bytes([0x6F]) + bytes.fromhex("11" * 20)))
