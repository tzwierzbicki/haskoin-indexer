# Regtest test data from a real Bitcoin Cash Node

This folder holds a small Bitcoin Cash chain as a Bitcoin Cash Node wrote it
to disk, and the same chain as that node describes it by RPC. It is the
Bitcoin Cash twin of `../regtest`, which comes from Bitcoin Core. The tests
of the code that reads the node's files compare the two. The files are the
input, and the node's description is the expected result.

The node was **Bitcoin Cash Node v29.2.0** (`/Bitcoin Cash Node:29.2.0/`), on
regtest.

This README says what differs from `../regtest/README.md`, and points to it
for the rest.

## The files

| File | Content | Comes from |
|---|---|---|
| `blocks/blk00000.dat` | The one block file. It is cut, see below | The node |
| `blocks/rev00000.dat` | The one undo file. It is cut, see below | The node |
| `chain.json` | The 131 blocks of the main chain, heights 0 to 130 | The node, by RPC |
| `stale.json` | The 6 blocks that are in the block file and not in the main chain | The node, by RPC |
| `files.json` | Where each block and each undo record is in the files | `generate.py`, from the files |
| `generate.py` | Makes all the files above, and checks them | |

The main chain has 409 transactions. The stale blocks have 8. The undo file
has 133 records: one for each block that the node connected, but the first
block of the chain.

There is no `xor.dat`. Bitcoin Cash Node does not mask its files: every byte
is on disk as the node serialised it.

## How the data was made

`generate.py` runs two regtest nodes in a temporary folder, a miner and a
recorder, as `../regtest/generate.py` does. The recorder gets every block by
`submitheader` and `submitblock`, and its files are the test data.

Bitcoin Cash Node has no `generateblock`, so `generate.py` builds every block
itself but one: it writes the coinbase, puts the other transactions in the
order of their ids, computes the merkle root and the proof of work. The miner
checks each block (`submitblock`) before the recorder gets it. The miner
signs the transactions (`signrawtransactionwithkey`), and builds block 118
from its mempool (`generatetoaddress`).

Both nodes run with these options, beside those that keep them off the
network:

- `-upgrade9activationheight=115`: blocks 1 to 115 follow the rules from
  before the upgrade of May 2023, and block 116 is the first block with
  CashTokens, P2SH32 and the other rules of that upgrade. On regtest the
  node has them from block 1 by default. The later upgrades (May 2024,
  2025 and 2026) keep their regtest default: they apply from block 1.
- `-expire=0`: a release of Bitcoin Cash Node refuses its RPC some months
  after it comes out, unless told not to (error −100, "RPC is disabled").
  The option keeps the generator working with an old release.

Three facts about the files are not what a mainnet node gives:

- Bitcoin Cash Node has no `-fastprune`. So the whole chain is in one block
  file and one undo file, as it would be on mainnet up to 128 MiB.
- **Both files are cut.** The node reserves space in a block file 16 MiB at
  a time, and in an undo file 1 MiB at a time (`src/node/blockstorage.h` of
  v29.2.0, the same sizes as Bitcoin Core). It writes zeros there. The node
  left `blk00000.dat` at 16,777,216 bytes: 65,644 bytes of records, then
  16,711,572 zero bytes. It left `rev00000.dat` at 1,048,576 bytes: 13,227
  bytes of records, then 1,035,349 zero bytes. The zero bytes are removed,
  and nothing else. `files.json` gives each count as `zeros_cut`. To get the
  node's file again, add that many zero bytes at the end.
- A block of the main chain is never larger than 31 KB here. On mainnet a
  block may be 32 MB, and more since the upgrade of May 2024.

## Make the data again

    python3 test/data/bch-regtest/generate.py --bitcoind FILE

FILE is the `bitcoind` of Bitcoin Cash Node. The command refuses a node of
another kind. It needs Python 3 and nothing else, and takes a few seconds.
It writes this folder again (`--out DIR` for another folder), then checks
it. It stops both nodes when it ends, also on an error.

The chain is the same at each run: the private keys, the clock of the nodes
and the order of the blocks are fixed. With no mask, the block and undo
files are also the same, byte for byte: two runs of v29.2.0 gave the same
bytes in every file.

    python3 test/data/bch-regtest/generate.py --check

checks the files that are here, with no node.

## What the check proves

The check proves what the check of `../regtest` proves, with these
differences:

- No key masks the files. There is no `xor.dat`, and each file starts with
  the magic bytes `fabfb5da` as they are.
- After the coinbase, the transactions of every block but the first are in
  the order of their ids, as the node prints ids: the order of Bitcoin Cash
  since November 2018. A transaction can spend an output of a transaction
  after it in the same block.
- The bytes of each block give the header, the size, the ids, the outputs
  and the outpoints that the node gave. A block has no weight and a
  transaction no witness.
- The script field of each output, split by the check at its token prefix,
  gives the locking script and the tokens that the node gave.
- The undo data of each block gives the same spent outputs as the node gave
  (`prevout`), tokens included.
- The fee of each transaction is the sum of the spent outputs of the undo
  data, less the sum of its outputs.

### The undo data

The undo data has the form of Bitcoin Core's (see `../regtest/README.md`),
with two differences in the script:

- **The tokens are in the script.** An output with tokens is stored with its
  whole script field: the token prefix, then the locking script. A field
  with a prefix never has a special form, even when its locking script is
  pay to public key hash. It is stored raw: its length plus 6, then its
  bytes.
- **Pay to script hash with a 32-byte hash (P2SH32) has no special form.**
  Forms 0 to 5 are those of Bitcoin Core. A P2SH32 script is stored raw, in
  35 bytes.

Example: input 0 of tx 1 of block 118, at offset 2 of its undo record. It
spends output 3 of tx 2 of block 116: 10,000 satoshis and a minting token,
on a P2SH32 script. The 74 bytes of the spent output:

    80 68         VARINT 232 = 116 × 2 + 0: height 116, not a coinbase
    00            the version field, always 0
    05            VARINT 5: the compressed amount of 10,000 satoshis
                  (5 − 1 = 4 = 0 × 10 + 4: one significant digit, 0 + 1,
                  and exponent 4: 1 × 10^4)
    4b            VARINT 75: form 75, a raw field of 75 − 6 = 69 bytes
    ef            the token prefix
    cffce2e2…4ca7 the category, 32 bytes, in the byte order of an id in a
                  transaction: reversed, it is a74c3330…e2e2fccf, the id of
                  the coinbase of block 13
    22            the bit field: 0x20 an NFT, capability 0x02 minting; no
                  commitment (0x40) and no amount (0x10)
    aa 20 2e27…7a9b 87
                  the locking script, 35 bytes: OP_HASH256, a push of 32
                  bytes, OP_EQUAL

2 + 1 + 1 + 1 bytes of fields, then 69 bytes of script field, make 74.

34 bytes of prefix and 35 of locking script make the 69 bytes. After the bit
field come, when present, the commitment (its length as a compact size, then
its bytes), then the amount (a compact size). The prefixes of the token
coins of block 118 show each case, after the 33 bytes of `ef` and category:

| Tokens | Rest of the prefix |
|---|---|
| Minting NFT, no commitment | `22` |
| Minting NFT, commitment `b0` | `62 01 b0` |
| NFT, commitment `c0ffee` | `60 03 c0ffee` |
| NFT, 40-byte commitment | `60 28` and 40 bytes |
| 600 fungible tokens | `10 fd 5802` |
| 1,000 fungible tokens | `10 fd e803` |
| 4,294,967,296 fungible tokens and a mutable NFT, commitment `01` | `71 01 01 ff 0000000001000000` |

## The JSON files

They have the form of those of `../regtest` (see its README), with these
differences:

- A block has no `weight`, and a transaction no `wtxid` and no `weight`.
- An output has `addresses`, a list, where `../regtest` has `address`: the
  node gives a list. The node lists the pay to public key hash address of
  a key for a pay to public key script, and one address for each key of a
  bare multisig script. The list is empty when the node gives no address.
  Addresses are CashAddr, with the prefix `bchreg:`.
- An output and a `prevout` have two more fields:

      "script": "76a9…",            the locking script, without the token prefix
      "token": {                    the node's tokenData; null when there are no tokens
        "category": "a74c…",
        "amount": "1000",           fungible tokens: a string, "0" when there are none
        "nft": {                    absent when there is no NFT
          "capability": "none",     or "mutable", or "minting"
          "commitment": "c0ffee"    hex, "" when there is none
        }
      },
      "token_prefix": "ef02…"       the bytes before the locking script, in hex; null when none

  `script` is the node's `scriptPubKey.hex`. `token` is the node's
  `tokenData`, as it gave it. `token_prefix` is not from the node:
  `generate.py` encodes it from `token`, and the check proves it against
  the bytes of the block and of the undo data. The script field of the
  output, as it is in the block, is `token_prefix` then `script`.
- `type` is the node's name for the kind of the locking script. A script of
  no known kind with 201 bytes or fewer is `script` under the rules of May
  2026, which this regtest chain has from block 1. Bitcoin Core calls it
  `nonstandard`. A longer one would be `nonstandard`; the data has none.
  Pay to script hash with a 32-byte hash is `scripthash`, as with 20 bytes.
- `files.json` has no `xor_key`. Its block files have `zeros_cut`, as its
  undo files do.

## Where each case is

"tx 1" is the transaction at index 1 of the block: the first one after the
coinbase. A height followed by "stale" is a block of `stale.json`.

### Kinds of script

One coinbase pays each kind, at heights 1 to 13. Blocks 111, 112 and 116
spend these coinbases, so the undo file holds each kind.

| # | Kind of script | Node's `type` | Form in the undo data | Coinbase at height | Spent by |
|---|---|---|---|---|---|
| 0 | Pay to public key hash | `pubkeyhash` | 0 | 1 | 111, tx 1, input 0 |
| 1 | Pay to public key hash, of an uncompressed key | `pubkeyhash` | 0 | 2 | 111, tx 1, input 1 |
| 2 | Pay to script hash, 2-of-3 multisig | `scripthash` | 1 | 3 | 111, tx 1, input 2 |
| 3 | Pay to a compressed public key, `02` | `pubkey` | 2 | 4 | 112, tx 2, input 0 |
| 4 | Pay to a compressed public key, `03` | `pubkey` | 3 | 5 | 112, tx 2, input 1 |
| 5 | Pay to an uncompressed public key, y even | `pubkey` | 4 | 6 | 112, tx 4 |
| 6 | Pay to an uncompressed public key, y odd | `pubkey` | 5 | 7 | 112, tx 1 |
| 7 | Bare 1-of-2 multisig | `multisig` | raw, 71 bytes | 8 | 112, tx 3, input 0 |
| 8 | `OP_TRUE` | `script` | raw, 1 byte | 9 | 112, tx 3, input 1 |
| 9 | Bare 1-of-4 multisig of uncompressed keys | `multisig` | raw, 267 bytes | 10 | 112, tx 3, input 2 |
| 10 | Empty script | `script` | raw, 0 bytes | 11 | 112, tx 3, input 3 |
| 11 | Pay to script hash with a 32-byte hash (P2SH32), 2-of-3 multisig | `scripthash` | raw, 35 bytes | 12 | 116, tx 1 |
| 12 | Pay to public key hash | `pubkeyhash` | 0 | 13 | 116, tx 2 |

Block 111 also makes outputs that only the rules from before May 2023
allow, and outputs with the forms of the SegWit scripts of Bitcoin. All of
tx 1, and never spent:

| Output | Script field | Node's `type` | Node's `token` |
|---|---|---|---|
| 0 | `ef00`: a token prefix cut short | `script` | null |
| 1 | `ef` alone | `script` | null |
| 2 | A valid token prefix (1 fungible token of category `df94…3e02`), then pay to public key hash | `pubkeyhash`, with its address | the token |
| 3 | `OP_0`, a push of 20 bytes: the form of P2WPKH | `script` | null |
| 4 | `OP_0`, a push of 32 bytes: the form of P2WSH | `script` | null |
| 5 | `OP_1`, a push of 32 bytes: the form of P2TR | `script` | null |
| 6 | `OP_RETURN`, 15 bytes of data | `nulldata` | null |

Outputs 0 to 2 can never be spent, by consensus
(`src/consensus/tokens.cpp`). Before the upgrade, an input that spends a
script field that starts with `ef` is refused, whether the prefix is valid
or not (`bad-txns-vin-tokenprefix-preactivation`). After it, a field with a
prefix that is not valid is refused in an output and in an input
(`bad-txns-vout-tokenprefix`, `bad-txns-vin-tokenprefix`), and so is a
token made before the upgrade (`bad-txns-vin-token-created-pre-activation`).
So a script field that starts with `ef` and holds no valid tokens exists
only in a block from before May 2023. The node still gives output 2 its
token and its address.

Outputs 3 to 5 have no SegWit meaning on Bitcoin Cash: they are plain
scripts. They can never be spent either, because every Bitcoin Cash block
since November 2018 demands a clean stack and an input script of pushes
only (`src/validation.cpp`, `src/script/interpreter.cpp`): these scripts
leave two items on the stack.

Tx 2 of block 112 has version 3. Bitcoin Cash allows only versions 1 and 2
from the upgrade of May 2023 (`bad-txns-version`).

### Tokens

Tx 2 of block 116 makes the first category, `a74c…fccf`: the id of the
coinbase of block 13, which it spends at output 0. Tx 1 makes the second,
`42e3…61ba`, from the coinbase of block 12. The fungible tokens of the first
category add up to 2^63 − 1, the most that a category can hold:
1,000 + 4,294,967,296 + 1 + 7 + 5 + 9,223,372,032,559,807,498.

| Output of block 116 | Locking script | Tokens | Spent by |
|---|---|---|---|
| tx 2, 0 | Pay to public key hash | 1,000 fungible | 118, tx 4, input 0 |
| tx 2, 1 | Pay to public key hash | NFT, commitment `c0ffee` | 118, tx 4, input 1 |
| tx 2, 2 | Pay to script hash | 4,294,967,296 fungible and a mutable NFT, commitment `01` | 118, tx 3 |
| tx 2, 3 | P2SH32 | Minting NFT, no commitment | 118, tx 1, input 0 |
| tx 2, 4 | Pay to public key hash, of an uncompressed key | 1 fungible and an NFT with no commitment | 121 stale only |
| tx 2, 5 | Pay to a compressed public key | 7 fungible | never |
| tx 2, 6 | `OP_TRUE` | NFT, 40-byte commitment | 118, tx 5 |
| tx 2, 7 | Bare 1-of-2 multisig | 5 fungible | 120 stale only |
| tx 2, 8 | Pay to public key hash | Mutable NFT, 128-byte commitment (the largest allowed) | never |
| tx 2, 9 | Pay to public key hash | 9,223,372,032,559,807,498 fungible | never |
| tx 1, 0 | Pay to public key hash | Minting NFT, commitment `b0` | 118, tx 6, input 0 |
| tx 1, 1 | P2SH32 | 300 fungible | 118, tx 6, input 1 |

So the undo record of block 118 holds token coins on pay to public key
hash, pay to script hash, P2SH32 and `OP_TRUE`. The undo record of the stale
block 120 holds one on a bare multisig script.

The main chain ends with 15 token outputs that it never spends. Outputs 5
and 7 of tx 2 of block 116 have locking scripts of no address in
haskoin-core: pay to public key and bare multisig. Output 2 of tx 1 of block
111 holds a token made before the upgrade, which can never be spent.

Block 118 spends the token outputs. The miner built it from its mempool, so
its coinbase claims the fees: 5,000,032,000 satoshis. Tx 2 spends output 0
of tx 4, in the same block.

### Spends of a later transaction in the same block

A Bitcoin Cash block orders its transactions by id, so a transaction can
spend an output of a transaction after it. The node checks the whole block
first, then spends: the order of the block does not matter.

Block 117 has three chains. The names come from `generate.py`, which chose
lock times to get both orders:

| Tx | Name | Spends | The spent transaction comes |
|---|---|---|---|
| 1 | C1 | tx 8, output 0 | after |
| 2 | E3 | tx 5, output 0 | after |
| 3 | P3 | the coinbase of block 16 | |
| 4 | P2 | the coinbase of block 15 | |
| 5 | D3 | tx 3, output 0 | before |
| 6 | C2 | tx 4, output 0 | before |
| 7 | W | tx 8, output 1, and tx 4, output 1 | after, and before |
| 8 | P1 | the coinbase of block 14 | |

E3, D3 and P3 make a chain of three: tx 2 spends tx 5, which spends tx 3.

Block 119 has 258 transactions. The count takes 3 bytes in the block
(`fd0201`), and so does the count of 257 in the undo record (`fd0101`).
Tx 195 spends the coinbases of blocks 17 to 19 and has 256 outputs. 255
transactions each spend one of its outputs 0 to 254, whole, to a script that
needs no signature. Tx 172 has 255 inputs: it spends the output of each of
them. So 277 spends point to a transaction later in the block, and 233 to an
earlier one.

### Amounts

Outputs 0 to 24 of tx 195 of block 119 have the amounts of the table
"Amounts" of `../regtest/README.md`, in the same order: 0, 1, 10, … ,
4,294,967,296 satoshis. Outputs 25 to 254 have amounts between 1,000 and
2,000,000 satoshis. The undo record of block 119 holds each of these
amounts twice: once spent from tx 195, and once spent by tx 172 from the
transaction that moved it.

A coinbase pays 50 coins: the chain ends before the first halving, at
height 150. In every block but 118 the coinbase pays the subsidy alone,
and the fees of the block are lost.

### Blocks and transactions

| Height | Case |
|---|---|
| 0 | The first block of regtest. It has no undo record. |
| 111, 112 | The spends of each kind of coinbase, and the outputs of the table above. |
| 116 | The two token categories. |
| 117 | Spends of a later transaction in the same block. |
| 118 | Spends of token outputs. A block from the mempool. |
| 119 | 258 transactions; a transaction with 256 outputs and one with 255 inputs. |
| 120 stale, 121 stale | Spends of token outputs that the main chain never spends. |

All the blocks not named in this file have a coinbase only: 125 blocks of
the main chain. Their coinbases pay, in turn, pay to public key hash, pay to
script hash and pay to a compressed public key. Most of them are never
spent.

### Blocks out of height order

| Heights | Order in which the recorder got them |
|---|---|
| 30 to 32 | 32, 31, 30 |
| 60 to 65 | 61, 60, 65, 63, 64, 62 |
| 123 to 126 | 126, 124, 125, 123 |

The block file holds them in the order they came. The undo file holds their
records in height order, because the node connected them in that order.

### Reorganisations and stale blocks

| Heights | What happened | Stale blocks |
|---|---|---|
| 40, 41 | As in `../regtest`: block 40 was replaced by two rival blocks 40 and 41 (a reorganisation of depth 1). Then blocks 41 and 42 came on the first block 40 and replaced the rivals (depth 2). | 40 stale, 41 stale: connected |
| 50, 51 | Two blocks came when the main chain was at height 52, and were never connected. | 50 stale, 51 stale: never connected |
| 120, 121 | Block 120 stale came first, with a transaction, and was connected. Blocks 120 and 121 replaced it (depth 1). | 120 stale: connected |
| 121 | Block 121 stale came on block 120 when the main chain was at height 121, with a transaction, and was never connected. | 121 stale: never connected |

Bitcoin Cash Node **parks** a branch that would replace more than one block
of its best chain (option `-parkdeepreorg`, on by default). It does not
connect a parked branch until the branch has enough more work than the best
chain. In the depth-2 case above, the node parked blocks 41 and 42 as they
came, then unparked them at once, when block 42 gave the branch more work.
It also parked the blocks 50 stale and 51 stale. At the end, `getchaintips`
says `parked` of their branch, where Bitcoin Core says `valid-headers`. It
says `valid-headers` of 121 stale, which is not deep enough to be parked,
and `valid-fork` of the two branches that were connected. The check takes
`parked` and `valid-headers` as "never connected".

As in `../regtest`, blocks 40 and 40 stale have the same parent and spend
nothing, so their undo records are the same bytes, checksum included.

### Which block is in which file

| File | Blocks, in the order of the file |
|---|---|
| `blk00000.dat` | 0 to 29; 32, 31, 30; 33 to 40; 40 stale, 41 stale; 41 to 52; 50 stale, 51 stale; 53 to 59; 61, 60, 65, 63, 64, 62; 66 to 119; 120 stale; 120, 121; 121 stale; 122; 126, 124, 125, 123; 127 to 130 |
| `rev00000.dat` | 1 to 40; 40 stale, 41 stale; 41 to 119; 120 stale; 120 to 130 |

## What the data does not hold

- More than one block file, or a block file of the size of mainnet. Bitcoin
  Cash Node has no option to start a new file sooner.
- A block larger than 31 KB. Tx 172 of block 119 has 10,501 bytes and tx
  195 has 3,125; every other transaction has 1,105 bytes or fewer.
- Files of a pruned node.
- A script of no known kind longer than 201 bytes (`nonstandard`).
- A block from before the upgrade of November 2018, which allowed any order
  of the transactions: a reader that assumes the order of ids would fail
  on such blocks of mainnet, and this data cannot show it.
