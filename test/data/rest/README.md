# What the REST interface of a node says of the regtest chains

This folder holds what the REST interface of a node answered for the chains
of `../regtest` (Bitcoin Core) and `../bch-regtest` (Bitcoin Cash Node),
beyond what those folders already hold. The tests of wallet mode serve these
answers from a server in the test process, and read them as the indexer
reads a node.

The nodes were **Bitcoin Core v32.1.0** (`/Satoshi:32.1.0/`) and **Bitcoin
Cash Node v29.2.0** (`/Bitcoin Cash Node:29.2.0/`), on regtest.

## The files

| File | Content |
|---|---|
| `core-spent.json` | The answers of Bitcoin Core, on the chain of `../regtest` |
| `bchn-spent.json` | The answers of Bitcoin Cash Node, on the chain of `../bch-regtest` |
| `record.py` | Makes them |

Each JSON file holds:

- `node`: the version of the node;
- `chain`: for each block of the `chain.json` of the fixture, in its
  order, the hex of `/rest/spenttxouts/HASH.bin`;
- `stale`: for each block of the `stale.json` of the fixture that the
  node connected, in its order, its hash and the hex of the same answer;
- `samples`: the chain info (`/rest/chaininfo.json`), the answer of
  `/rest/getutxos` for three outpoints, and the status and the words of the
  node for five paths that it has no answer for (below).

The other answers that the tests serve are in the fixtures already, and are
not kept twice: `/rest/block/HASH.bin` is the bytes of the block in the
block files, and `/rest/blockhashbyheight/H.bin` the 32 bytes of the hash
of `chain.json` at that height, in the order of the hash. `record.py`
checks both against the node, block by block, before it records anything.

The answers of `/rest/spenttxouts` take 34,843 bytes for Bitcoin Core and
9,016 for Bitcoin Cash Node. In hex, with the hashes of the stale blocks
and the samples, the files take 73,273 and 21,146 bytes.

## How the data was made

`record.py` starts a node in a temporary folder on a copy of the block
files of the fixture, with `-reindex` and `-rest=1`, and no peer. The node
reads the blocks of the files, and so has the chain of the fixture, with
undo data that it writes again. For each block of `chain.json`, the script
checks that `/rest/blockhashbyheight` gives its hash and that `/rest/block`
gives the bytes of the fixture, then records `/rest/spenttxouts`.

A stale block has spent outputs only while the node has it in its chain.
For each stale block that the node of the fixture connected, the script
makes the block of the main chain at its height invalid (`invalidateblock`),
checks that the node then has the stale block at that height, records its
spent outputs, and makes the main chain valid again (`reconsiderblock`).
The node had both chains in its files, so it changes chain without a peer.

```console
$ python3 -B test/data/rest/record.py --program core --bitcoind bitcoind \
    --fixture test/data/regtest --out test/data/rest/core-spent.json
/Satoshi:32.1.0/: 241 + 6 stale blocks recorded in test/data/rest/core-spent.json
$ python3 -B test/data/rest/record.py --program bchn --bitcoind BCHN/bin/bitcoind \
    --fixture test/data/bch-regtest --out test/data/rest/bchn-spent.json
/Bitcoin Cash Node:29.2.0/: 131 + 3 stale blocks recorded in test/data/rest/bchn-spent.json
```

Both nodes need options that the fixtures were written with: `-fastprune`
for Bitcoin Core (its block files are small) and
`-upgrade9activationheight=115 -expire=0` for Bitcoin Cash Node (see
`../bch-regtest/README.md`).

## The form of the spent outputs

`/rest/spenttxouts/HASH.bin` gives, for each transaction of the block in
its order, coinbase included, the outputs that its inputs spend, in the
order of the inputs. It is a compact size, the count of the transactions,
then for each its count of spent outputs as a compact size, then each
spent output as in a transaction: its amount in 8 bytes, least significant
first, then its script field, a compact size and its bytes. The coinbase
has 0. Bitcoin Cash Node writes the token prefix of an output with tokens
inside its script field, as in a transaction.

It is not the form of the undo files: no height, no flag of a coinbase, and
nothing compressed. Example, block 121 of Bitcoin Core, which spends the
output of the coinbase of block 1:

    02            two transactions
    00            the coinbase spends nothing
    01            tx 1 spends one output
    00f2052a01000000
                  5,000,000,000 satoshis
    19 76a914…88ac
                  a script of 25 bytes: pay to public key hash

## The samples

`/rest/getutxos/TXID-N/….bin` was asked for three outpoints: an output
that the chain never spends (output 286 of tx 1 of block 126, pay to public
key hash, for Bitcoin Core; output 2 of tx 1 of block 111, a token on a key
hash, for Bitcoin Cash Node), the output of the coinbase of block 1, which
block 121 spends, and output 0 of a transaction that does not exist (id
`00…01`). The answer gives the height and the hash of the best block, a
bitmap that has the bit of the first outpoint only, and that one output:
4 bytes of 0, the height of its block, its amount and its script field.

The words of the node, with each status:

| Asked | Status | Words |
|---|---|---|
| `/rest/blockhashbyheight/` the height after the best block | 404 | `Block height out of range` |
| `/rest/block/` an unknown hash | 404 | `HASH not found` |
| `/rest/spenttxouts/` a stale block that the node never connected | 404 | `HASH undo not available` |
| `/rest/headers/1/` the same block | 200 | nothing: an empty body |
| `/rest/tx/` a transaction of the chain, without `-txindex` | 404 | `TXID not found` |

Both programs give the same words, each followed by `\r\n`.
