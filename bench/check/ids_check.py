# A check of the table of ids of an index, INDEX/ids.dat, which shares no
# code with the indexer: record N must be the id of transaction N of the
# chain, the double SHA-256 of the transaction without its witness, in the
# byte order of the hash.
#
#   python3 -I bench/check/ids_check.py BLOCKS INDEX [HEIGHT...]
#
# BLOCKS is the blocks folder of the node, blk*.dat and xor.dat, read
# only, and INDEX a folder of the index with its manifest. The undo files
# and every other file of the index are not read.
#
# What is independent of the indexer:
#
#   - The chain is mapped here: the start of every record of the block
#     files, the hash of each header, and the headers linked back from the
#     block that the manifest names to a block with no parent. The count
#     of transactions of each block, from its record, gives the number of
#     the first transaction of each block. The chain must have the height
#     and the count of transactions of the manifest.
#   - Each block of the sample is parsed here, each transaction hashed,
#     and the merkle root of the ids must be the one of the header: so the
#     ids compared are those that the chain commits to.
#   - INDEX/ids.dat is what is under test: the records of the transactions
#     of each block of the sample, read at 32 times their number.
#
# The sample is the heights given, or by default: the first block, the
# last one, a block in each sixteenth of the chain, the three blocks with
# the most transactions, and, on mainnet, the four blocks whose coinbases
# share an id two by two (91,722 and 91,880, 91,812 and 91,842, BIP 30):
# both records of each pair must hold the same id.
#
# Exits with 0 when every check passes, 1 when one fails, 2 when it cannot
# run. The map reads 97 bytes of each record of the block files: for
# mainnet, 978,000 reads at as many places.
import hashlib, os, struct, sys

MAGICS = {
    bytes.fromhex("f9beb4d9"): "mainnet",
    bytes.fromhex("1c163f28"): "testnet4",
    bytes.fromhex("fabfb5da"): "regtest",
}
# The pairs of blocks of mainnet whose coinbases have the same id
TWINS = [(91722, 91880), (91812, 91842)]
ID = 32


def stop(message):
    print(message, file=sys.stderr)
    sys.exit(2)


def sha256d(data):
    return hashlib.sha256(hashlib.sha256(data).digest()).digest()


class Masked:
    """A file of the node, unmasked with the key of xor.dat as it is read."""

    def __init__(self, path, key):
        self.file = open(path, "rb")
        self.key = key

    def read(self, offset, size):
        self.file.seek(offset)
        data = self.file.read(size)
        if not any(self.key):
            return data
        return bytes(b ^ self.key[(offset + i) % 8] for i, b in enumerate(data))

    def close(self):
        self.file.close()


def compact(data, at):
    """A compact size of the node at a place: its value and the place after it."""
    first = data[at]
    if first < 0xFD:
        return first, at + 1
    width = {0xFD: 2, 0xFE: 4, 0xFF: 8}[first]
    return int.from_bytes(data[at + 1 : at + 1 + width], "little"), at + 1 + width


def map_files(folder, key):
    """Every block of the block files: its hash to the hash of its parent,
    its file, the offset of its header and its size, and its count of
    transactions. Also the network of the magic bytes."""
    blocks, network = {}, None
    names = sorted(n for n in os.listdir(folder) if n.startswith("blk") and n.endswith(".dat"))
    if not names:
        stop(f"no block file in {folder}")
    for name in names:
        number = int(name[3:-4])
        masked = Masked(os.path.join(folder, name), key)
        size = os.path.getsize(os.path.join(folder, name))
        at = 0
        while at + 8 + 81 <= size:
            head = masked.read(at, 8 + 80 + 9)
            magic, length = head[:4], struct.unpack("<I", head[4:8])[0]
            if magic not in MAGICS:
                break  # the zeros that the node allocates past its last record
            network = network or MAGICS[magic]
            header = head[8:88]
            count, _ = compact(head, 88)
            blocks[sha256d(header)] = (header[4:36], number, at + 8, length, count)
            at += 8 + length
        masked.close()
    return blocks, network


def read_manifest(index):
    lines = {}
    with open(os.path.join(index, "manifest")) as f:
        for line in f:
            words = line.split()
            if words:
                lines[words[0]] = words[1:]
    if "ids" not in lines:
        stop("the manifest has no line ids: an index of a version before the table of ids")
    return (
        int(lines["height"][0]),
        bytes.fromhex(lines["block"][0])[::-1],
        int(lines["transactions"][0]),
        lines["ids"][0],
    )


def chain_of(blocks, tip):
    """The hashes of the chain that ends at the tip, from its first block."""
    chain, at = [], tip
    while at in blocks:
        chain.append(at)
        at = blocks[at][0]
    if at != bytes(32):
        stop(f"the chain of the manifest reaches block {at[::-1].hex()}, which the block files do not hold")
    return chain[::-1]


def tx_ids(block):
    """The id of each transaction of the bytes of a block, after its header."""
    count, at = compact(block, 80)
    ids = []
    for _ in range(count):
        start = at
        at += 4
        witness = block[at] == 0 and block[at + 1] != 0
        if witness:
            at += 2
        body = at
        inputs, at = compact(block, at)
        for _ in range(inputs):
            script, at = compact(block, at + 36)
            at += script + 4
        outputs, at = compact(block, at)
        for _ in range(outputs):
            script, at = compact(block, at + 8)
            at += script
        end = at
        if witness:
            for _ in range(inputs):
                items, at = compact(block, at)
                for _ in range(items):
                    size, at = compact(block, at)
                    at += size
        ids.append(sha256d(block[start : start + 4] + block[body:end] + block[at : at + 4]))
        at += 4
    if at != len(block):
        raise ValueError(f"{len(block) - at} bytes after the last transaction")
    return ids


def merkle_root(ids):
    level = list(ids)
    while len(level) > 1:
        if len(level) % 2:
            level.append(level[-1])
        level = [sha256d(level[i] + level[i + 1]) for i in range(0, len(level), 2)]
    return level[0]


def main():
    if len(sys.argv) < 3:
        stop("usage: ids_check.py BLOCKS INDEX [HEIGHT...]")
    folder, index = sys.argv[1], sys.argv[2]
    asked = [int(h) for h in sys.argv[3:]]
    key_path = os.path.join(folder, "xor.dat")
    key = open(key_path, "rb").read() if os.path.exists(key_path) else bytes(8)
    height, tip, transactions, name = read_manifest(index)

    blocks, network = map_files(folder, key)
    chain = chain_of(blocks, tip)
    first_txs = [0]
    for hash in chain:
        first_txs.append(first_txs[-1] + blocks[hash][4])
    failures = []
    if len(chain) != height + 1:
        failures.append(f"the chain of the manifest has {len(chain)} blocks, and the manifest says height {height}")
    if first_txs[-1] != transactions:
        failures.append(f"the chain has {first_txs[-1]} transactions, and the manifest {transactions}")
    ids_path = os.path.join(index, name)
    if os.path.getsize(ids_path) < ID * transactions:
        failures.append(f"{name} has {os.path.getsize(ids_path)} bytes, fewer than 32 for each of the {transactions} transactions")
    print(f"map: {network}, {len(blocks)} blocks in the files, {len(chain)} in the chain, {first_txs[-1]} transactions")

    last = len(chain) - 1
    largest = sorted(range(len(chain)), key=lambda h: blocks[chain[h]][4])[-3:]
    sample = asked or sorted({0, last, *(last * k // 16 for k in range(1, 16)), *largest, *(h for pair in TWINS for h in pair if network == "mainnet" and h <= last)})

    table = open(ids_path, "rb")
    files = {}
    checked = 0
    for h in sample:
        if not 0 <= h <= last:
            failures.append(f"height {h} is not in the chain")
            continue
        _, number, offset, size, count = blocks[chain[h]]
        if number not in files:
            files[number] = Masked(os.path.join(folder, f"blk{number:05d}.dat"), key)
        block = files[number].read(offset, size)
        try:
            ids = tx_ids(block)
        except (ValueError, IndexError, KeyError) as why:
            failures.append(f"block {h} does not parse: {why}")
            continue
        if merkle_root(ids) != block[36:68]:
            failures.append(f"block {h}: the ids parsed here do not have the merkle root of its header")
            continue
        table.seek(ID * first_txs[h])
        records = table.read(ID * count)
        held = [records[i : i + ID] for i in range(0, len(records), ID)]
        wrong = [i for i, (a, b) in enumerate(zip(ids, held)) if a != b] + list(range(len(held), len(ids)))
        if wrong:
            failures.append(f"block {h}: {len(wrong)} of its {count} records differ, the first at transaction {first_txs[h] + wrong[0]}")
        checked += count
        print(f"block {h}: {count} transactions from number {first_txs[h]}, {'all equal' if not wrong else 'DIFFER'}")
    for a, b in TWINS:
        if network == "mainnet" and b <= last and a in sample and b in sample:
            table.seek(ID * first_txs[a])
            one = table.read(ID)
            table.seek(ID * first_txs[b])
            other = table.read(ID)
            same = one == other
            print(f"coinbases of blocks {a} and {b}: {'the same id' if same else 'other ids'} {one[::-1].hex()}")
            if not same:
                failures.append(f"the coinbases of blocks {a} and {b} have other ids in {name}")

    for failure in failures:
        print("FAIL", failure)
    print(f"{len(sample)} blocks, {checked} transactions checked, {len(failures)} failures")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
