# The messages of the ZeroMQ channel `sequence` of a regtest node

This folder holds what a real Bitcoin Core node published on its channel
`sequence` while a script made each change of the mempool and of the chain
that the indexer follows. The tests of `Haskoin.Indexer.Node.Sequence` read
these messages, and the module header and `architecture.md` ("The mempool and
the node") rest on what they show.

The node was **Bitcoin Core v32.1.0**, on regtest.

## The files

| File | Content |
|---|---|
| `messages.jsonl` | Each message, one JSON line: the time it came, its topic, its body in hex and its counter. The first line is the time of the subscription |
| `steps.jsonl` | Each step of the script, one JSON line: its time, the ids that it made, and the node's answers to `getrawmempool false true` and the other RPC calls named |
| `record.py` | The script: starts the node, records, makes the steps, stops the node |
| `zmtp_record.py` | The subscriber that records, a ZMTP 3.0 client of its own in Python |

## How the data was made

```console
$ cd test/data/sequence
$ python3 -B record.py SCRATCH
```

`record.py` starts `bitcoind` from the `PATH` with `-regtest`, the data folder
`SCRATCH`, the RPC on port 41001, peers on 41002 and `-zmqpubsequence` on
41003, and no peer. It writes `messages.jsonl` and `steps.jsonl` in `SCRATCH`;
these copies come from one run. The node's times are those of the run.

The steps, in order:

1. 101 blocks to a wallet, so that it has coins to spend.
2. `t1`, then `c1` and a second transaction, into the mempool.
3. A block that confirms all three.
4. `r1`, then its replacement by fee (`bumpfee`).
5. `x` and a second transaction, then a block made with `generateblock` that
   holds `y`, which spends the output that `x` spends.
6. `t3`, then a block `b3` that confirms it; `invalidateblock b3`.
7. A block `n1` at the height of `b3`, with the clock of the node 5 seconds
   ahead; then
   `reconsiderblock b3`, `t4`, and `preciousblock b3`.

## What the messages show

The counters go from 1 to 122 with no gap. The body of each message is the
hash, in the order in which people write it, a letter, and for a transaction
the sequence of the mempool, 8 bytes, least significant first.

- A transaction that comes is an `A` with the next sequence of the mempool:
  `t1` is `A` 1, and `getrawmempool false true` then gives
  `mempool_sequence` 2.
- The block of step 3 is a `C` with no message for the three transactions
  that it confirms; the sequence of the mempool moves on all the same, from
  4 to 7 (`getrawmempool` after the block).
- A replacement by fee is an `R` of the old transaction (sequence 8), then
  an `A` of the new one (9).
- A transaction that a block's conflict removes is an `R` before the `C` of
  the block (counters 111 and 112).
- `invalidateblock` is a `D`, then an `A` for each transaction of the block
  that returns to the mempool (counters 115 to 118).
- A reorganisation from `n1` back to `b3` is a `D` of `n1` and a `C` of `b3`
  (counters 120 and 121), with no `A` for the transactions that `b3`
  confirms.
