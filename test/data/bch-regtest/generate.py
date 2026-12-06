#!/usr/bin/env python3
"""Make the Bitcoin Cash regtest test data of haskoin-indexer with a real Bitcoin Cash Node.

Two regtest nodes of Bitcoin Cash Node run in a temporary folder, with no
connection to any peer:

- the miner checks every block before the recorder gets it, signs every
  transaction, and builds one block from its mempool. Its files are thrown
  away;
- the recorder only receives the blocks, by `submitheader` and `submitblock`,
  as a node receives them from its peers. Its block files and undo files are
  the test data, and it describes the chain by RPC.

This script builds the other blocks itself, because Bitcoin Cash Node has no
`generateblock`: a block holds the transactions that the scenario asks for, in
the order of their ids after the coinbase, as Bitcoin Cash demands.

The script then reads the files back and checks them against what the
recorder said (see `verify`).

    python3 -B generate.py --bitcoind FILE   make everything again, then check it
    python3 -B generate.py --check           only check the files that are here

FILE is the `bitcoind` of Bitcoin Cash Node. Python 3 standard library only.
The README beside this script says what the chain holds.
"""

import argparse
import base64
import dataclasses
import decimal
import hashlib
import http.client
import json
import pathlib
import re
import shutil
import socket
import struct
import subprocess
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent
COIN = 100_000_000
DISK_MAGIC = bytes.fromhex("fabfb5da")  # what the node writes before each record on regtest
REGTEST_TARGET = 0x7FFFFF << (8 * (0x20 - 3))  # the target of nBits 0x207fffff
FIRST_BLOCK_TIME = 1_750_000_000  # the clock of both nodes starts here
BLOCK_INTERVAL = 600
COINBASE_MATURITY = 100
HALVING_INTERVAL = 150
# Blocks up to this height follow the rules from before CashTokens; the next
# one is the first with tokens and P2SH32 (-upgrade9activationheight).
UPGRADE9_HEIGHT = 115
# The smallest transaction that the node takes: 100 bytes before CashTokens,
# 65 bytes after.
MIN_TX_SIZE = 100
TOKEN_PREFIX = 0xEF
MAX_TOKEN_AMOUNT = 2**63 - 1


# --------------------------------------------------------------------------
# Bytes: hashes, integers, scripts
# --------------------------------------------------------------------------


def sha256d(data):
    return hashlib.sha256(hashlib.sha256(data).digest()).digest()


def shown(digest):
    """A hash as the node prints it: the bytes in reverse order, in hex."""
    return digest[::-1].hex()


def unshown(text):
    return bytes.fromhex(text)[::-1]


def base58check(payload):
    data = payload + sha256d(payload)[:4]
    number, text = int.from_bytes(data, "big"), ""
    while number:
        number, digit = divmod(number, 58)
        text = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"[digit] + text
    return "1" * (len(data) - len(data.lstrip(b"\0"))) + text


def compact_size(number):
    if number < 0xFD:
        return bytes([number])
    if number <= 0xFFFF:
        return b"\xfd" + struct.pack("<H", number)
    if number <= 0xFFFFFFFF:
        return b"\xfe" + struct.pack("<I", number)
    return b"\xff" + struct.pack("<Q", number)


def with_size(data):
    return compact_size(len(data)) + data


class Reader:
    """Reads the fields of a serialised value one after the other."""

    def __init__(self, data):
        self.data, self.pos = data, 0

    def take(self, count):
        if self.pos + count > len(self.data):
            raise ValueError("read past the end")
        self.pos += count
        return self.data[self.pos - count : self.pos]

    def integer(self, width):
        return int.from_bytes(self.take(width), "little")

    def compact_size(self):
        """A compact size, which the node refuses in any but its shortest form."""
        first = self.integer(1)
        if first < 0xFD:
            return first
        width = {0xFD: 2, 0xFE: 4, 0xFF: 8}[first]
        number = self.integer(width)
        if number < {2: 0xFD, 4: 0x10000, 8: 0x100000000}[width]:
            raise ValueError("a compact size that is not in its shortest form")
        return number

    def sized(self):
        return self.take(self.compact_size())

    def core_varint(self):
        """The VARINT of the node's serialize.h, which the undo data uses."""
        number = 0
        while True:
            byte = self.integer(1)
            number = (number << 7) | (byte & 0x7F)
            if not byte & 0x80:
                return number
            number += 1

    def rest(self):
        return self.take(len(self.data) - self.pos)

    def at_end(self):
        return self.pos == len(self.data)


OP_TRUE = b"\x51"
OP_RETURN = b"\x6a"
OP_DROP = b"\x75"
OP_CHECKSIG = b"\xac"
OP_CHECKMULTISIG = b"\xae"


def push(data):
    """The script that pushes `data` on the stack."""
    if len(data) < 0x4C:
        return bytes([len(data)]) + data
    if len(data) <= 0xFF:
        return b"\x4c" + bytes([len(data)]) + data
    return b"\x4d" + struct.pack("<H", len(data)) + data


def small_number(number):
    return bytes([0x50 + number])  # OP_1 to OP_16


def multisig_script(needed, pubkeys):
    keys = b"".join(push(pubkey) for pubkey in pubkeys)
    return small_number(needed) + keys + small_number(len(pubkeys)) + OP_CHECKMULTISIG


# --------------------------------------------------------------------------
# Tokens (CashTokens): the prefix of the script field of an output
# --------------------------------------------------------------------------

CAPABILITIES = ["none", "mutable", "minting"]


@dataclasses.dataclass(frozen=True)
class Token:
    """The tokens of one output, as the node describes them."""

    category: str  # a transaction id, as the node prints it
    amount: int = 0  # fungible tokens
    capability: str = None  # of the non-fungible token, or None when there is none
    commitment: bytes = b""

    def json(self):
        """What `getblock` says of these tokens, in the node's own form."""
        told = {"category": self.category, "amount": str(self.amount)}
        if self.capability is not None:
            told["nft"] = {"capability": self.capability, "commitment": self.commitment.hex()}
        return told

    @staticmethod
    def of_json(told):
        nft = told.get("nft")
        return Token(
            told["category"],
            int(told["amount"]),
            nft and nft["capability"],
            bytes.fromhex(nft["commitment"]) if nft else b"",
        )

    def prefix(self):
        """The bytes that come before the locking script in the script field."""
        bits = (0x40 if self.commitment else 0) | (0x10 if self.amount else 0)
        if self.capability is not None:
            bits |= 0x20 | CAPABILITIES.index(self.capability)
        data = bytes([TOKEN_PREFIX]) + unshown(self.category) + bytes([bits])
        if self.commitment:
            data += with_size(self.commitment)
        if self.amount:
            data += compact_size(self.amount)
        return data


def split_token_prefix(field):
    """The tokens and the locking script of a script field: (token, prefix, script).

    The rules are those of the node (`primitives/token.h`). A field whose
    first byte is 0xef but that breaks a rule holds no tokens: the node then
    takes the whole field as the locking script, and so does this.
    """
    if not field or field[0] != TOKEN_PREFIX:
        return None, b"", field
    reader = Reader(field)
    try:
        reader.take(1)
        category = shown(reader.take(32))
        bits = reader.integer(1)
        structure, capability = bits & 0xF0, bits & 0x0F
        has_nft, has_amount, has_commitment = bool(bits & 0x20), bool(bits & 0x10), bool(bits & 0x40)
        if structure & 0x80 or structure == 0 or capability > 2 or not (has_nft or has_amount):
            raise ValueError("bit field")
        if not has_nft and (capability or has_commitment):
            raise ValueError("bit field")
        commitment = reader.sized() if has_commitment else b""
        if has_commitment and not commitment:
            raise ValueError("empty commitment")
        amount = reader.compact_size() if has_amount else 0
        if has_amount and not 0 < amount <= MAX_TOKEN_AMOUNT:
            raise ValueError("amount")
    except (ValueError, KeyError):
        return None, b"", field
    token = Token(category, amount, CAPABILITIES[capability] if has_nft else None, commitment)
    return token, field[: reader.pos], field[reader.pos :]


# --------------------------------------------------------------------------
# Transactions and blocks (no witness: Bitcoin Cash has none)
# --------------------------------------------------------------------------


@dataclasses.dataclass
class TxIn:
    txid: str
    vout: int
    script_sig: bytes = b""
    sequence: int = 0xFFFFFFFF


@dataclasses.dataclass
class TxOut:
    amount: int
    script: bytes  # the whole script field: the token prefix, if any, then the locking script


@dataclasses.dataclass
class Tx:
    version: int
    inputs: list
    outputs: list
    locktime: int = 0

    def serialize(self):
        parts = [struct.pack("<i", self.version), compact_size(len(self.inputs))]
        for txin in self.inputs:
            parts += [unshown(txin.txid), struct.pack("<I", txin.vout)]
            parts += [with_size(txin.script_sig), struct.pack("<I", txin.sequence)]
        parts.append(compact_size(len(self.outputs)))
        for txout in self.outputs:
            parts += [struct.pack("<q", txout.amount), with_size(txout.script)]
        parts.append(struct.pack("<I", self.locktime))
        return b"".join(parts)

    def hex(self):
        return self.serialize().hex()

    def txid(self):
        return shown(sha256d(self.serialize()))

    @staticmethod
    def read(reader):
        version = int.from_bytes(reader.take(4), "little", signed=True)
        count = reader.compact_size()
        if count == 0:
            raise ValueError("a transaction with no input (or the marker of a witness)")
        inputs = [TxIn(shown(reader.take(32)), reader.integer(4), reader.sized(), reader.integer(4)) for _ in range(count)]
        outputs = [TxOut(reader.integer(8), reader.sized()) for _ in range(reader.compact_size())]
        return Tx(version, inputs, outputs, reader.integer(4))

    @staticmethod
    def parse(data):
        reader = Reader(data)
        tx = Tx.read(reader)
        if not reader.at_end():
            raise ValueError("bytes left after the transaction")
        return tx


@dataclasses.dataclass
class Block:
    header: bytes
    txs: list

    def hash(self):
        return shown(sha256d(self.header))

    def previous(self):
        return shown(self.header[4:36])

    def serialize(self):
        return self.header + compact_size(len(self.txs)) + b"".join(tx.serialize() for tx in self.txs)

    @staticmethod
    def parse(data):
        reader = Reader(data)
        header = reader.take(80)
        block = Block(header, [Tx.read(reader) for _ in range(reader.compact_size())])
        if not reader.at_end():
            raise ValueError("bytes left after the block")
        return block


def merkle_root(txids):
    row = [unshown(txid) for txid in txids]
    while len(row) > 1:
        if len(row) % 2:
            row.append(row[-1])
        row = [sha256d(row[i] + row[i + 1]) for i in range(0, len(row), 2)]
    return row[0]


def canonical_order(txs):
    """The transactions of a block as Bitcoin Cash orders them: the coinbase,
    then the others by id, as the node prints ids (most significant byte first)."""
    return [txs[0]] + sorted(txs[1:], key=lambda tx: tx.txid())


def with_proof_of_work(header):
    """The header with the first nonce that meets the regtest target."""
    for nonce in range(1 << 32):
        candidate = header[:76] + struct.pack("<I", nonce)
        if int.from_bytes(sha256d(candidate), "little") <= REGTEST_TARGET:
            return candidate
    raise ValueError("no nonce found")


def coinbase_tx(height, script):
    """The coinbase of a block at `height` that pays the subsidy to `script`.

    Its input script names the height, as BIP 34 asks (regtest does not), so
    that no two coinbases have the same id. It is padded to the smallest size
    of a transaction that the node takes.
    """
    subsidy = 50 * COIN >> (height // HALVING_INTERVAL)
    script_sig = push(height.to_bytes(4, "little")) + push(b"haskoin-indexer")
    tx = Tx(1, [TxIn("00" * 32, 0xFFFFFFFF, script_sig)], [TxOut(subsidy, script)])
    short = MIN_TX_SIZE - len(tx.serialize())
    if short > 0:
        tx.inputs[0].script_sig += push(bytes(max(short - 1, 1)))
    return tx


def build_block(previous, height, block_time, coinbase_script, txs):
    txs = canonical_order([coinbase_tx(height, coinbase_script), *txs])
    root = merkle_root([tx.txid() for tx in txs])
    header = struct.pack("<I", 0x20000000) + unshown(previous) + root
    header += struct.pack("<II", block_time, 0x207FFFFF) + bytes(4)
    return Block(with_proof_of_work(header), txs)


# --------------------------------------------------------------------------
# A Bitcoin Cash Node
# --------------------------------------------------------------------------


class RpcError(Exception):
    pass


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def to_satoshis(amount):
    """An amount of the node, in decimal coins, as an exact count of satoshis."""
    satoshis = decimal.Decimal(amount) * COIN
    if satoshis != satoshis.to_integral_value():
        raise ValueError(f"{amount} is not a whole number of satoshis")
    return int(satoshis)


def to_coins(satoshis):
    """A count of satoshis as the decimal string that the RPC takes."""
    return f"{satoshis // COIN}.{satoshis % COIN:08d}"


class Node:
    """A regtest `bitcoind` of Bitcoin Cash Node, in its own data directory.

    It listens to no peer and connects to none. Its RPC port is a free port
    of the loopback interface, and each call carries the cookie of its own
    data directory, so a call can reach no other node.
    """

    OPTIONS = [
        # The chain starts with the rules from before CashTokens.
        f"-upgrade9activationheight={UPGRADE9_HEIGHT}",
        # The node would refuse its RPC past the date of the next upgrade.
        "-expire=0",
    ]

    def __init__(self, bitcoind, datadir, *options):
        datadir.mkdir(parents=True)
        self.datadir, self.port = datadir, free_port()
        command = [bitcoind, "-regtest", f"-datadir={datadir}", f"-rpcport={self.port}"]
        command += ["-listen=0", "-connect=0", "-dnsseed=0", "-server=1", "-printtoconsole=0"]
        command += [*self.OPTIONS, *options]
        self.process = subprocess.Popen(command, stdout=subprocess.DEVNULL)
        try:
            self._wait_until_ready()
        except BaseException:
            self.stop()  # never leave a node running
            raise

    def _wait_until_ready(self):
        deadline = time.monotonic() + 120
        while True:
            if self.process.poll() is not None:
                raise RuntimeError(f"bitcoind stopped at once: see {self.datadir}/regtest/debug.log")
            try:
                return self.call("getblockcount")
            except (OSError, RpcError):
                if time.monotonic() > deadline:
                    raise
                time.sleep(0.2)

    def call(self, method, *params):
        cookie = (self.datadir / "regtest" / ".cookie").read_bytes()
        headers = {"Authorization": "Basic " + base64.b64encode(cookie).decode()}
        body = json.dumps({"jsonrpc": "1.0", "id": 0, "method": method, "params": params})
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=300)
        try:
            connection.request("POST", "/", body, headers)
            text = connection.getresponse().read()
        finally:
            connection.close()
        try:
            # Amounts stay exact decimals: never a binary floating point number.
            reply = json.loads(text, parse_float=decimal.Decimal)
        except ValueError:
            raise RpcError(f"{method}: {text[:200]!r}") from None
        if reply["error"] is not None:
            raise RpcError(f"{method}: {reply['error']}")
        return reply["result"]

    def __getattr__(self, method):
        return lambda *params: self.call(method, *params)

    def stop(self):
        if self.process.poll() is None:
            try:
                self.call("stop")
                self.process.wait(timeout=120)
            except (OSError, RpcError, subprocess.TimeoutExpired):
                self.process.kill()
                self.process.wait()


# --------------------------------------------------------------------------
# Keys, kinds of output, and transactions that spend them
# --------------------------------------------------------------------------


@dataclasses.dataclass(frozen=True)
class Key:
    wif: str
    pubkey: bytes


@dataclasses.dataclass(frozen=True)
class Lock:
    """One kind of locking script, with what it takes to spend it."""

    kind: str
    script: bytes
    keys: tuple = ()  # the private keys that sign, in WIF
    redeem_script: bytes = None
    script_sig: bytes = b""  # for a script that anyone can spend
    address: str = None  # for the miner to pay a block from its mempool


@dataclasses.dataclass(frozen=True)
class Coin:
    """An output that the scenario can spend."""

    txid: str
    vout: int
    amount: int
    lock: Lock
    token: Token = None


def total(coins):
    return sum(coin.amount for coin in coins)


class Kit:
    """The keys and the kinds of output of the scenario.

    The private keys are hashes of fixed texts, so each run makes the same
    scripts. The node derives each public key, address and hash: this script
    holds no elliptic curve code. The miner's wallet learns each key
    (`importprivkey`) only to give its public key back.
    """

    def __init__(self, node):
        self.node, self.keys_made = node, 0
        a, b = self.key(), self.key()
        even, odd = self.key(odd=False), self.key(odd=True)
        long_even, long_odd = self.key(False, odd=False), self.key(False, odd=True)
        three = [self.key() for _ in range(3)]
        long_four = [long_even, long_odd, self.key(False), self.key(False)]
        witness_like = hashlib.sha256(b"haskoin-indexer: a program of the form of a witness").digest()

        self.pkh_a = self.pkh("p2pkh", a)
        self.pkh_b = self.pkh("p2pkh", b)
        self.pkh_long = self.pkh("p2pkh of an uncompressed key", long_even)
        self.sh_multisig = self.sh_multisig_of("p2sh, 2-of-3 multisig", 2, three)
        self.sh32_multisig = self.sh_multisig_of("p2sh32, 2-of-3 multisig", 2, three, p2sh32=True)
        self.pk_even = self.pk("p2pk, compressed key 02", even)
        self.pk_odd = self.pk("p2pk, compressed key 03", odd)
        self.pk_long_even = self.pk("p2pk, uncompressed key, y even", long_even)
        self.pk_long_odd = self.pk("p2pk, uncompressed key, y odd", long_odd)
        self.multisig = self.bare_multisig("bare 1-of-2 multisig, 71 bytes", 1, three[:2])
        self.multisig_long = self.bare_multisig("bare 1-of-4 multisig of uncompressed keys, 267 bytes", 1, long_four)
        self.op_true = Lock("OP_TRUE, 1 byte", OP_TRUE)
        self.empty = Lock("empty script", b"", script_sig=OP_TRUE)
        # Spendable with no input script, and long enough that a transaction
        # of one input and one such output has the 65 bytes that the node asks.
        self.drop_true = Lock("push of 4 bytes, OP_DROP, OP_TRUE", push(b"hski") + OP_DROP + OP_TRUE)
        self.wpkh_form = Lock("OP_0 and 20 bytes: the form of P2WPKH", b"\x00" + push(witness_like[:20]))
        self.wsh_form = Lock("OP_0 and 32 bytes: the form of P2WSH", b"\x00" + push(witness_like))
        self.tr_form = Lock("OP_1 and 32 bytes: the form of P2TR", OP_TRUE + push(witness_like))
        # 0xef that starts no valid token prefix: allowed in an output only before CashTokens.
        self.bad_prefix_short = Lock("0xef then 00: a token prefix cut short", b"\xef\x00")
        self.bad_prefix_alone = Lock("0xef alone", b"\xef")

        # One coinbase pays each of these, at heights 1 to 13 in this order.
        self.coinbase_kinds = [
            self.pkh_a, self.pkh_long, self.sh_multisig, self.pk_even, self.pk_odd,
            self.pk_long_even, self.pk_long_odd, self.multisig, self.op_true, self.multisig_long,
            self.empty, self.sh32_multisig, self.pkh_b,
        ]  # fmt: skip
        # The other coinbases pay these in turn.
        self.usual_kinds = [self.pkh_a, self.pkh_b, self.sh_multisig, self.pk_even]

    def key(self, compressed=True, odd=None):
        """The next key, or the next one whose public key has the parity asked."""
        while True:
            label = f"key {self.keys_made}"
            secret = hashlib.sha256(b"haskoin-indexer bch regtest key %d" % self.keys_made).digest()
            self.keys_made += 1
            wif = base58check(b"\xef" + secret + (b"\x01" if compressed else b""))
            self.node.importprivkey(wif, label, False)
            [address] = self.node.getaddressesbylabel(label)
            pubkey = bytes.fromhex(self.node.getaddressinfo(address)["pubkey"])
            if len(pubkey) != (33 if compressed else 65):
                raise ValueError("the node gave a public key of another form")
            if odd is None or odd == bool(pubkey[-1] & 1 if not compressed else pubkey[0] == 3):
                return Key(wif, pubkey)

    def _with_address(self, kind, address, keys, **scripts):
        script = bytes.fromhex(self.node.validateaddress(address)["scriptPubKey"])
        return Lock(kind, script, tuple(key.wif for key in keys), address=address, **scripts)

    def pkh(self, kind, key):
        [address] = self.node.decodescript((push(key.pubkey) + OP_CHECKSIG).hex())["addresses"]
        return self._with_address(kind, address, [key])

    def sh_multisig_of(self, kind, needed, keys, p2sh32=False):
        redeem = multisig_script(needed, [key.pubkey for key in keys])
        address = self.node.decodescript(redeem.hex())["p2sh_32" if p2sh32 else "p2sh"]
        return self._with_address(kind, address, keys[:needed], redeem_script=redeem)

    def pk(self, kind, key):
        return Lock(kind, push(key.pubkey) + OP_CHECKSIG, (key.wif,))

    def bare_multisig(self, kind, needed, keys):
        script = multisig_script(needed, [key.pubkey for key in keys])
        return Lock(kind, script, tuple(key.wif for key in keys[:needed]))

    def data(self, payload):
        return Lock("OP_RETURN data", OP_RETURN + push(payload))

    def pay(self, coins, outputs, version=2, locktime=0, sequence=0xFFFFFFFF):
        """A signed transaction that spends `coins`, and its outputs as coins.

        `outputs` is a list of (amount, lock) or (amount, lock, token). The
        fee is what is left over.
        """
        outputs = [(*out, None)[:3] for out in outputs]
        if total(coins) < sum(amount for amount, _, _ in outputs):
            raise ValueError("the outputs are worth more than the inputs")
        inputs = [TxIn(coin.txid, coin.vout, sequence=sequence) for coin in coins]
        fields = [TxOut(amount, (token.prefix() if token else b"") + lock.script) for amount, lock, token in outputs]
        tx = self._signed(Tx(version, inputs, fields, locktime), coins)
        txid = tx.txid()
        return tx, [Coin(txid, vout, amount, lock, token) for vout, (amount, lock, token) in enumerate(outputs)]

    def _signed(self, tx, coins):
        keys = sorted({wif for coin in coins for wif in coin.lock.keys})
        if keys:
            spent = [self._spent(coin) for coin in coins if coin.lock.keys]
            result = self.node.signrawtransactionwithkey(tx.hex(), keys, spent)
            tx = Tx.parse(bytes.fromhex(result["hex"]))
            keyless = {(coin.txid, coin.vout) for coin in coins if not coin.lock.keys}
            failures = [e for e in result.get("errors", []) if (e["txid"], e["vout"]) not in keyless]
            if failures:
                raise RuntimeError(f"the node could not sign: {failures}")
        for txin, coin in zip(tx.inputs, coins):
            if not coin.lock.keys:
                txin.script_sig = coin.lock.script_sig
        return tx

    @staticmethod
    def _spent(coin):
        """What `signrawtransactionwithkey` must know of a spent output."""
        spent = {"txid": coin.txid, "vout": coin.vout, "amount": to_coins(coin.amount)}
        spent["scriptPubKey"] = coin.lock.script.hex()
        if coin.lock.redeem_script is not None:
            spent["redeemScript"] = coin.lock.redeem_script.hex()
        if coin.token is not None:
            spent["tokenData"] = coin.token.json()
        return spent


# --------------------------------------------------------------------------
# The two nodes: build a block, check it on the miner, deliver it to the recorder
# --------------------------------------------------------------------------


@dataclasses.dataclass(frozen=True)
class Mined:
    """A block of the scenario."""

    hash: str
    height: int
    previous: str
    raw: bytes
    coinbase: Coin  # its first output


class Chain:
    """Builds blocks, has the miner check them, and delivers them to the recorder.

    The miner can leave its best chain for another branch (`checkout`), so
    the scenario can make competing blocks. The recorder gets every block the
    way a node gets it from a peer, and is never told which one is valid.
    """

    def __init__(self, miner, recorder, kit):
        self.miner, self.recorder, self.kit = miner, recorder, kit
        self.time = FIRST_BLOCK_TIME
        genesis_hash = miner.getblockhash(0)
        genesis = Mined(genesis_hash, 0, None, bytes.fromhex(miner.getblock(genesis_hash, 0)), None)
        self.blocks = {genesis.hash: genesis}
        self.tip = genesis  # of the miner
        self.coinbase = {}  # height -> coinbase coin, for the blocks mined as the main chain
        self.delivered = []  # hashes, in the order the recorder got the blocks
        self.connected = [genesis.hash]  # hashes, in the order the recorder first connected them
        self.cases = []  # (heights, text): where each special case is

    def case(self, text, *blocks):
        self.cases.append((sorted({block.height for block in blocks}), text))

    def _tick(self):
        self.time += BLOCK_INTERVAL
        self.miner.setmocktime(self.time)

    def mine(self, lock=None, txs=(), main=True):
        """One more block on the miner's tip, with `txs` after its coinbase in
        the order of their ids. The recorder does not get it yet. The coinbase
        pays the subsidy alone: the fees of the block are lost."""
        self._tick()
        height = self.tip.height + 1
        lock = lock or self.kit.usual_kinds[height % len(self.kit.usual_kinds)]
        block = build_block(self.tip.hash, height, self.time, lock.script, txs)
        refusal = self.miner.submitblock(block.serialize().hex())
        if refusal is not None:
            raise RuntimeError(f"the miner refused block {height}: {refusal}")
        return self._mined(block, height, lock, main)

    def mine_from_mempool(self, lock, txs):
        """A block that the miner builds from its mempool, which must hold
        `txs` alone. Its coinbase claims their fees."""
        self._tick()
        for tx in txs:
            self.miner.sendrawtransaction(tx.hex())
        [block_hash] = self.miner.generatetoaddress(1, lock.address)
        block = Block.parse(bytes.fromhex(self.miner.getblock(block_hash, 0)))
        if sorted(tx.txid() for tx in block.txs[1:]) != sorted(tx.txid() for tx in txs):
            raise RuntimeError("the miner did not take exactly the transactions given")
        return self._mined(block, self.tip.height + 1, lock, True)

    def _mined(self, block, height, lock, main):
        coinbase = Coin(block.txs[0].txid(), 0, block.txs[0].outputs[0].amount, lock)
        mined = Mined(block.hash(), height, block.previous(), block.serialize(), coinbase)
        if self.miner.getbestblockhash() != mined.hash or mined.previous != self.tip.hash:
            raise RuntimeError("the new block is not the tip of the miner")
        self.blocks[mined.hash] = self.tip = mined
        if main:
            self.coinbase[height] = coinbase
        return mined

    def checkout(self, target):
        """Make `target`, a block mined before, the tip of the miner again."""
        here, there, left = self.tip, target, None
        while here.hash != there.hash:  # walk both back to the block they share
            if here.height >= there.height:
                left, here = here, self.blocks[here.previous]
            else:
                there = self.blocks[there.previous]
        if left is not None:
            self.miner.invalidateblock(left.hash)
        if target.hash != here.hash:
            self.miner.reconsiderblock(target.hash)
        if self.miner.getbestblockhash() != target.hash:
            raise RuntimeError("the miner did not move to the block asked")
        self.tip = target

    def announce(self, blocks):
        """Give the recorder the headers alone, as a peer does before the blocks."""
        for block in blocks:
            self.recorder.submitheader(block.raw[:80].hex())

    def deliver(self, blocks):
        """Give the recorder the blocks, in this order."""
        for block in blocks:
            self.recorder.setmocktime(self.time)
            answer = self.recorder.submitblock(block.raw.hex())
            if answer not in (None, "inconclusive"):  # inconclusive: stored, not connected
                raise RuntimeError(f"the recorder refused block {block.height}: {answer}")
            self.delivered.append(block.hash)
            self._note_connected()

    def _note_connected(self):
        """Record the blocks that just joined the best chain of the recorder."""
        fresh, cursor = [], self.recorder.getbestblockhash()
        while cursor not in self.connected:
            fresh.append(cursor)
            cursor = self.blocks[cursor].previous
        self.connected += reversed(fresh)

    def extend(self, lock=None, txs=()):
        """Mine one block of the main chain and deliver it."""
        block = self.mine(lock, txs)
        self.deliver([block])
        return block

    def fill_to(self, height):
        """Mine and deliver blocks with a coinbase only, up to `height`."""
        while self.tip.height < height:
            self.extend()

    def mature(self, height):
        """The coinbase of the main chain at `height`, checked as spendable in the next block."""
        if self.tip.height + 1 - height < COINBASE_MATURITY:
            raise ValueError(f"the coinbase of block {height} is not mature")
        return self.coinbase[height]


# --------------------------------------------------------------------------
# The scenario: what the chain holds
# --------------------------------------------------------------------------


SPECIAL_AMOUNTS = [  # one for each path of the amount compression of the undo data, and more
    0, *(10**exponent for exponent in range(10)),  # 1 satoshi to 10 coins
    2, 9, 99, 546, 2 * COIN, 25 * COIN // 10, 25 * COIN, 123_456_789, 100_000_001, 99_999_999,
    12_345_678, 87_654_321, 0xFFFFFFFF, 0x100000000,
]  # fmt: skip
FEE = 10_000


def first_spends_later(child, parent):
    """In a block, `child` comes before `parent`, whose output it spends."""
    return child.txid() < parent.txid()


class Scenario:
    """The chain of the test data, step by step. The README lists the same cases."""

    def __init__(self, chain, kit):
        self.chain, self.kit = chain, kit
        self.kept = {}  # outputs that a later step spends, by name

    def run(self):
        self.coinbase_of_every_kind()  # heights 1 to 13
        self.early_disorder_and_stale_blocks()  # heights 30 to 65
        self.chain.fill_to(110)  # the coinbases of the first step are mature
        self.before_tokens()  # heights 111 to 115
        self.token_genesis()  # height 116
        self.spends_of_a_later_transaction()  # height 117
        self.token_spends_from_the_mempool()  # height 118
        self.large_block()  # height 119
        self.stale_blocks_with_tokens()  # heights 120 to 122
        self.late_disorder()  # heights 123 to 126
        self.chain.fill_to(130)

    def coinbase_of_every_kind(self):
        chain, k = self.chain, self.kit
        for lock in k.coinbase_kinds:
            chain.case(f"coinbase pays: {lock.kind}", chain.extend(lock))

    def early_disorder_and_stale_blocks(self):
        """Blocks with a coinbase only: out of order, replaced, never connected."""
        chain, k = self.chain, self.kit
        chain.fill_to(29)
        group = [chain.mine() for _ in range(3)]
        chain.announce(group)
        chain.deliver(reversed(group))
        chain.case("blocks received in the order 32, 31, 30", *group)

        chain.fill_to(39)
        fork = chain.tip
        first = chain.extend(k.pkh_a)
        chain.checkout(fork)
        rivals = [chain.mine(k.pkh_b, main=False) for _ in range(2)]
        chain.deliver(rivals)  # depth 1: the rivals replace `first`
        chain.checkout(first)
        back = [chain.mine(k.pkh_a) for _ in range(2)]
        # Depth 2: the node parks each block of `back` as it comes, because the
        # branch leaves the best chain more than one block below its tip
        # (-parkdeepreorg). It unparks the branch at once when the second
        # block gives it more work, and `first` is connected a second time.
        chain.deliver(back)
        chain.case("stale blocks that replaced block 40 (reorganisation of depth 1), then were replaced", *rivals)
        chain.case("block connected, replaced, then connected again: it has one undo record", first)
        chain.case("blocks that replaced the stale blocks 40 and 41 (reorganisation of depth 2)", *back)

        chain.fill_to(52)
        main_tip = chain.tip
        chain.checkout(chain.blocks[chain.recorder.getblockhash(49)])
        unused = [chain.mine(k.pkh_b, main=False) for _ in range(2)]
        chain.deliver(unused)  # less work than the best chain: stored only
        chain.checkout(main_tip)
        chain.case("stale blocks received and never connected, coinbase only", *unused)

        chain.fill_to(59)
        group = [chain.mine() for _ in range(6)]
        chain.announce(group)
        chain.deliver([group[i] for i in (1, 0, 5, 3, 4, 2)])
        chain.case("blocks received in the order 61, 60, 65, 63, 64, 62", *group)

    def before_tokens(self):
        """Spends of each kind of coinbase, and outputs that only the rules from
        before CashTokens allow: a script field that starts with 0xef."""
        chain, k, cb, kept = self.chain, self.kit, self.chain.mature, self.kept
        early_token = Token(shown(hashlib.sha256(b"haskoin-indexer: a category before tokens").digest()), 1)
        funds = [cb(1), cb(2), cb(3)]
        cases = [
            (1_000, k.bad_prefix_short), (1_000, k.bad_prefix_alone), (1_000, k.pkh_a, early_token),
            (1_000, k.wpkh_form), (1_000, k.wsh_form), (1_000, k.tr_form), (0, k.data(b"haskoin-indexer")),
        ]  # fmt: skip
        change = total(funds) - sum(out[0] for out in cases) - FEE
        t1, _ = k.pay(funds, [*cases, (change, k.pkh_a)])
        block = chain.extend(txs=[t1])
        chain.case("spends coinbases: p2pkh, p2pkh of an uncompressed key, p2sh multisig", block)
        chain.case("outputs whose script field starts with 0xef: a prefix cut short (ef00), 0xef alone, and a "
                   "valid token prefix (made before CashTokens: never spendable)", block)  # fmt: skip
        chain.case("outputs of the forms of P2WPKH, P2WSH and P2TR, and an OP_RETURN output", block)

        # Version 3 is allowed only before the upgrade of May 2023 (bad-txns-version after).
        t1, _ = k.pay([cb(4), cb(5)], [(100 * COIN - FEE, k.pkh_b)], version=3)
        t2, _ = k.pay([cb(6)], [(50 * COIN - FEE, k.pk_long_odd)])
        t3, _ = k.pay([cb(7)], [(50 * COIN - FEE, k.pk_long_even)])
        t4, (kept["kinds"],) = k.pay([cb(8), cb(9), cb(10), cb(11)], [(200 * COIN - FEE, k.pkh_a)])
        block = chain.extend(txs=[t1, t2, t3, t4])
        chain.case("spends coinbases: p2pk with keys 02 and 03 (one transaction, version 3), uncompressed "
                   "y even, y odd; bare multisig of 71 and of 267 bytes, OP_TRUE, empty script", block)  # fmt: skip
        chain.fill_to(UPGRADE9_HEIGHT)

    def token_genesis(self):
        """Two categories of tokens, with every kind of token on every kind of script."""
        chain, k, cb, kept = self.chain, self.kit, self.chain.mature, self.kept
        genesis = cb(13)  # its id becomes the category
        a = genesis.txid
        long_commitment = bytes(range(40))
        largest_commitment = bytes(range(128))
        huge = MAX_TOKEN_AMOUNT - (1_000 + 2**32 + 1 + 7 + 5)  # the category then holds the most it can
        outputs = [
            (10_000, k.pkh_a, Token(a, 1_000)),
            (10_000, k.pkh_b, Token(a, 0, "none", bytes.fromhex("c0ffee"))),
            (10_000, k.sh_multisig, Token(a, 2**32, "mutable", b"\x01")),
            (10_000, k.sh32_multisig, Token(a, 0, "minting")),
            (10_000, k.pkh_long, Token(a, 1, "none")),
            (10_000, k.pk_even, Token(a, 7)),
            (10_000, k.op_true, Token(a, 0, "none", long_commitment)),
            (10_000, k.multisig, Token(a, 5)),
            (10_000, k.pkh_a, Token(a, 0, "mutable", largest_commitment)),
            (10_000, k.pkh_b, Token(a, huge)),
        ]
        change = genesis.amount - sum(out[0] for out in outputs) - FEE
        g1, coins = k.pay([genesis], [*outputs, (change, k.pkh_a)])
        names = ["ft", "nft", "both p2sh", "minting p2sh32", "both no commitment", "p2pk", "op_true",
                 "bare multisig", "128 bytes", "huge"]  # fmt: skip
        kept.update({f"A {name}": coin for name, coin in zip(names, coins)})

        b = cb(12).txid  # a P2SH32 coinbase, spent with its redeem script
        g2, (kept["B minting"], kept["B ft"], _) = k.pay(
            [cb(12)],
            [(10_000, k.pkh_a, Token(b, 0, "minting", b"\xb0")), (10_000, k.sh32_multisig, Token(b, 300)),
             (cb(12).amount - 20_000 - FEE, k.pkh_b)],
        )  # fmt: skip
        block = chain.extend(txs=[g1, g2])
        chain.case("token genesis of two categories: fungible, immutable, mutable and minting tokens, with and "
                   "without commitment, on p2pkh, p2sh, p2sh32, p2pk, bare multisig and OP_TRUE; commitments "
                   "of 40 and 128 bytes; fungible amounts of 2^32 and of nearly 2^63", block)  # fmt: skip
        chain.case("spends a p2sh32 coinbase", block)

    def spends_of_a_later_transaction(self):
        """Chains of transactions in one block, which orders them by id: a
        transaction may spend an output of one that comes after it."""
        chain, k, cb = self.chain, self.kit, self.chain.mature
        parents, outs = [], []
        for height in (14, 15, 16):
            coin = cb(height)
            tx, coins = k.pay([coin], [(10 * COIN, k.op_true), (10 * COIN, k.op_true), (coin.amount - 20 * COIN - FEE, k.pkh_a)])
            parents.append(tx)
            outs.append(coins)
        p1, p2, p3 = parents

        def spender(coins, lock, wanted):
            """A transaction of no signature that spends `coins`, with the first
            lock time that puts it where `wanted` says among the others."""
            for locktime in range(1000):
                tx, made = k.pay(coins, [(total(coins) - FEE, lock)], locktime=locktime)
                if wanted(tx):
                    return tx, made
            raise RuntimeError("no lock time gives the order asked")

        c1, _ = spender([outs[0][0]], k.pkh_b, lambda tx: first_spends_later(tx, p1))
        c2, _ = spender([outs[1][0]], k.pkh_b, lambda tx: not first_spends_later(tx, p2))
        d3, (d3_out,) = spender([outs[2][0]], k.drop_true, lambda tx: not first_spends_later(tx, p3))
        e3, _ = spender([d3_out], k.pkh_b, lambda tx: tx.txid() < p3.txid() < d3.txid())
        low, high = sorted([p1, p2], key=lambda tx: tx.txid())
        w, _ = spender([outs[0][1], outs[1][1]], k.pkh_a, lambda tx: low.txid() < tx.txid() < high.txid())
        block = chain.extend(txs=[*parents, c1, c2, d3, e3, w])
        named = {p1.txid(): "P1", p2.txid(): "P2", p3.txid(): "P3", c1.txid(): "C1", c2.txid(): "C2",
                 d3.txid(): "D3", e3.txid(): "E3", w.txid(): "W"}  # fmt: skip
        order = [named[tx.txid()] for tx in Block.parse(block.raw).txs[1:]]
        chain.case("transactions that spend outputs of transactions after them, and before them, in the same "
                   f"block (order of the block: {', '.join(order)})", block)  # fmt: skip

    def token_spends_from_the_mempool(self):
        """Spends of token outputs of each kind of script, so that the undo
        data holds tokens. The miner builds the block from its mempool."""
        chain, k, kept = self.chain, self.kit, self.kept
        a, b = kept["A ft"].token.category, kept["B ft"].token.category
        fee_coin = kept["kinds"]
        s1, (s1_ft, _, _) = k.pay(
            [kept["A ft"], kept["A nft"]],
            [(6_000, k.pkh_b, Token(a, 600)), (6_000, k.sh32_multisig, Token(a, 400)),
             (3_000, k.pkh_a, Token(a, 0, "none", bytes.fromhex("c0ffee")))],
        )  # fmt: skip
        s2, _ = k.pay(
            [kept["A minting p2sh32"], fee_coin],
            [(10_000, k.sh32_multisig, Token(a, 0, "minting")), (10_000, k.pkh_b, Token(a, 0, "none", b"\x02")),
             (fee_coin.amount - 10_000 - FEE, k.pkh_a)],
        )  # fmt: skip
        s3, _ = k.pay([kept["A op_true"]], [(10_000 - FEE // 2, k.pkh_a, kept["A op_true"].token)])
        s4, _ = k.pay([kept["A both p2sh"]], [(10_000 - FEE // 2, k.pkh_a, Token(a, 2**32, "mutable", b"\x01\x02"))])
        s5, _ = k.pay(
            [kept["B minting"], kept["B ft"]],
            [(8_000, k.pkh_b, Token(b, 300)), (7_000, k.pkh_a, Token(b, 0, "minting", b"\xb0"))],
        )  # fmt: skip
        s6, _ = k.pay([s1_ft], [(4_000, k.pkh_a, Token(a, 600))])
        block = chain.mine_from_mempool(k.pkh_a, [s1, s2, s3, s4, s5, s6])
        chain.deliver([block])
        first = "S6, the spender," if first_spends_later(s6, s1) else "S1, the spent,"
        chain.case("spends of token outputs on p2pkh, p2sh, p2sh32 and OP_TRUE, and a token output spent in its "
                   f"own block ({first} comes first); a block from the mempool, whose coinbase claims the fees",
                   block)  # fmt: skip

    def large_block(self):
        """A block of 258 transactions: one with 256 outputs, 255 that each spend
        one of them, and one with 255 inputs that spends theirs, in the order of
        their ids, so that many spends point forwards and many backwards."""
        chain, k, cb = self.chain, self.kit, self.chain.mature
        funds = [cb(17), cb(18), cb(19)]
        amounts = SPECIAL_AMOUNTS + [1_000 + (n * 7_919) % 1_999_000 for n in range(255 - len(SPECIAL_AMOUNTS))]
        change = total(funds) - sum(amounts) - FEE
        fan_out, fanned = k.pay(funds, [*((amount, k.op_true) for amount in amounts), (change, k.pkh_a)])
        children = [k.pay([coin], [(coin.amount, k.drop_true)]) for coin in fanned[:255]]
        made = [coin for _, (coin,) in children]
        fan_in, _ = k.pay(made, [(total(made), k.pkh_b)])
        block = chain.extend(txs=[fan_out, *(tx for tx, _ in children), fan_in])
        txids = [tx.txid() for tx in Block.parse(block.raw).txs]
        place = {txid: n for n, txid in enumerate(txids)}
        later = sum(place[tx.txid()] < place[fan_out.txid()] for tx, _ in children)
        later += sum(place[fan_in.txid()] < place[tx.txid()] for tx, _ in children)
        chain.case(f"block of {len(txids)} transactions: one with 256 outputs of every special amount, 255 that "
                   f"spend one each, one with 255 inputs; {later} spends of a transaction later in the block, "
                   f"{2 * 255 - later} of an earlier one", block)  # fmt: skip

    def stale_blocks_with_tokens(self):
        chain, k, kept = self.chain, self.kit, self.kept
        fork = chain.tip
        a = kept["A bare multisig"].token.category
        x, _ = k.pay([kept["A bare multisig"]], [(10_000 - FEE // 2, k.pkh_a, Token(a, 5))])
        stale = chain.mine(k.pkh_b, [x], main=False)
        chain.deliver([stale])
        chain.checkout(fork)
        main = [chain.mine(), chain.mine()]
        chain.deliver(main)  # depth 1: the stale block is connected, then replaced
        chain.case("stale block that spends a token output on a bare multisig script, connected then replaced "
                   "(reorganisation of depth 1): the main chain never spends that output", stale)  # fmt: skip
        chain.case("blocks that replaced it", *main)

        y, _ = k.pay([kept["A both no commitment"]], [(10_000 - FEE // 2, k.pkh_b, kept["A both no commitment"].token)])
        chain.checkout(main[0])
        unused = chain.mine(k.pkh_b, [y], main=False)
        chain.deliver([unused])  # less work than the best chain: stored only
        chain.checkout(main[-1])
        chain.case("stale block with a token spend, received and never connected", unused)
        chain.extend()

    def late_disorder(self):
        chain = self.chain
        group = [chain.mine() for _ in range(4)]
        chain.announce(group)
        chain.deliver([group[i] for i in (3, 1, 2, 0)])
        chain.case("blocks received in the order 126, 124, 125, 123", *group)


# --------------------------------------------------------------------------
# What the recorder says of its blocks
# --------------------------------------------------------------------------


def describe_block(node, block_hash):
    block = node.getblock(block_hash, 3)
    return {
        "height": block["height"],
        "hash": block["hash"],
        "previous": block.get("previousblockhash"),
        "header": node.getblockheader(block_hash, False),
        "tx_count": block["nTx"],
        "size": block["size"],
        "transactions": [describe_tx(tx) for tx in block["tx"]],
    }


def describe_tx(tx):
    return {
        "txid": tx["txid"],
        "size": tx["size"],
        "fee": to_satoshis(tx["fee"]) if "fee" in tx else None,
        "inputs": [describe_input(txin) for txin in tx["vin"]],
        "outputs": [describe_output(txout) for txout in tx["vout"]],
    }


def describe_tokens(told):
    """The node's word on the tokens of an output, and the prefix it stands for."""
    if told is None:
        return {"token": None, "token_prefix": None}
    return {"token": told, "token_prefix": Token.of_json(told).prefix().hex()}


def describe_input(txin):
    if "coinbase" in txin:
        return {"coinbase": True}
    spent = txin.get("prevout")  # absent when the node has no undo data for the block
    prevout = spent and {
        "height": spent["height"],
        "from_coinbase": spent["generated"],
        "amount": to_satoshis(spent["value"]),
        "script": spent["scriptPubKey"]["hex"],
        **describe_tokens(spent.get("tokenData")),
    }
    return {"coinbase": False, "txid": txin["txid"], "vout": txin["vout"], "prevout": prevout}


def describe_output(txout):
    script = txout["scriptPubKey"]
    return {
        "amount": to_satoshis(txout["value"]),
        "script": script["hex"],
        **describe_tokens(txout.get("tokenData")),
        "type": script["type"],
        "addresses": script.get("addresses", []),
    }


def describe_chain(chain):
    """The main chain and the stale blocks, as the recorder describes them."""
    node = chain.recorder
    main = [describe_block(node, node.getblockhash(height)) for height in range(node.getblockcount() + 1)]
    on_main = {block["hash"] for block in main}
    stale = []
    for block_hash in chain.delivered:
        if block_hash not in on_main:
            stale.append({"connected": block_hash in chain.connected, **describe_block(node, block_hash)})
    stale.sort(key=lambda block: (block["height"], block["hash"]))
    check_chain_tips(node, stale)
    return main, stale


def check_chain_tips(node, stale):
    """The node's own word on each stale branch must agree with what we saw."""
    connected = {block["hash"]: block["connected"] for block in stale}
    for tip in node.getchaintips():
        if tip["status"] == "active":
            continue
        if tip["status"] not in ("valid-fork", "valid-headers", "parked"):
            raise RuntimeError(f"a branch of the recorder is {tip['status']}")
        # valid-fork: fully validated, so connected once. valid-headers: never.
        # parked: never, because the node set it aside when it came, as a
        # branch that leaves the best chain more than one block below its tip.
        if connected[tip["hash"]] != (tip["status"] == "valid-fork"):
            raise RuntimeError(f"the recorder says {tip['status']} of block {tip['hash']}")


# --------------------------------------------------------------------------
# The files of the recorder
# --------------------------------------------------------------------------


def records(data, trailer):
    """The records of a file: (offset of the content, its length).

    A record is the 4 magic bytes, a length of 4 bytes, the content, and a
    trailer of fixed size (the checksum of an undo record). Returns also the
    offset where the records end.
    """
    found, pos = [], 0
    while data[pos : pos + 4] == DISK_MAGIC:
        size = int.from_bytes(data[pos + 4 : pos + 8], "little")
        found.append((pos + 8, size))
        pos += 8 + size + trailer
    if pos > len(data):
        raise ValueError("the last record is cut")
    return found, pos


def trailer_of(name):
    return 32 if name.startswith("rev") else 0


def copy_block_files(source, target):
    """Copy the block files and the undo files of the recorder.

    Each file loses the zero bytes that the node reserved after its last
    record (16 MiB at a time for a block file, 1 MiB for an undo file), and
    nothing else. Returns the count of bytes cut from each file.
    """
    cut = {}
    if target.exists():
        shutil.rmtree(target)
    target.mkdir(parents=True)
    for path in sorted(source.iterdir()):
        if re.fullmatch(r"(blk|rev)\d{5}\.dat", path.name):
            data = path.read_bytes()
            _, end = records(data, trailer_of(path.name))
            if any(data[end:]):
                raise RuntimeError(f"{path.name}: bytes that are not zero after the last record")
            (target / path.name).write_bytes(data[:end])
            cut[path.name] = len(data) - end
        elif path.name not in ("index", ".lock"):
            raise RuntimeError(f"unexpected file in the blocks folder: {path.name}")
    return cut


def read_block_files(folder):
    """The content and the records of each file: name -> (data, records, end)."""
    files = {}
    for path in sorted(folder.glob("*.dat")):
        data = path.read_bytes()
        files[path.name] = (data, *records(data, trailer_of(path.name)))
    return files


def survey(folder, zeros_cut, connected=()):
    """Where each block and each undo record is in the files (`files.json`).

    Nothing here comes from the node: a block is named by the hash of its
    header, and an undo record by the block whose parent gives its checksum.
    `zeros_cut` is what `copy_block_files` returned, and `connected` the order
    in which the recorder connected the blocks (see `undo_owners`).
    """
    files = read_block_files(folder)
    layout = {"block_files": [], "undo_files": []}
    parents = {}  # number of a file -> hash of each of its blocks -> hash of the parent, as bytes
    for name, (data, found, end) in files.items():  # the block files come first
        sizes = {"file": name, "file_size": len(data), "records_end": end, "zeros_cut": zeros_cut[name]}
        if name.startswith("blk"):
            headers = [data[offset : offset + 80] for offset, _ in found]
            hashes = [shown(sha256d(header)) for header in headers]
            parents[name[3:]] = {block_hash: header[4:36] for block_hash, header in zip(hashes, headers)}
            blocks = [{"offset": offset, "size": size, "hash": h} for (offset, size), h in zip(found, hashes)]
            layout["block_files"].append({**sizes, "blocks": blocks})
        else:
            undos = [(data[offset : offset + size], data[offset + size : offset + size + 32]) for offset, size in found]
            owners = undo_owners(undos, parents.get(name[3:], {}), connected)
            entries = [
                {"offset": offset, "size": size, "checksum": checksum.hex(), "block": owner}
                for (offset, size), (_, checksum), owner in zip(found, undos, owners)
            ]
            layout["undo_files"].append({**sizes, "records": entries})
    return layout


def undo_owners(undos, parents, connected):
    """The block of each undo record of a file, given as (undo data, checksum).

    It is a block of the block file of the same number, whose parent gives the
    checksum. Two blocks with the same parent and the same spent outputs give
    the same checksum: the one connected first then owns the first record.
    When `connected` is empty, it is the first in the block file.
    """
    rank = {block_hash: index for index, block_hash in enumerate(connected)}
    owners = []
    for undo, checksum in undos:
        fits = [h for h, parent in parents.items() if h not in owners and sha256d(parent + undo) == checksum]
        if not fits:
            raise RuntimeError("no block gives the checksum of an undo record")
        owners.append(min(fits, key=lambda block_hash: rank.get(block_hash, len(rank))))
    return owners


# --------------------------------------------------------------------------
# The undo data, decoded to compare it with what the node said
# --------------------------------------------------------------------------

SECP256K1_P = 2**256 - 2**32 - 977


def decompress_amount(code):
    """The inverse of CompressAmount, of the node's compressor.cpp."""
    if code == 0:
        return 0
    code -= 1
    code, exponent = divmod(code, 10)
    if exponent < 9:
        code, digit = divmod(code, 9)
        amount = code * 10 + digit + 1
    else:
        amount = code + 1
    return amount * 10**exponent


def read_compressed_script(reader):
    """A script field of the undo data: (the form it is stored in, the field)."""
    form = reader.core_varint()
    if form == 0:
        return form, b"\x76\xa9\x14" + reader.take(20) + b"\x88\xac"
    if form == 1:
        return form, b"\xa9\x14" + reader.take(20) + b"\x87"
    if form in (2, 3):
        return form, push(bytes([form]) + reader.take(32)) + OP_CHECKSIG
    if form in (4, 5):
        x = reader.take(32)
        y = pow(int.from_bytes(x, "big") ** 3 + 7, (SECP256K1_P + 1) // 4, SECP256K1_P)
        if y % 2 != form % 2:
            y = SECP256K1_P - y
        return form, push(b"\x04" + x + y.to_bytes(32, "big")) + OP_CHECKSIG
    return "raw", reader.take(form - 6)  # forms 0 to 5 are taken, so the length is stored plus 6


def read_block_undo(data):
    """The spent outputs of a block: one list for each transaction but the coinbase."""
    reader = Reader(data)
    block = []
    for _ in range(reader.compact_size()):
        spent = []
        for _ in range(reader.compact_size()):
            code = reader.core_varint()
            height, from_coinbase = code >> 1, bool(code & 1)
            if height > 0 and reader.core_varint() != 0:  # a version field that old nodes wrote
                raise ValueError("the undo data has a version that is not 0")
            amount = decompress_amount(reader.core_varint())
            form, field = read_compressed_script(reader)
            spent.append({"height": height, "from_coinbase": from_coinbase, "amount": amount,
                          **field_as_told(field), "form": form})  # fmt: skip
        block.append(spent)
    if not reader.at_end():
        raise ValueError("bytes left after the undo data")
    return block


def field_as_told(field):
    """A script field as the node describes it: the locking script, the
    tokens and their prefix, from the bytes alone."""
    token, prefix, script = split_token_prefix(field)
    return {
        "script": script.hex(),
        "token": token and token.json(),
        "token_prefix": prefix.hex() or None,
    }


# --------------------------------------------------------------------------
# The check of the files against the node's description
# --------------------------------------------------------------------------


def load(folder, name):
    return json.loads((folder / name).read_text())


def save(folder, name, value):
    (folder / name).write_text(json.dumps(value, indent=1) + "\n")


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def check_block_bytes(raw, told):
    """The bytes of a block against the node's description of it."""
    block = Block.parse(raw)
    where = f"block {told['height']} {told['hash']}"
    require(raw[:80].hex() == told["header"], f"{where}: header")
    require(block.previous() == (told["previous"] or "00" * 32), f"{where}: previous hash")
    require(len(raw) == told["size"], f"{where}: size")
    require(len(block.txs) == told["tx_count"] == len(told["transactions"]), f"{where}: count of transactions")
    require(merkle_root([tx.txid() for tx in block.txs]) == raw[36:68], f"{where}: merkle root")
    txids = [tx.txid() for tx in block.txs]
    if told["height"] > 0:
        require(txids[1:] == sorted(set(txids[1:])), f"{where}: transactions not in the order of their ids")
    for tx, tx_told in zip(block.txs, told["transactions"]):
        require((tx.txid(), len(tx.serialize())) == (tx_told["txid"], tx_told["size"]), f"{where}: ids")
        outputs = [{"amount": out.amount, **field_as_told(out.script)} for out in tx.outputs]
        expected = [{key: out[key] for key in ("amount", "script", "token", "token_prefix")} for out in tx_told["outputs"]]
        require(outputs == expected, f"{where}: outputs of {tx.txid()}")
        if tx_told["inputs"][0]["coinbase"]:
            inputs_told = [("00" * 32, 0xFFFFFFFF)]
        else:
            inputs_told = [(txin["txid"], txin["vout"]) for txin in tx_told["inputs"]]
        require([(txin.txid, txin.vout) for txin in tx.inputs] == inputs_told, f"{where}: inputs")


def check_undo_bytes(undo, told):
    """The undo data of a block against the spent outputs that the node gave."""
    where = f"undo of block {told['height']} {told['hash']}"
    decoded = read_block_undo(undo)
    expected = [[txin["prevout"] for txin in tx["inputs"]] for tx in told["transactions"][1:]]
    plain = [[{key: coin[key] for key in coin if key != "form"} for coin in spent] for spent in decoded]
    require(plain == expected, f"{where}: spent outputs")
    for tx, spent in zip(told["transactions"][1:], decoded):
        paid = sum(out["amount"] for out in tx["outputs"])
        require(tx["fee"] == sum(coin["amount"] for coin in spent) - paid, f"{where}: fee")
    return [coin for spent in decoded for coin in spent]


def was_connected(block):
    return block.get("connected", True)  # only a stale block has the field


def check_descriptions(main, stale, described):
    """The two JSON files alone: one chain from the first block, and stale blocks tied to it."""
    require(len(described) == len(main) + len(stale), "a block is described twice")
    require([block["height"] for block in main] == list(range(len(main))), "main chain: heights")
    for below, above in zip(main, main[1:]):
        require(above["previous"] == below["hash"], f"main chain: block {above['height']} does not follow")
    for block in stale:
        parent = described[block["previous"]]
        require(parent["height"] + 1 == block["height"], f"stale block {block['hash']}: height")
        require(was_connected(parent) or not block["connected"], "connected block on a parent that was not")


def check_layout(folder, layout, connected):
    """`files.json` against a new survey of the files."""
    zeros_cut = {entry["file"]: entry["zeros_cut"] for entry in layout["block_files"] + layout["undo_files"]}
    found = survey(folder / "blocks", zeros_cut, connected or ())
    if connected is None:
        # Two blocks can give the same checksum, and only the run that made
        # the files knows which was connected first. So take the owner that
        # files.json names: `check_undo_records` checks it.
        for entry, written in zip(found["undo_files"], layout["undo_files"]):
            for record, known in zip(entry["records"], written["records"]):
                record["block"] = known["block"]
    require(found == layout, "files.json does not match the files")


def check_plain_files(folder, files):
    """No key masks the files: there is no xor.dat, and every record starts
    with the magic bytes as they are, at the first byte of its file."""
    require(not (folder / "xor.dat").exists(), "xor.dat: Bitcoin Cash Node writes none")
    for name, (data, found, end) in files.items():
        require(found and found[0][0] == 8 and end == len(data), f"{name}: not plain records from start to end")


def check_blocks(layout, files, described):
    """Each block of the files against its description. Returns the file of each block."""
    file_of = {}
    for entry in layout["block_files"]:
        data = files[entry["file"]][0]
        for record in entry["blocks"]:
            block_hash = record["hash"]
            require(block_hash in described, f"{entry['file']}: block {block_hash} is not described")
            require(block_hash not in file_of, f"block {block_hash} is in the files twice")
            check_block_bytes(data[record["offset"] : record["offset"] + record["size"]], described[block_hash])
            file_of[block_hash] = entry["file"]
    require(set(file_of) == set(described), "a described block is not in the files")
    return file_of


def check_undo_records(layout, files, described, file_of, connected):
    """Each undo record against the block that owns it. Returns the spent outputs."""
    spent, owners = [], []
    for entry in layout["undo_files"]:
        data = files[entry["file"]][0]
        for record in entry["records"]:
            block = described[record["block"]]
            where = f"undo record of block {block['height']} {block['hash']}"
            require(file_of[block["hash"]][3:] == entry["file"][3:], f"{where}: in a file of another number")
            require(was_connected(block), f"{where}: the block was never connected")
            undo = data[record["offset"] : record["offset"] + record["size"]]
            require(sha256d(unshown(block["previous"]) + undo).hex() == record["checksum"], f"{where}: checksum")
            spent += check_undo_bytes(undo, block)
            owners.append(block["hash"])
        if connected is not None:
            order = [connected.index(record["block"]) for record in entry["records"]]
            require(order == sorted(order), f"{entry['file']}: records not in the order of connection")
    # Every block that was connected has one record, but the first block of the chain.
    expected = {block["hash"] for block in described.values() if was_connected(block) and block["previous"]}
    require(len(owners) == len(set(owners)) and set(owners) == expected, "connected blocks and undo records differ")
    return spent


def verify(folder, connected=None):
    """Check the files of `folder` against its JSON files. Returns a report.

    `connected` is the order in which the recorder connected the blocks, known
    only in the run that made the files.
    """
    main, stale, layout = (load(folder, name) for name in ("chain.json", "stale.json", "files.json"))
    described = {block["hash"]: block for block in main + stale}
    check_descriptions(main, stale, described)
    files = read_block_files(folder / "blocks")
    check_plain_files(folder / "blocks", files)
    check_layout(folder, layout, connected)
    file_of = check_blocks(layout, files, described)
    spent = check_undo_records(layout, files, described, file_of, connected)
    return coverage(main, stale, layout, spent)


def tally(values):
    counts = {}
    for value in values:
        counts[value] = counts.get(value, 0) + 1
    return dict(sorted(counts.items()))


def coverage(main, stale, layout, spent):
    """What the test data holds, with a check that each case it is made for is there."""
    facts = measure(main, stale, layout, spent)
    require(facts["places where a block file holds a main-chain block before a lower one"] >= 3, "blocks in order")
    forms = set(facts["spent outputs in the undo files, by stored form"])
    require(forms == {"0", "1", "2", "3", "4", "5", "raw"}, "a form of the undo data is missing")
    token_kinds = facts["spent outputs with tokens in the undo files, by the node's name for the locking script"]
    require(set(token_kinds) >= {"pubkeyhash", "scripthash", "script"}, "a kind of token output is never spent")
    require(facts["spent outputs with tokens on p2sh32"] > 0, "no token output on p2sh32 is spent")
    require(all(facts["spends inside one block of a transaction later, and earlier"]), "spends inside a block")
    require(facts["outputs whose script field starts with 0xef and holds no tokens"] >= 2, "no bad token prefix")
    require(facts["unspent outputs with tokens, of the main chain"] >= 5, "too few unspent token outputs")
    require(all(facts["spent amounts of 0 and of 1 satoshi"]), "no spent amount of 0 or of 1 satoshi")
    require(0 < facts["stale blocks never connected"] < facts["stale blocks"], "stale blocks of both sorts needed")
    require(facts["most transactions in a block"] > 252, "no block with more than 252 transactions")
    require(facts["most inputs in a transaction"] > 252, "no transaction with more than 252 inputs")
    require(facts["most outputs in a transaction"] > 252, "no transaction with more than 252 outputs")
    return facts


def measure(main, stale, layout, spent):
    height_of = {block["hash"]: block["height"] for block in main}
    in_file_order = [[height_of.get(record["hash"]) for record in entry["blocks"]] for entry in layout["block_files"]]
    out_of_order = sum(
        1 for heights in in_file_order for a, b in zip(heights, heights[1:]) if a is not None and b is not None and a > b
    )
    txs = [tx for block in main for tx in block["transactions"]]
    outputs = [out for tx in txs for out in tx["outputs"]]
    kind_of = {out["script"]: out["type"] for block in main + stale for tx in block["transactions"] for out in tx["outputs"]}
    spent_on_main = {(txin["txid"], txin["vout"]) for tx in txs for txin in tx["inputs"] if not txin["coinbase"]}
    unspent = [out for tx in txs for vout, out in enumerate(tx["outputs"]) if (tx["txid"], vout) not in spent_on_main]
    inside = [0, 0]  # spends of a transaction later in the same block, and earlier
    for block in main:
        place = {tx["txid"]: n for n, tx in enumerate(block["transactions"])}
        for n, tx in enumerate(block["transactions"]):
            for txin in tx["inputs"]:
                if not txin["coinbase"] and txin["txid"] in place:
                    inside[place[txin["txid"]] < n] += 1
    with_tokens = [coin for coin in spent if coin["token"]]
    return {
        "blocks of the main chain": len(main),
        "stale blocks": len(stale),
        "stale blocks never connected": sum(not block["connected"] for block in stale),
        "block files": len(layout["block_files"]),
        "undo files": len(layout["undo_files"]),
        "undo records": sum(len(entry["records"]) for entry in layout["undo_files"]),
        "places where a block file holds a main-chain block before a lower one": out_of_order,
        "transactions of the main chain": len(txs),
        "blocks with a coinbase only": sum(block["tx_count"] == 1 for block in main),
        "most transactions in a block": max(block["tx_count"] for block in main),
        "most inputs in a transaction": max(len(tx["inputs"]) for tx in txs),
        "most outputs in a transaction": max(len(tx["outputs"]) for tx in txs),
        "spends inside one block of a transaction later, and earlier": inside,
        "spent outputs in the undo files, by stored form": tally(str(coin["form"]) for coin in spent),
        "spent outputs in the undo files, by the node's name for the locking script": tally(
            kind_of[coin["script"]] for coin in spent
        ),
        "spent outputs with tokens in the undo files, by the node's name for the locking script": tally(
            kind_of[coin["script"]] for coin in with_tokens
        ),
        "spent outputs with tokens on p2sh32": sum(coin["script"].startswith("aa20") for coin in with_tokens),
        "spent outputs that come from a coinbase": sum(coin["from_coinbase"] for coin in spent),
        "longest script field stored raw in the undo files": max(
            len(c["script"]) // 2 + len(c["token_prefix"] or "") // 2 for c in spent if c["form"] == "raw"
        ),
        "spent amounts of 0 and of 1 satoshi": [sum(coin["amount"] == n for coin in spent) for n in (0, 1)],
        "outputs with tokens, of the main chain": sum(out["token"] is not None for out in outputs),
        "unspent outputs with tokens, of the main chain": sum(out["token"] is not None for out in unspent),
        "outputs whose script field starts with 0xef and holds no tokens": sum(
            out["token"] is None and out["script"].startswith("ef") for out in outputs
        ),
        "outputs of the main chain that it never spends, by the node's name for the script": tally(
            out["type"] for out in unspent
        ),
    }


# --------------------------------------------------------------------------
# The command
# --------------------------------------------------------------------------


def generate(bitcoind, workdir, out):
    miner = recorder = None
    try:
        miner = Node(bitcoind, workdir / "miner")
        recorder = Node(bitcoind, workdir / "recorder", "-disablewallet")
        version = recorder.getnetworkinfo()["subversion"]
        if "Bitcoin Cash Node" not in version:
            raise RuntimeError(f"{bitcoind} is {version}, not Bitcoin Cash Node")
        kit = Kit(miner)
        chain = Chain(miner, recorder, kit)
        scenario = Scenario(chain, kit)
        scenario.run()
        if recorder.getbestblockhash() != miner.getbestblockhash():
            raise RuntimeError("the two nodes do not agree on the best block")
        main, stale = describe_chain(chain)
    finally:
        for node in (miner, recorder):
            if node is not None:
                node.stop()
    zeros_cut = copy_block_files(recorder.datadir / "regtest" / "blocks", out / "blocks")
    save(out, "chain.json", main)
    save(out, "stale.json", stale)
    save(out, "files.json", survey(out / "blocks", zeros_cut, chain.connected))
    print(f"Made by {version}")
    print("\nWhere each case is (height: case):")
    for heights, text in sorted(chain.cases):
        print(f"  {', '.join(map(str, heights))}: {text}")
    return chain.connected


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--bitcoind", help="the bitcoind of Bitcoin Cash Node to run")
    parser.add_argument("--workdir", type=pathlib.Path, help="an empty folder for the two data directories")
    parser.add_argument("--out", type=pathlib.Path, default=HERE, help="where the test data goes (default: here)")
    parser.add_argument("--check", action="store_true", help="only check the files that are there")
    args = parser.parse_args()
    connected = None
    if not args.check:
        if args.bitcoind is None:
            parser.error("--bitcoind is needed to make the data")
        if args.workdir is None:
            with tempfile.TemporaryDirectory() as workdir:
                connected = generate(args.bitcoind, pathlib.Path(workdir), args.out)
        else:
            connected = generate(args.bitcoind, args.workdir, args.out)
    report = verify(args.out, connected)
    print("\nChecked:")
    for name, value in report.items():
        print(f"  {name}: {value}")


if __name__ == "__main__":
    main()
