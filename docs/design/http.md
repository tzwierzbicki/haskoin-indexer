# Through HTTP

The same questions, asked of the program `haskoin-indexer` (a release
build) with curl by `bench/http_load.py`, on the same index, at a load
average of 2.1 to 2.8: a node of the user ran on the machine. The server
ran in the scope of 4 cores and 8 GB, with its default of 4 cores; curl
ran outside it. A time is the one that curl gives for each request, from
its start to the end of its answer: their sum for requests one after the
other on one connection, and the longest for requests at once. Cold:
the pages are dropped before each measure, not before each request. The
columns of the library repeat the table above as it was then: the
unspent outputs take less time since 2026-12-05.

| Question | Library, cold | HTTP, cold | Library, warm | HTTP, warm |
|---|---|---|---|---|
| Best block | 0.3 ms | 1.4 ms | 0.2 ms | 0.5 ms |
| 100 latest blocks | 2.0 ms | 2.6 ms | 2.1 ms | 2.1 ms |
| Transactions of a block of 4,448 to 7,732 transactions (978,079 to 978,084): 6.9 to 8.3 MB of JSON | 34 to 47 ms | 80 to 103 ms | 28 to 55 ms | 80 to 109 ms |
| 100 full transactions at once | 25 ms | 32 ms | 20 ms | 17 ms |
| One full transaction, 100 times one after the other | | 116 ms | | 57 to 63 ms |
| The wallet of 5,000 addresses: the balances, by 100 | 38 ms | 78 ms | 18 ms | 53 to 56 ms |
| The newest 100 transactions of each of the 500 paid addresses, 100 requests at once: 1,879 transactions | 49 ms | 17 ms | 43 ms | 12 to 15 ms |
| 1,000 of these transactions in full, by 100: 27 MB of JSON | 600 ms | 782 ms | 588 ms | 661 to 755 ms |
| The unspent outputs of the 5,000 addresses, by 100 | 44 ms | 70 ms | 20 ms | 47 ms |
| Its newest 200,000 transactions: 23.6 MB of JSON | 0.94 s | 1.05 s | 1.04 s | 1.09 to 1.12 s |
| The largest record, `1HckjUpRGcrrRAtFaaCAUaGjsPx9oYmLaZ`: its balance | 0.7 ms | 1.4 ms | 0.1 ms | 1.0 to 1.2 ms |
| Its newest 200,000 transactions: 23.4 MB of JSON | 1.36 s | 1.46 s | 1.21 s | 1.10 to 1.11 s |
| Its newest 200,000 unspent outputs: 50 MB of JSON | 1.51 s | 2.12 s | 1.08 s | 1.62 to 2.02 s |

So HTTP and JSON add half a millisecond to a request, and about 7 µs
for each address of a request: 35 ms for the balances of the wallet.
They add about 40 ms to the transactions of a block of 6,000, and 0.5 to
0.9 s to 200,000 unspent outputs, but at most 0.1 s to 200,000
transactions. The questions of a sync, the four rows of the wallet, take
under a second. The lists of the paid addresses took less time through
HTTP than in the library; the two do not ask them the same way (500
requests, 100 at once, against groups of 100 in one program).

The server held 1.16 GB at most through these runs. On all 24 cores
(`--cores 24`), warm, the transactions of a block took 110 to 220 ms and
the balances of the wallet 79 to 90 ms: slower than on 4 cores. The 1,000
full transactions (575 to 654 ms) and the pages of 200,000 transactions
(0.87 to 0.93 s) were faster. So 4 cores stay the default, and `--cores`
serves a machine that answers large lists most.

With the tip layer joined to the settled files (an index settled at
978,084, blocks 978,085 to 978,218 in the tip layer), the answers stayed
within the spread of the table. The program started in 8.3 s, and its
largest resident memory was 1.8 GB, most of it from the walk of the
node's files at the start ("Following the chain").

## The JSON of the indexer

The table above is of the encoders of haskoin-store-data. In them, the
text of the addresses took 70 to 80% of the encoding of the large
answers: 1.6 µs for each address in haskoin-core 4, which hashed the
checksum of Base58 with `crypton` and divided an `Integer` for its
digits. The indexer writes the JSON of the large answers itself
(`Haskoin.Indexer.Web.Json`). Until haskoin-core 5 it also wrote the
text of the addresses in Base58 and Bech32, with the SHA-256 of the
processor: 0.36 µs for an address in Base58 and 0.23 µs in Bech32, on
the 20,476 addresses of the 6 latest blocks. haskoin-core 5 took that
encoder (`addrJson`, `addrJsonBytes` of `Haskoin.Address`), and the
indexer calls it and has none of its own.
The addresses of `/address/balances` are not written at all, since
2026-12-24: the text of the request, when it is the one that haskoin-core
would write, is the text of the answer
(`Haskoin.Indexer.Web.AddressText`), and a SegWit address in that form is
read by a kernel in C ("The kernels in C").
The bytes are those of haskoin-core's encoders (haskoin-store-data
until haskoin-core 4.0.0): the tests compare them on
generated values of every network, the trial `store-compare`
(`bench/trials`) against a real haskoin-store, and 739 questions on
mainnet gave the same 349 MB from both encoders.

The encoders alone, on the same values of mainnet, warm, in one
program that runs both in turn (2026-12-02):

| Answer | haskoin-store-data | The indexer |
|---|---|---|
| Transactions of the 6 latest blocks: 37,586 transactions, 46 MB | 315 ms | 49 ms |
| 1,000 full transactions of the wallet: 27 MB | 190 ms | 47 ms |
| Balances of the 5,000 addresses of the wallet | 9.8 ms | 1.1 ms |
| 200,000 unspent outputs of `1HckjUpRGcrrRAtFaaCAUaGjsPx9oYmLaZ`: 50 MB | 464 ms | 84 ms |
| 200,000 transactions of the same address: 23 MB | 39 ms | 11 ms |
| 100 blocks with the ids of their transactions: 8 MB | 4.7 ms | 4.7 ms |

The unspent outputs of one address in a row share the string of their
address, made once, where each wrote it again (2026-12-05): the 200,000
unspent outputs of `1HckjUpRGcrrRAtFaaCAUaGjsPx9oYmLaZ` took 23 ms
instead of 70 to 74, and allocated 261 MB instead of 502. A page whose
address changes from one output to the next pays the comparison of each
address with the next: 5 to 15 ns an output. Two other ways were slower
on such a page: a grouping of the list into rows, by 11 to 17%, and a
cache of the previous address alone, by 2 to 7%.

Through HTTP on 4 cores, warm, the transactions of a block (6.9 to 8.3
MB) took 39 to 53 ms instead of 82 to 94, and the newest 200,000
unspent outputs (50 MB) 1.49 s instead of 1.77; on 24 cores, 90 to 150 ms
instead of 160 to 221, and 1.19 s instead of 1.99. The other questions,
small or made of ids, took the same time with both: haskoin-core already
wrote an id at once. The pages of 200,000 transactions gain little (1.15
s instead of 1.21): their time is in the reads, and their JSON was
already the cheapest. The largest resident memory of the server stayed
near 1.15 GB with both encoders. In one run with the statistics of the
runtime, the new encoders allocated 18% less (38.6 GB against 47.3 GB).

`Web.Json` writes the report of `/health` too since 2026-12-15, in 1.04
µs in place of 2.68: see [The mempool and the node](mempool-and-node.md).
The errors and the answer of a publication keep the encoders of
haskoin-core: they are small and rare.

### A transaction written from the bytes of the node

The confirmed transactions of `/transactions` and
`/transactions/block/HASH` are not made into values since 2026-12-24. A
transaction was decoded, its spent outputs restored from the undo data
into a map, its spenders put into another, and the value of haskoin-client
built from them, only to be written as JSON. A block of 9.5 MB of JSON
allocated 84 MiB so, and the collector took a third of its time.

The readers (`Settled.FullTxs`) now give the bytes of the node's files,
checked as before: the transactions, their undo entries, and an array of
the spenders, those of the mempool included. A kernel in C
(`cbits/haskoin_indexer_json.h`, bound by `Kernel.Json`) writes the JSON
from them, many transactions in one buffer of 64 kB (`Web.TxsJson`). It
walks a transaction twice: the first walk refuses what the kernel does not
write and gives the most room that the JSON can take, and the second
writes with no test of the room.

The encoder in Haskell (`Web.Json`) stays, for four cases:

- the transactions of the mempool, and those of wallet mode;
- a transaction that spends an output of an uncompressed public key: the
  undo data holds the key compressed, and only the curve gives the rest;
- on Bitcoin Cash, a transaction with a script field that starts as one
  with tokens does;
- any transaction that the kernel refuses. The Haskell path then finds
  the defect and gives the failure, so a damaged file has one report.

The tests hold the kernel to this encoder on every transaction of both
regtest chains, settled and in the tip layer, and on made transactions
with scripts of every kind; each names the transactions that the kernel
must leave, so that the encoder cannot hide a fault of the kernel.

The standard benchmark on testnet4, before and after:

| Questions | Clients | Answers a second | Processor time of one | Allocated for one |
|---|---|---|---|---|
| One transaction | 4 | 116,960 and 115,110 | 29.7 and 29.2 µs | 72 and 55 KiB |
| One transaction | 64 | 147,120 and 163,559 | 26.1 and 23.0 µs | 70 and 53 KiB |
| 100 transactions | 1 | 1,344 and 1,686 | 1.48 and 1.31 ms | 4.7 and 3.5 MiB |
| 100 transactions | 4 | 2,146 and 2,365 | 1.54 and 1.39 ms | 4.7 and 3.5 MiB |
| The sync of a wallet | 4 | 9,150 and 11,178 | 0.35 and 0.28 ms | 1.16 and 0.76 MiB |
| The transactions of a block | 1 | 49 and 161 | 21.3 and 8.9 ms | 84 and 24 MiB |
| The transactions of a block | 4 | 109 and 308 | 23.6 and 9.2 ms | 85 and 24 MiB |

What was left of `/transactions` was the seven reads of each transaction.
Since the same day, a kernel makes them and calls the writer ("A
transaction read by the kernel", in
[The cost of each question](cost-of-questions.md)).

The transactions of a block are written 256 at a time, on several cores at
once: one client gets 158 blocks a second, and 119 when one thread writes
them all; 4 and 16 clients, which fill the cores, get the same with both.

Tried and not kept: the spenders of a block read 4,096 outputs at a time,
so that the lists of each part are garbage early. It made 60% more reads
for the same time and memory.

## Against haskoin-store

What does a user of `hw` gain or lose when the indexer answers in the
place of haskoin-store? `bench/check/store_timing.py` asks the same
requests of the indexer and of a real haskoin-store, and times them,
route by route, with small and large inputs. It ran on testnet4 on
2026-12-02, at heights 164,429 to 164,435: haskoin-store 2.0.0 with its
Valkey in one container, synced from the local node (Bitcoin Core 32.1),
and the indexer as a release build. Both had the same limits of items,
which are the defaults of both: 200,000 items, 5,000 full transactions,
an offset of 50,000, and 100 items when a request gives no limit. In the
setting of 4 cores, each server ran on the same 4 performance cores with
8 GB, and curl on 4 other cores. In the setting of 24 cores, each server
had all the cores and 40 GB, and the indexer `--cores 24`. The load
average was 0.9 to 3.9 on 4 cores and 2.5 to 7.1 on 24, where the
servers raise it themselves.

The whole comparison, this timing and the measures under load below,
is one command: `bench/check/store_suite.py` runs every step of it in
order, for one setting of cores and memory, on servers that the user
starts: the routes one at a time, each kind of request under load, a
fixed rate, the overload, a soak, the limits of the load client, and the
tables and charts of `load_report.py`. It starts a server that the
overload killed again, and resumes where it stopped. Its head says what
must run before it, and each step and why. `--dry-run` prints every
command, and `--quick` tries a setup in minutes. The reports stay
outside the repository.

Each request goes to the two servers in turn, in four series A B B A, one
request at a time on one connection: 40 times, 20 for an answer over 1 MB
and 10 over 10 MB. Three requests before each case warm the caches. A cell
gives the median and the 95th percentile, in milliseconds. Both servers
were at the same best block before and after each case, and gave the same
bytes but for `/health`, whose facts are those of each server. The busiest
address, `tb1p0nh8s5aplpeqx83emajqlrmztm6e90ce8kfhdly2galw39ygsx9snwrqzd`,
has 2,227,769 transactions, all unspent. The table is the indexer as of
2026-12-02, with the rows that decide (below half a millisecond, a median
changes from run to run by more than the gap between the servers). The
changes below fix its rows for the pages of 200,000 transactions, the ids
of a large block, the transaction of many spent outputs, the raw
transaction and the unspent outputs after an offset.

| Request | Answer | haskoin-store, 4 cores | Indexer, 4 cores | haskoin-store, 24 cores | Indexer, 24 cores |
|---|---|---|---|---|---|
| `/health` | 1,395 B, 978 B | 0.07 and 0.37 | 0.25 and 0.48 | 0.24 and 0.55 | 0.16 and 0.49 |
| `/block/latest`: 100 blocks, without the ids | 51 kB | 0.74 and 1.0 | 0.62 and 0.78 | 1.4 and 1.8 | 1.0 and 2.5 |
| `/block/heights`: a block of 12,475 transactions, with the ids | 836 kB | 1.7 and 2.3 | 5.8 and 6.4 | 2.5 and 3.5 | 6.4 and 7.8 |
| `/transactions/block`: a block of 112 transactions | 492 kB | 3.1 and 3.7 | 1.4 and 1.7 | 3.1 and 5.1 | 2.1 and 3.2 |
| `/transactions/block`: a block of 12,475 transactions | 9.5 MB | 64 and 70 | 60 and 63 | 45 and 48 | 118 and 121 |
| `/transactions`: 100 transactions | 178 kB | 3.2 and 4.3 | 3.2 and 4.0 | 3.3 and 3.7 | 3.0 and 6.8 |
| `/transactions`: 1 transaction of 7,608 inputs and outputs | 1.3 MB | 13 and 16 | 52 and 54 | 26 and 27 | 52 and 58 |
| `/transactions/raw`: the same transaction | 198 kB | 1.2 and 1.6 | 2.8 and 3.2 | 0.97 and 1.6 | 4.5 and 5.3 |
| `/address/balances`: 100 used addresses | 14 kB | 1.8 and 3.0 | 0.93 and 1.1 | 1.8 and 2.3 | 1.2 and 2.8 |
| `/address/unspent`: 100 used addresses | 557 kB | 11 and 13 | 11 and 12 | 10 and 12 | 9.1 and 13 |
| `/address/unspent`: 100 addresses never used | 2 B | 2.1 and 2.4 | 0.93 and 1.1 | 2.3 and 2.8 | 1.2 and 4.3 |
| `/address/ADDRESS/transactions`: an address of 1,000 transactions, all | 117 kB | 1.6 and 2.1 | 3.0 and 4.9 | 1.3 and 2.1 | 1.4 and 3.8 |
| The busiest address: its newest 100 transactions | 12 kB | 0.41 and 1.0 | 0.49 and 0.68 | 0.54 and 1.0 | 0.64 and 2.3 |
| 100 transactions after the first 50,000 | 12 kB | 22 and 30 | 0.49 and 0.64 | 22 and 27 | 1.0 and 2.2 |
| 200,000 transactions | 23.2 MB | 231 and 241 | 1,159 and 1,176 | 219 and 222 | 557 and 913 |
| `/address/ADDRESS/unspent`, the busiest address: 100 outputs after the first 50,000 | 30 kB | 28 and 32 | 323 and 358 | 30 and 36 | 182 and 264 |
| 200,000 unspent outputs | 59.4 MB | 835 and 861 | 1,529 and 1,592 | 853 and 880 | 1,252 and 1,386 |
| `POST /transactions`: a transaction that a block holds | 75 B | 0.59 and 0.87 | 0.25 and 0.51 | 0.56 and 0.91 | 0.29 and 0.51 |

A request with a form (`POST`) took the time of its `GET`. A second busy
address, of 783,001 transactions, gave the same picture. Below half a
millisecond, a median changes from run to run by more than the gap
between the servers. Above it:

- The indexer is faster on the balances (1.2 to 3 times), on the
  transactions of small and medium blocks (1.5 to 6 times), on the unspent
  outputs of addresses never used, and on 100 transactions of an address
  after an offset of 50,000: 0.5 ms against 22 ms, which haskoin-store
  spends to pass the offset.
- haskoin-store was faster where it keeps what the indexer works out: the
  pages of 200,000 transactions (0.23 s against 1.2 s on 4 cores: the
  indexer found the id of each transaction from its number, in `txs.dat`
  and the block file, and hashed it, "The cost of each question"); the
  ids of the transactions of a block of 12,475 (1.7 ms against 5.8 ms);
  a transaction of 7,607 outputs that 176 transactions spend (13 ms
  against 52 ms, and 13 ms of processor time against 150: the indexer
  read and decoded the 176 spenders, 15 MB); the same transaction raw,
  198 kB (1.2 ms against 2.8 ms: the indexer decoded it and encoded it
  again); and 100 unspent outputs after an offset of 50,000 (28 ms against
  323 ms: the indexer read the first offset + limit outputs with their
  transactions, sorted them and dropped the offset).
- On 24 cores, the transactions of the largest block took the indexer
  118 ms, against 60 ms on 4 cores, as "Through HTTP" found on mainnet,
  and haskoin-store 45 ms.

The first three items are why the index keeps the table of ids ("The
settled files", "Why these choices"), and why the answers read it (see
"The answers that read the table of ids, since 2026-12-04" below). The
last two are fixed by the next paragraph.

**The raw transactions and the unspent outputs after an offset, since
2026-12-03.** A raw transaction is now the bytes of its block file, which
the scanner kernel checks and hashes, with nothing decoded (`findRaw` of
`Haskoin.Indexer.Settled.Txs`). The unspent outputs pass over an offset by
whole transactions, with the counts of the records of the address file,
and only the transactions of the page are read (`unspents` of
`Haskoin.Indexer.Answers`): haskoin-store orders the outputs by block and
place in the block, which is the order of the transaction numbers, and
only the outputs of one transaction by their ids and indexes. On testnet4
inside 4 cores, with the same bytes from both: the raw transaction of
7,608 inputs and outputs (198 kB) took 0.46 ms, against 2.8 ms before and
1.2 ms on haskoin-store; 100 outputs of the busiest address after the
first 50,000 took 13 ms, against 309 ms before and 27 ms on
haskoin-store. A first version made the pages of 200,000 slower: it
tagged each output with its address, sorted all of them again, grouped
them by transaction, and grouped the page again by address. The second
kept the list of each address in the order of its records and cut
it at the transaction numbers of the page: in one
process, the page of 200,000 outputs allocates 15 MB more than before the
change, against 217 MB for the first version, and 100 outputs after
50,000 take 5.2 ms, against 289 ms before.

Cold, with the pages of the files of both servers dropped before each
request, the balances of 100 addresses took 9.6 ms on haskoin-store and
2.2 ms on the indexer, and the transactions of a block of 112
transactions 25 ms and 4.3 ms. Eight clients at once, on 1,040 requests
of a wallet's sync, show what one request at a time hides: haskoin-store
answered 2,500 to 2,600 requests a second on 4 cores and 3,500 to 3,700
on 24, the indexer 1,090 to 1,100 and 1,590 to 1,630, at 3.0 ms of
processor time a request against 1.3 ms on 4 cores. Alone, 100 full
transactions take 3.2 ms on both servers, but the indexer spreads them
over its cores: 9.5 ms of processor time, against 2.6 ms. The
collections of the runtime are not the cause.

`hw` asks for gzip, as http-client does by default, and haskoin-store
then compresses its answers: 2.5 to 10 times smaller, in the same time
for small answers and 90 to 110 ms more for the pages of 200,000
transactions. The table is without gzip. The indexer compresses too: see
"Compression as Haskoin Store 3, since 2026-12-12" below.

Through the runs, the resident memory of the indexer grew from 89 to
356 MiB on 4 cores. haskoin-store held 1.1 GB on 4 cores, and grew from
0.45 to 2.3 GB on 24: it keeps 1 GB of its database in memory, and its
runtime has 64 MB to allocate in for each core (`-A64m`). On the drive,
haskoin-store took 17 GB after a sync of 15 minutes from the local node.
The index took 955 MB after a first build of 10 s, and the indexer needs
the 13 GB of block files of the node on the same machine. On regtest,
publishing a new transaction took 88 to 118 ms on haskoin-store and 88
to 145 ms on the indexer: the time of the node, whose
`sendrawtransaction` took 88 to 96 ms when asked directly.

**The answers that read the table of ids, since 2026-12-04.** The
history of an address, the ids of a block and the spenders of a
transaction take their ids from the table of ids ("The cost of each
question"). On testnet4 inside 4 cores, with the same bytes:

- The page of 200,000 transactions of the busiest address takes 60 ms,
  against 1,168 before and 235 on haskoin-store: 4 times faster than
  haskoin-store, at 88 to 97 ms of processor time a request, against 3.1
  to 3.6 s before and 241 to 248 ms on haskoin-store.
- The ids of the block of 12,475 transactions take 2.5 ms, against 5.8
  before and 1.8 on haskoin-store.
- The transaction of 7,608 outputs that 176 transactions spend took 17
  ms, against 52 before and 13, because the indexer still read the 176
  spenders, 15 MB, and walked their inputs. Since 2026-12-05 `spenders.dat`
  holds the index of the input, and none of the spenders is read: with
  the files in memory, one thread takes 7.7 to 8.6 ms for the whole
  answer instead of 12.3 to 12.8, and 7.9 to 9.1 ms of processor time
  instead of 23.5 to 24.3.
- All 1,000 transactions of an address take 0.27 ms, against 2.9 before
  and 1.8.

The pages of 200,000 unspent outputs read each transaction as before,
and are faster from the change of the workers that run the reads of a
question: 0.91 s against 1.61 s for the busiest address, where
haskoin-store takes 0.86 s.

**Under load, since 2026-12-04.** `bench/check/store_load.c` loads a
server with many clients at once, in closed and open loops. These measures
are on testnet4, on 4 cores and 8 GiB each; their report is kept outside
the repository.  The indexer answers the sync of a wallet faster with 1 or
2 clients (1,461 answers a second against 724 with 1 client), serves the
most with 4 clients, 1,935 a second, and 1,630 to 1,650 with more;
haskoin-store serves 2,765 with 16 clients. The indexer spends 1.70 ms of
processor time on an answer of the sync against 1.30 ms, 20 to 38 % of it
in the kernel: each question makes hundreds to thousands of small reads,
each a hand-off between threads (1,294 `futex` calls an answer of the
sync). A throwaway build with `unsafe` reads, one read at a time for a
question, no timer for the gate and no count of users gave 16 % more
answers on the sync. With 128 to 512 clients haskoin-store refused 95 to
96 % of the requests with status 429, and the indexer answered them all,
later. Both were killed by their limit of 8 GiB under 16 to 64 pages of
200,000 unspent outputs at once: their limits count requests, not memory
("Large pages under load").

**The knee at 4 clients was Warp's timeouts.** Warp keeps a timeout for
each connection in time-manager. Version 0.3.2, that of the snapshot,
changes it four times a request, and each change edits the one timer
queue of GHC's runtime, which every core shares. An edit leaves a value
to compute in the queue, and the next edit waits until it is computed.
Past as many clients as cores, the threads of the requests waited for
each other there: with 16 clients on 4 cores, each answer of `/health`
made 42 `futex` calls, against 0.2 with 4 clients. A bare Warp server
fell the same way, from 254,000 answers a second with 4 clients to
72,000 with 16. time-manager 0.4.2, which haskoin-store also pins,
renews a timeout at most once a second and pauses it without the queue.
With it, on 4 cores and 8 GiB with 16 clients, the indexer gives 282,000
answers of `/health` a second instead of 43,000 (haskoin-store 158,000),
and 1,799 answers of the sync instead of 1,651 (2,765), measured on
2026-12-04. The moves of threads between the cores that `+RTS -qm`
removed were not the cause.

**The versions of time-manager and Warp, checked on 2026-12-05.**
time-manager 0.5.1 fixed a timeout that, renewed just before it ran,
ran at once: 0.4.0 compared nanoseconds with microseconds there. 0.4.1
has the same fix, and the code of the timeouts is the same in 0.4.2 and
0.5.2 on Linux. Since 0.4.0, a timeout is renewed at most once a
second, so it may run up to a second early: a kept-alive connection was
closed 29.1 to 30.0 s after its last answer with 0.4.2 and with 0.5.2,
and 30.0 s after it with 0.3.2. No connection was closed earlier. Warp
3.4.18 and later need time-manager 0.5, which needs http2 5.4.10 or
later. The three, at time-manager 0.5.2, http2 5.4.14 and Warp 3.4.22,
cost 1 to 3 µs more a request: 3 to 6 % fewer answers of `/health` on 4
cores. So the indexer kept time-manager 0.4.2, as haskoin-store did,
and Warp 3.4.17, until 2026-12-19. Warp 3.4.19 to 3.4.22 fix defects of
HTTP/2 and of the header `Host`. Warp speaks HTTP/2 on the same port to a
client that opens with its preface, and `hw` asks in HTTP/1.1.

Since 2026-12-19 the build of `stack.yaml` takes the three from its
snapshot, `nightly-2026-12-18`, as haskoin-store 3.0.0 does:
time-manager 0.5.3, http2 5.4.14 and Warp 3.4.22. To keep the older
three, the build would pin each against the snapshot, and so would every
program that links the indexer. The cost above was accepted for that; it
was not measured again with time-manager 0.5.3. `package.yaml` takes
time-manager from 0.4.2 and below 0.6: 0.3 is the version to keep out.

**Cheaper sends, since 2026-12-24.** Warp 3.4.21 and later ask the system
with `poll` whether the socket has room, before each send, for the sake
of Windows. `Haskoin.Indexer.Run.Connections` gives Warp a plain send in
its place. A client that stops reading is still closed after 30 s, and a
stop beside such a client still takes 5 s. And the body of a large answer
now goes to Warp in buffers of up to 256 kB, not 32 kB (`rendered` of
`Haskoin.Indexer.Web.Json`), so that it needs fewer sends: a page
of 200,000 transactions took 711 of them. On testnet4 inside 4 cores,
answers a second before and after both:

| Question | Clients | Before | After |
|---|---|---|---|
| `/health` | 1 | 85,470 | 86,957 |
| `/health` | 64 | 1,024,000 | 1,082,910 |
| The balance of one address | 64 | 435,671 | 450,070 |
| 200,000 transactions of an address | 1 | 36 | 38 |
| 200,000 transactions of an address | 4 | 66 | 69 |

Buffers of up to 128 kB gave about half the gain on the large pages. The
reads of the requests stay Warp's: under load a request is nearly always
there, and one costs a single `recv`.

**Each connection held on a core, since 2026-12-05.** When the reads
from memory first came ("The cost of each question"), one client that
asked one full transaction at a time, on testnet4 inside 4 cores, got
4,100 answers a second, where it got 11,600 before. The cause is a move
of threads by GHC's runtime: when a thread waits for its core, the
runtime moves it to a core that has nothing to run, and wakes that core.
The thread of the one connection so ran each request on a core that had
slept, with its caches emptied in a deep sleep of the processor, and
took 148 to 158 µs of processor time where it took 74 µs among 4
clients; the dozen threads that each request started before had kept the
4 cores awake. Neither the parallel collector (`-qg`), a larger nursery
(`-A64m`) nor a cold read explained it. `+RTS -qm` stops the moves, but
then every thread that a question starts stays on the core of its
question too. So Warp starts the thread of each connection on the next
core in turn, held there (`connectionsInTurn` of
`Haskoin.Indexer.Run.Serve`), and the threads of the parts of a question
still move: a thread that a held thread starts is not held
(`threadCapability`). A full transaction then got with 1, 4 and 16
clients 14,650, 51,767 and 57,229 answers a second instead of 12,425,
26,215 and 37,911. The median is lower at each point, but the 99th
percentile is higher with 1 and 16 clients (0.24 ms against 0.16, and
1.65 against 1.29): a request waits for the others of its core, where it
could take any core that had nothing to run.

**A huge question on a thread of its own, since 2026-12-05.** Held
connections ("Each connection held on a core") made the light requests
wait behind the pages of 200,000 items. GHC's runtime lets a thread run
for a slice of 20 ms by default (1 ms in the program since 2026-12-06)
before the next thread of its core runs, and it hands a thread that
waits for its core to a core that has nothing to run, but it never moves
a held thread. A page ran on the held thread of its connection, so a
light request that came on that core waited until the slice of the page
ended. Now a huge question, about more than 5,000 items, runs its turn,
its reads and the encoding of its answer, on a thread of its own that no
core holds (`startApart` of `Haskoin.Indexer.Web.Gate`), and the thread of
its connection waits for it. A light or heavy question keeps the thread
of its connection (a heavy one only when its core is free, since
2026-12-24: see below): it ends within milliseconds, and a thread of its own
for the heavy ones too cost the balances of 100 addresses 1.3 to 2.3 %
of their answers a second with 1 and 4 clients. With 1,000 light
requests a second beside 4 clients that ask pages of 200,000
transactions back to back (testnet4, 4 cores), the median of the light
requests fell from 5.28 ms to 3.85 ms and the 99th percentile from 51.3
to 27.9 ms; with a slice of 1 ms, 1.74 and 11.9 ms ("Why the runtime
keeps its default options, all but two"). In the mix of "The turns
of the questions", where no core is free for a light request, held or
not, until a slice ends, the median of the light requests fell from 7.2
to 7.6 ms to 3.2 to 4.3, and with a slice of 1 ms to 1.1 to 1.3.

**A core for each heavy question, since 2026-12-24.** The runtime moves
no held thread, and a heavy question ran on the thread of its
connection. With more clients than cores, several of the 4 turns so fell
on the same core, while other cores had nothing to run: 64 clients that
asked the transactions of a block kept 1.8 of 4 cores busy, and got
fewer answers a second than 4 clients. Now each core has a mark
(`Haskoin.Indexer.Cores`), which one heavy question holds at a time. A
heavy question whose own core is free runs there, on the thread of its
connection as before; another one runs on a thread of its own, held on a
core that is free. A question that waits for its turn is started by the
question that gives it the turn, on the core that this one leaves: the
thread that asked it may have to wait behind another question on its own
core, until a slice of 1 ms ends, and the core that came free did nothing
meanwhile. On testnet4 inside 4 cores, answers a second before and after,
from before the kernels of the same day that made each of these answers
cheaper, as in the next two tables:

| Question | Clients | Before | After |
|---|---|---|---|
| Transactions of a block | 4 | 106 | 109 |
| Transactions of a block | 64 | 68 to 77 | 137 to 139 |
| The sync of a wallet | 4 | 8,983 | 9,285 |
| The sync of a wallet | 64 | 6,657 to 7,690 | 9,271 to 9,281 |
| The sync of a wallet | 128 | 7,617 | 9,058 |
| 100 full transactions | 64 | 1,961 to 1,988 | 2,245 to 2,279 |
| 100 raw transactions | 64 | 4,687 | 5,089 |
| Transactions of an address | 64 | 46,772 | 53,347 |

With 1 client nothing changed, nor did the balance of one address.
Two simpler ways gave less. A thread of its own that no core holds, for
every heavy question, gave the same with 64 clients, but cost 2 to 3 % of
the balances of 100 addresses, of 100 full transactions and of the sync
with 1 and 4 clients. A free core taken by the thread that asked, once it
was woken, gave 7 % fewer answers of the sync with 64 clients, and 15 %
fewer with 128.

**A huge page starts behind those that leave, since 2026-12-24.** Only a
heavy question is started by the one that gives it its turn. A huge
question, a page of up to 200,000 items and 15 to 50 MB, is started by the
thread of its own connection, as before that change. This thread waits on
its core behind the threads that send the answers made before, so pages
are made only as fast as they leave. When huge questions too were started
by the question before them, the pages were made faster than the 4 cores
could send them, and waited in memory. With 256 clients that asked one
page after another for 3 s, on testnet4 inside 4 cores:

| Pages of 200,000 | | Started by the question before | Started by its own connection |
|---|---|---|---|
| Transactions | most memory | 985 MiB | 298 MiB |
| Transactions | sent a second | 4.2 GB | 6.2 GB |
| Unspent outputs | most memory | 2,007 MiB | 560 MiB |
| Unspent outputs | sent a second | 4.8 GB | 7.1 GB |

With 64 clients the memory halves too (524 and 270 MiB, 930 and 540), for 3
to 6 % fewer bytes a second. This is no bound: pages that wait for clients
which read slowly stay in memory, as before.

**The items on the free cores only, since 2026-12-24.** A question with
more than 8 items shared them between a thread for each core, whatever
the cores did. With many clients every core had work already: the threads
gained nothing, and cost 25 to 45 µs a question. Now a question shares its
items only with the cores that no question works on, which it claims as a
heavy question claims its own, and starts no thread when none is free
(`Haskoin.Indexer.FanOut`). A light question claims its core too while it
runs, which costs the balance of one address 1 to 2 %. With 1 client the
unspent outputs of 100 addresses give 4 to 5 % fewer answers a second:
the parts of an address with many outputs find the cores taken by the
other addresses. The other questions stay as they were with 1 client, and
all of them stay or gain up to 6 % with 4. With 64 clients, on testnet4
inside 4 cores, before and after:

| Question | Before | After |
|---|---|---|
| The 100 latest blocks | 42,809 | 50,361 |
| Transactions of an address | 41,143 | 51,331 |
| Balances of 100 addresses | 7,748 | 8,733 |
| Unspent outputs of 100 addresses | 586 | 628 |
| The sync of a wallet | 7,229 | 7,731 |

Light requests beside 2 clients of pages of 200,000 transactions wait 10 %
less than before (0.81 ms on average instead of 0.89 to 0.94), and beside
4 clients of 100 full transactions 0.1 ms more (0.74 ms instead of 0.63).
The two builds were measured in turns, on a machine with more other work
than for the table above: compare inside a line only. The head of the
module has three other ways that were measured and gave less.

**A page run by run, since 2026-12-05.** The thread of its own did not
free the light requests of the mix: a page read its ids on every core
while it worked out its places on one more thread, at once
(`togetherFor`). Now a page cuts its numbers into runs of near
numbers, as the reads of its ids did, and each run reads its ids and
works out its places on the threads of `inParallel` (now `txParts` of
`Haskoin.Indexer.Settled.Rows`): the threads of a page share all
its work, from one counter, and end together. Why the light requests then
wait less was not measured. In the mix, their median fell from 3.2 to 3.4
ms to 1.2 to 1.5 ms with 2 clients of pages, and a page of 200,000
transactions alone took 47.6 to 48.8 ms instead of 60.8 to 62.7, with the
same bytes. On mainnet inside 4 cores, with the benchmark `answers`, the
page of the 200,000 newest transactions of an address with 1.5 million
unspent outputs took 66.0 to 66.5 ms against 85.9 to 86.8 warm. Three
other ways were rejected: a bound on the threads of a huge question freed
no core for the light requests and slowed the pages of unspent outputs
(152 ms against 138); a first pass from memory on one thread slowed the
pages (62 ms against 60); the ids on every core, then the places, freed
cores for the light requests but each page then took longer alone (66 to
72 ms against 60).

**The unspent outputs from a height, since 2026-12-04.** A page of
unspent outputs from a height or a transaction read every unspent output
of the address to find where the page starts: 35 MB for the 2,227,769
outputs of the busiest address of testnet4, whose 100 outputs from a
height took 27 ms, where haskoin-store took 1.1 ms. The record keeps
the unspent outputs by falling transaction number, so a search finds
the start (`unspentRank` of `Haskoin.Indexer.Files.Address.Lookup`):
no read when the start falls in the first 3,072 bytes, which the lookup
of the record keeps, else one read of 256 outputs, 4,096 bytes, for each
step, which halves the outputs left. With 1, 4 and 16 clients that asked 100
outputs of the two busy addresses from 100 heights each (testnet4,
4 cores), the indexer answered 1,942, 2,728 and 2,826 requests a
second instead of 48, 62 and 61. On mainnet, 100 outputs of the largest
record from a height take 0.43 ms instead of 17, and 1.5 to 1.8 ms
instead of 35 to 37 cold ("Measured").

**The unspent outputs from the index alone, since 2026-12-05.** Each
unspent output of a page was read with its transaction from the node's
block file, and the transaction decoded, for the index of the output,
its script, and a check that the output pays the key and the amount of
the record. The record gives the transaction, the place in the block
and the amount of each output. The table of ids gives the id, and
`txs.dat` where the outputs of the transaction start, with one read of
each for a run of numbers near each other, a run at a time
(now `unspentParts` of `Haskoin.Indexer.Settled.Rows`); the script is
the one of the address asked ("Why these choices"). On testnet4 inside
4 cores and 8 GiB, all the unspent outputs of 100 used addresses took 3.7
ms instead of 11.1 (haskoin-store: 11), and 200,000 unspent outputs of
the busiest address 200 ms instead of 915 (haskoin-store: 835). Under
load, the requests of 100 addresses got 238, 363 and 329 answers a
second with 1, 4 and 16 clients instead of 88, 103 and 98, and the
sync of a wallet answered 2.3 to 2.9 % more requests a second. The
answers had the same bytes: those of 1,000 requests for the unspent
outputs of 63,694 addresses of every kind (P2TR, P2WPKH, P2WSH, P2SH,
P2PKH), and those of the comparison with haskoin-store on regtest. On
mainnet, the newest 200,000 unspent outputs of the largest record take
0.23 to 0.24 s instead of 0.76 to 0.82, and all its 1.5 million 1.2 to
1.5 s instead of 6.1 to 9.9 ("Measured").

**The rows of a page in arrays, since 2026-12-24.** Each row of a page of
an address went through values of the heap: tuples, a `TxRef` or an
`Unspent`, then the steps of a `Builder`. That was 0.8 kB of garbage for a
transaction, 3 kB for an unspent output, and a third of the time of a page
of 200,000 outputs in the collector. A row is now 64 bytes of an array,
filled from the bytes that the reads give, by parts of some hundred rows,
and a kernel in C writes the JSON of a part on the thread that read it
(`Haskoin.Indexer.Settled.Rows`, `cbits/haskoin_indexer_rows.h`). The
address and the script of the unspent outputs of an address are written
once for the question. The outputs of several addresses are merged by the
kernel before the offset and the limit cut them, so near transactions of
two addresses share a read. With the standard benchmark's index of
testnet4 (4 cores, 4 clients), an answer cost:

| Answer | Processor time | Allocated | Answers a second |
|---|---|---|---|
| 100 transactions of an address (12 kB) | 73 to 59 µs | 194 to 146 KiB | 45,500 to 56,600 |
| Unspent outputs of 100 addresses (557 kB) | 5.1 to 2.7 ms | 19.8 to 7.0 MiB | 700 to 1,300 |
| 200,000 transactions (23 MB) | 36.9 to 15.3 ms | 165 to 66 MiB | 66 to 224 |
| 200,000 unspent outputs (59 MB) | 116 to 32 ms | 618 to 133 MiB | 21 to 101 |

The reads are the same: they are now most of the time of the unspent
outputs of 100 addresses. A part of a page tries its reads from memory on
its own thread first, one after the other, and several at once only when
one waits for the drive.
A page of 100 transactions in one part took less processor time still
(51 µs) and gave 70,300 answers a second to 4 clients, but it kept one
core: a single client got 12 % fewer answers than before the change. So a
small page was cut into about 12 parts, and a single client got 27 % more,
until the kernel read the ids (below).

**The index of an output in its record, since 2026-12-24.** Half of the
reads of the unspent outputs were those of `txs.dat`, for the index of each
output in its transaction alone. The amount of an output in the address
file now holds that index in bits that no amount reaches ("The settled
files"). The unspent outputs of 100 addresses then took 2.0 ms of processor
time instead of 2.8, with 1,408 reads instead of 2,711 and 1,730 answers a
second instead of 1,300; 200,000 unspent outputs took 30 ms instead of 32.
A position outside its transaction was refused by those reads. A record
with the index is refused when the position is outside the block, or below
the index.

**The ids of a page read by the kernel, since 2026-12-24.** A page reads the
id of each transaction in `ids.dat`, 32 bytes, mostly one by one: an address
seldom has two transactions near each other. The system gives one that is in
memory in 0.32 µs, and the path in Haskell around that call took four times
as long. The kernel of the rows now takes the numbers of a part of a page,
reads their ids from the memory of the system, finds their blocks in the
table of blocks, and writes the rows. It never waits for the drive: a part
with an id that is not in memory, or with anything else that the kernel does
not decide, takes the path in Haskell, which names each defect. The same
index, 4 clients:

| Answer | Processor time | Allocated | Answers a second |
|---|---|---|---|
| 100 transactions of an address | 54 to 38 µs | 144 to 60 KiB | 61,500 to 91,100 |
| Unspent outputs of 100 addresses | 1.80 to 1.34 ms | 5.5 to 2.8 MiB | 1,950 to 2,700 |
| 200,000 transactions | 14.9 to 12.5 ms | 66 to 42 MiB | 230 to 280 |
| 200,000 unspent outputs | 29.6 to 25.3 ms | 129 to 90 MiB | 107 to 126 |

A part has 64 rows or more, since the kernel takes less time for them than a
thread costs. So a page of 100 transactions keeps one core, and a single
client gets 11 % fewer of them a second (24,400 in place of 27,400), for a
third less processor time.
From a cold page cache nothing changes: 100 transactions
of an address take 0.18 ms at the median and the unspent outputs of 100
addresses 11 ms, with the same bytes read.

The reads are the same as before. Two numbers share a read when they are 128
or less apart, and a read has 1,024 ids at most: a call costs as much as the
copy of 140 ids more. With 32 in place of 128, the pages took 3 to 5 % more
processor time. Reads handed to the system in groups (io_uring, 64 at once)
took 287 ns each in place of 315: too little for a second way to read.

**The memory of the unspent outputs of many addresses, since 2026-12-24.**
Of the 2.8 MiB that this answer still allocated, 0.45 went to memory that
held little: a pinned block for the first bytes of each record, a buffer of
2 kB for each of the two texts of an address, and copies of the columns that
the kernel merges. The bytes of a record are now read into the young heap
and only the ones kept are copied, a text is joined from its pieces, and the
kernel reads the columns where they are. The address of an output is the one
of the question, and is no longer found again from the script. The unspent
outputs of 100 addresses take 1.27 ms of processor time in place of 1.34,
and 4 clients get 2,930 a second in place of 2,670.

**A descriptor for each core, since 2026-12-24.** A program with threads
counts each read as a use of its open file, and takes it back after. The
count is one number for all the cores that read through a descriptor, and it
moves from core to core. A read of an id in memory took 0.32 µs on one core,
and 0.45 µs on each of 4 cores at once; with the file opened for each core,
0.32 µs on each. The files of the index, which the kernels read, are now
opened once for each core, 8 times at most
(`Haskoin.Indexer.Kernel.Descriptors`). An index with a recent file of each
kind then holds 8 files more for each core after the first: 56 at most, and
twice that while a fold ends. After the two changes above:

| Answer | Processor time | Answers a second |
|---|---|---|
| 100 transactions of an address, 4 clients | 38.5 to 35.8 µs | 89,700 to 95,500 |
| 100 transactions of an address, 64 clients | 37.3 to 34.8 µs | 82,400 to 89,700 |
| Unspent outputs of 100 addresses, 4 clients | 1.33 to 1.21 ms | 2,730 to 3,060 |
| 100 balances, 4 clients | 215 to 208 µs | 16,300 to 16,700 |

With the three changes, a single client got 24,000 pages of 100
transactions a second. Before them it got 27,400 in one run and 23,500 in
another: this figure moves more between runs than the others.

**The turns of the questions, since 2026-12-04.** The gate of the
server admitted 100 questions, and all of them ran at once. A timer for
each question queued them in the timer queue of the runtime, and so ran
fewer at once, by accident. Without that timer, light questions gained,
but the sync of a wallet fell past 16 clients: 1,660 answers a second
with 64 clients, against 1,860, with a 99th percentile of 281 ms against
97 ms. Each answer also took more processor time (1.91 ms against 1.71
ms): many heavy questions at once cost more each, in the collector and in
the hand-offs of their threads between the cores. So the gate
(`Haskoin.Indexer.Web.Gate`) now has two bounds:

- It admits 100 questions, as decision 8 says. A question that finds no
  room within a second is refused with 429, as before. Only a question
  that waits for room starts a timer.
- Of the admitted questions, a light one, about one item, runs at once.
  The others run in turns, one a core (4 on 4 cores, `turnsOn`): a heavy
  question, about many items, takes one turn, and a huge one, about more
  than 5,000 items, as a page of a limit of 0, takes two. Those that find
  too few turns free wait for them, with no timer and no refusal.

Both queues serve the questions in the order in which they came, and
each question that waits watches a value of its own, which the question
before it changes. With a plain count that every waiting question
watched, each change woke them all: the balances of one address gave
3,600 answers a second against 46,600. A bound for every question made
the light ones wait behind the heavy ones: 44,700 balances of one address
a second with 16 clients, against 150,000 when they take no turn. A bound
of 2 for every heavy question cost the closed loops of few clients
instead (2,614 answers a second of the balances of 100 addresses with 4
clients against 2,852).

The huge questions take two turns for the light ones. Beside light
requests asked at 12,666 a second, 8 clients asked pages of 200,000
transactions of a busy address, 23 MB each. With 4 such pages at once,
6,200 to 11,100 light requests a second were answered, with a median of
0.7 to 4.2 s; with 2, all of them, with a median of 8 ms. Pages of 5,000
transactions and questions of 100 full transactions, 4 at once beside the
same light requests, let them all through.

Measured on 2026-12-05 on testnet4, on 4 cores and 8 GiB, in the order
A B B A, against the build before the turns (37b9d66, time-manager 0.3.2)
and the build of time-manager 0.4.2 with no bound on what runs (b70b74c):
no point of the panel of the campaign, 34 in all, gave fewer answers a
second than 37b9d66. The sync of a wallet with 64 clients gave 1,914
answers a second against 1,654 and 1,806, and the light requests beside 8
clients of huge pages a 99th percentile of 64 ms, against 2.9 s with
37b9d66, and 290 answers a second with b70b74c. The server held at most
194 MiB through the sync with 64 clients, against 223 and 404 MiB.

Against b70b74c, two points lose answers: the balances of 100 addresses
with 16 clients (2,338 a second against 2,424), since 16 at once gave
more than 4 at once; and the history of an address with 16 clients
(25,500 a second against 27,224), since 16 % of its pages hold 101 to 994
transactions, and wait for a turn. Light requests no longer wait (median
1.1 ms against 26.9 and 31.7 ms with 64 clients), so the wait falls on
the heavy ones; each client waits for its answer before it asks again, so
the mean time of a request is the clients over the answers a second (33.4
ms against 34.5 to 38.7 ms with 64 clients), and a wallet syncs in less
time. Two other thresholds were rejected: with balances of at most 100
addresses light, the 99th percentile of the sync went from 194 to 288 ms;
with pages of at most 1,000 items light, the small requests waited more
beside 8 clients that ask pages of 1,000 transactions. The reads from
memory first (in "The cost of each question") remove both losses.

On the mainnet index, cold, 64 clients that asked questions of 100 full
transactions through the gate gave 92 and 98 answers a second with 4 at
once, against 87 and 94 with no bound (the mode `gate` of the benchmark
`answers`): the reads of each question already keep the drive busy.

The report of `/health` reads no file, and no longer counts itself among
the users of the open index (`readLayers`): 6 % more answers a second
with 16 and 64 clients. A count of the users with atomic instructions of
the processor, in place of STM, gave nothing to the other questions, and
was not kept.

**The beat of 10 s was in the load, since 2026-12-05.** In the first
benchmark under load, the indexer's 99th percentile of a second rose to
about 1 s once every 10 s, near its capacity, in an open loop of the
sync. No task of the server caused it. `store_load.c` asked the requests
of a pool in one order drawn from its seed, and started that order again
after the last request: every N / R seconds for N requests asked at R a
second. Some stretch of the order asked costlier requests than the rest,
so the same burst came once a cycle. The beat followed that period,
which the load set, and not the 10 s of the task that asks the node for
its facts (`watchFacts`): it came every 11.32 s at 1,228 requests a
second (11.30 s by N / R), and every 10.26 s at 1,354 (10.25 s). The
major collections did not cause it either. Every version of the indexer
got the same burst; what changed is how it took it: at 1,354 requests a
second of the sync, the 99th percentile went from 251 ms with 37b9d66 to
88 ms with time-manager 0.4.2, 50 ms with the turns of the gate, and 44
ms with 6da1727, because the old indexer served fewer requests a second
when more ran at once (the knee at 4 clients). Since then, `store_load.c`
draws a new order for each pass over the pool, from the seed and the
number of the pass, and keeps the order of before for the first pass. The
tails of the open loops before 2026-12-05 hold the beat of their order.

**Large pages under load, since 2026-12-05.** The indexer of 6da1727 ran
on testnet4 inside 4 cores and 8 GiB. For 30 s, 4, 16 and then 64
clients asked pages of 200,000 items of the busiest address without a
pause, beside 1,000 light requests a second. The memory did not grow
with the clients: the resident memory stayed at 477 to 505 MiB for the
pages of unspent outputs (57 MiB of JSON each) and at 318 to 321 MiB for
the pages of transactions (22 MiB each), and the 99th percentile of the
light requests at 17.6 to 20.4 ms and at 48 to 49 ms. Such a page is a
huge question of the gate, which takes two of the four turns: two pages
at most are built at once, and a question that waits for its turns holds
no answer yet. What grew was that wait, by the count of clients: the
median time of a page of unspent outputs was 0.60 s with 4 clients and
9.58 s with 64. Every request had its answer. The resident memory
reached its peak in the first 4 s, and was still there 15 s after the
load: the runtime keeps the memory that it took.

**Memory under a load of small requests, since 2026-12-05.** With 16
clients that asked `/health` without a pause, the resident memory of the
indexer grew by 20 MiB a second, from 150 to 1,852 MiB in 90 s on testnet4
(4 cores, 8 GiB), and fell back to 142 MiB when the load stopped. Its
cause is not time-manager. Warp reads each connection into blocks of 16
KiB that the package recv takes with `malloc`, outside GHC's heap, and
that a finalizer frees once the collector finds a block dead. A connection
fills a block with about 200 requests of 71 bytes, in some 13 ms, and a
minor collection came every millisecond: each block outlived the minor
collections, and only a major one could free it. A major collection comes
when the old generation has doubled since the last one, and each of these
requests added about 2 bytes to it: in 90 s, 112,252 blocks (1.7 GiB)
waited, and no major collection came. A bare Warp server with 50 MiB of
live data grew the same way. On mainnet, whose live data is about 650 MB
instead of 42 MB, the blocks would pass 8 GiB first (an estimate, not
measured).

While it serves, the program makes a major collection every 10 seconds
(`freeReceiveBuffers` in `Haskoin.Indexer.Run.Serve`). Under the same
load, the server stayed at 330 MiB. Each collection took 1 to 2 ms of
processor time on testnet4, whose index the collector does not copy: its
arrays are not made of pointers. On mainnet, it also copies the mempool
layer: 6 to 7 ms a collection with the 32,256 transactions that mainnet's
mempool held, and 30 ms with 150,000 (measured below). Under the sync of
wallets at 75 % of the capacity, the collection changed neither the tail
nor the memory. GHC's own major collection after 0.3 s without work frees
the blocks after a burst: the collection every 10 seconds is for a load
without a pause. Warp has no setting for these blocks. `+RTS -A64m` took
470 MiB from the start and gave 16 % fewer answers. The fix belongs to
recv, and the build of this repository has it ("The receive buffers in
GHC's heap", below).

**The receive buffers in GHC's heap, since 2026-12-05.** The build of
`stack.yaml` links a copy of recv, the version of the snapshot, in
`vendor/` (0.1.3, but 0.1.2 from 2026-12-13 to 2026-12-19, with the
resolver of haskoin-core then; the measures below are of 0.1.3, with
network 3.2.12.0).
It differs from the release in one function: it takes each block with
`mallocPlainForeignPtrBytes`, pinned in GHC's heap, where the collector
counts its 16 KiB. A block that dies before a minor collection goes with
it, with no finalizer to run. The blocks that reach the old generation
fill it, and the major collection comes when they have doubled it: 247
and 252 times in a run of 5 minutes of `/health` with 16 clients, where
the recv of Hackage with the collection every 10 seconds made 69 and 71.
On testnet4 inside 4 cores and 8 GiB, through those 5 minutes, the
resident memory was 150 to 152 MiB with the copy, as in an idle server,
with or without the collection every 10 seconds, against 378 to 382 MiB
with the recv of Hackage and the collection, and 2,369 MiB at the median
without it. The copy gave 1.3 to 1.7 % more answers a second, and on the
sync, `/health` and one transaction at 1 to 64 clients as many as the
recv of Hackage, inside the noise, with the same tail. 
The collection every 10 seconds stays: a build without this `stack.yaml`,
such as one of the package from Hackage with Cabal, links the recv of
Hackage. The copy goes when a release of recv has the fix, and the
collection with it (`vendor/README.md` says how). A fork of recv in a
repository of its own, named by commit in `stack.yaml`, was rejected: one
more repository to keep, for one function.

On mainnet, the collector copies the mempool layer, and almost nothing
else. A throwaway program measured one major collection on 2026-12-05,
inside 4 cores and 8 GB (`+RTS -N4`), over the index at height 978,084
(502 MB of live data): it paused 0.3 to 0.9 ms and copied 0.1 MB. With a
tip layer of 100 blocks it paused 0.6 to 3.4 ms and copied 1.4 MB; the
tip layer is made of arrays without pointers, which GHC keeps as large
objects and does not copy. With a mempool of 32,256 transactions (what
mainnet's mempool held when the follower of the node was measured,
"Measured on mainnet" of "The mempool and the node") it paused 5.8 to 7.4
ms and copied 39 MB, and with 150,000 transactions 30 to 35 ms and 199
MB: the mempool layer is made of maps of small objects, some 1.3 KB a
transaction. A load makes more major collections than the one every 10
seconds: what the answers in progress hold at a minor collection fills
the old generation. Under 8 threads that asked 100 whole transactions for
30 s, the library of 2026-12-05, which reads each transaction in a thread
of its own, made 131 major collections with 32,256 transactions in the
mempool, and the collector took 20 % of the processor time; the same
transactions read one by one in each thread made 26, and the collector
took 6 % (the table of "Why the runtime keeps its default options, all
but the slice").

Two ways cut the pause, and neither is done. The non-moving collector
(`+RTS -xn`) paused 0.2 to 0.7 ms, but its heap held 3,228 MiB in place
of 1,982 with 150,000 transactions. The mempool layer in a compact region
(`GHC.Compact`) paused 4 to 6 ms with 150,000 transactions, but the
region took 102 ms of one core to make, is made once and not changed (the
layer would have to be made again into one now and then), and refuses
pinned bytes, which the mempool's `Network` holds. The pause of the
mempool that mainnet holds is a few milliseconds.

**Compression as Haskoin Store 3, since 2026-12-12.** Haskoin Store 3
compresses with the middleware `Warpy.Compression` of the package
warpy-server: zstd for a client whose `Accept-Encoding` weighs zstd as
much as gzip or more, else gzip, each at level 1, for every answer of
JSON of 860 bytes or more, as a stream, and `Vary: Accept-Encoding` on
every answer of JSON. The indexer runs the same middleware for a client
that reads zstd (`Haskoin.Indexer.Web.Compress`). For gzip it takes the
rules alone from that module, so that there is no copy of them to keep in
step, and compresses with a kernel of its own ("The gzip of the indexer",
below): since 2026-12-24 the bytes of a gzip answer are no longer the
store's, and open to the same JSON. What else is the indexer's own:

- A client on the loopback gets every answer plain, headers and all,
  and never reaches the middleware.
- A request that names neither coding gets the answer plain with `Vary`,
  without the middleware: what the middleware gives every answer of the
  routes. Through the middleware, such a client got 2 % fewer answers of
  `/health` a second.
- A `HEAD` gets the headers of the `GET`, its coding included, as from the
  store, whose handling of HEAD requests runs outside its middleware. The
  middleware alone leaves a `HEAD` as it is, so it is shown a `GET`. In
  gzip, a `HEAD` does not say the length of the compressed body, which only
  its compression would tell.

The store's rules replaced three rules of the indexer's earlier gzip:
answers are compressed from 860 bytes, where they were from 1 KiB;
`Vary` goes on the answers of JSON; and zstd is chosen when the client
reads it. haskoin-wallet asks for gzip alone and gets gzip, of the same
bytes as before. The package brought warpy-server, zstd (which compiles
its own copy of the C library), websockets, wai-websockets and
wai-app-static to the build; Warp and time-manager stayed 3.4.17 and
0.4.2 then.

The processor time of the middleware of then, measured on 2026-12-12 with a
release build, on the testnet4 index at block 165,880, on one core: the
page of 200,000 transactions (23.2 MB) takes 114 ms with gzip, to
8,982,889 B, and 28 ms with zstd, to 7,104,339 B; `/health` 7.6 µs with
gzip and 5.2 µs with zstd; 100 transactions of an address 32 µs and
14 µs. gzip has the bytes of the build before the middleware, zlib's
level 1, and costs the same on the page but a quarter to a half of before
on the smaller answers: the middleware feeds zlib through
streaming-commons, where the indexer compressed with the lazy functions
of the package zlib. An answer under 860 bytes to a client that asks for
a coding costs 0.16 to 0.26 µs more: the middleware reads every entry of
`Accept-Encoding` with its weight, and runs the answer into a buffer of
860 bytes to measure it. Through HTTP on 4 cores, from another interface
of this machine, `/health` with 4 clients went from 113,000 to 116,000
answers a second plain to 60,100 with gzip and 75,800 with zstd; the page
of 200,000 transactions from 47 ms plain to 159 ms with gzip and 72 ms
with zstd.

**The gzip of the indexer, since 2026-12-24.** The gzip that `hw` asks cost
more than the answer: a sync took 349 µs of a core plain and 794 with gzip,
which was zlib at level 1. The indexer now makes it with a kernel in C of
its own (`cbits/haskoin_indexer_gzip.c`, bound by
`Haskoin.Indexer.Kernel.Gzip`), and a sync takes 428 µs.

The kernel is made for the answers, which are hex for the most part. It
looks for repeats of 6 bytes or more only: 4 digits of hex are 16 bits as
literals and some 20 as a repeat, so the short repeats of a general encoder
make hex longer. It steps faster through bytes without repeats, and its
table holds 16 bits of each hash beside the place, so that almost no old
place, out of the first cache, is read in vain: that alone took a third
off the time of a sync. It makes prefix codes for each block of 64 kB, and
stores a block that does not shrink.

One core, bodies of the pools of the standard benchmark on testnet4 of 860
bytes or more; in brackets the size against zlib at level 1:

| Answer | zlib 1 | zlib-ng 1 | libdeflate 1 | libdeflate 2 | the kernel | zstd 1 |
|---|---|---|---|---|---|---|
| sync, 138 kB on average | 743 µs | 329 µs (0.93) | 432 µs (0.91) | 529 µs (0.88) | 124 µs (0.88) | 151 µs (0.79) |
| 1 transaction, 2 kB | 17.3 µs | 7.6 µs (0.97) | 8.3 µs (0.96) | 12.0 µs (0.95) | 4.9 µs (1.02) | 4.2 µs (0.96) |
| 100 transactions, 306 kB | 1.54 ms | 0.94 ms (0.93) | 1.12 ms (0.92) | 1.53 ms (0.86) | 0.26 ms (0.88) | 0.33 ms (0.82) |
| 100 balances, 14 kB | 73.9 µs | 22.5 µs (0.96) | 29.4 µs (0.95) | 40.6 µs (0.94) | 20.7 µs (0.96) | 23.2 µs (0.93) |
| the transactions of a block, 7.0 MB | 24.1 ms | 10.5 ms (0.91) | 14.9 ms (0.89) | 20.4 ms (0.84) | 4.7 ms (0.86) | 5.1 ms (0.76) |
| 200,000 transactions, 23.2 MB | 114 ms | 71 ms (0.93) | 86 ms (0.92) | 100 ms (0.86) | 20 ms (0.83) | 28 ms (0.79) |
| 200,000 unspent outputs, 59.4 MB | 146 ms | 59 ms (0.87) | 88 ms (0.86) | 106 ms (0.81) | 24 ms (0.81) | 34 ms (0.76) |

`/health`, 1.1 kB, takes 3.0 µs in place of 4.8 and is 5 % longer: below
some 2 kB the longer steps miss repeats, and the answer is one packet
either way.

Through the server, on 4 cores, 4 clients of another machine if nothing
else is said, processor time an answer and answers a second:

| Load | Before | With the kernel |
|---|---|---|
| sync, gzip | 794 µs, 4,171 | 428 µs, 7,122 |
| sync, gzip, 64 clients | 836 µs, 3,671 | 459 µs, 6,325 |
| 100 transactions, gzip | 3.15 ms, 1,150 | 1.81 ms, 1,838 |
| the transactions of a block, gzip | 47.6 ms, 62 | 27.5 ms, 95 |
| sync, zstd | 440 µs, 7,311 | 442 µs, 7,292 |
| sync, plain | 349 µs, 9,164 | 349 µs, 9,198 |

An answer of up to 1 MiB is compressed whole before its first byte is sent,
and says its `Content-Length`; a longer one is compressed as it is sent, as
before, so that the memory of a huge page stays that of its plain bytes. No
foreign call works on more than 64 kB. An encoder is 330 kB, kept for each
capability, in the heap of GHC. Resident memory, on 4 cores, after 4 s
of each load, with zlib and with the kernel: 93 and 92 MiB for `/health`
with 4 clients, 173 and 164 for the sync with 16, 282 and 270 for the page
of 200,000 unspent outputs. Compression runs after the turn of the
question, on no count of the gate.

What was set aside:

- libdeflate 1.25 and zlib-ng of 2026-12: two to four times slower than the
  kernel on the longer answers, and no smaller at a like time. ISA-L needs
  an assembler to be fast, and was not measured.
- zstd told the length of the body: up to a quarter less time for the
  compression of an answer of 14 kB, but 435 µs in place of 443 for a sync
  through the server, which is noise. The coder of the middleware stays.
- The levels of zstd below 0: a third less time, and answers a third to a
  half longer than in gzip.
- A larger table (14 bits in place of 13) finds 0.3 % more and takes 8 %
  more time. Repeats of 5 bytes take more time and make the answers longer.

**The coders of the middleware, since 2026-12-13.** The middleware first
took 132 kB of pinned buffers for each answer in zstd and 64 kB in gzip,
and a new compressor. Under 4 clients that asked `/health`, the server
held 176 to 216 MB, against 119 without compression, for 44 MB of live
data: small objects that survive a minor collection land between such
buffers and keep the freed ones from joining. A new compressor each time
also cost 16 to 31 µs an answer. warpy-server took five changes that the
indexer made first (commits 1d2b12f, 4c009e4, d559819, 7cf789c and
7c66a9d): rooms of the size of the body, and compressors kept for each
capability. They brought the memory back to 118 MB, and `/health` 58 to 84
% more answers a second in zstd. The gzip kernel follows the same rule: its
encoder and its room are kept.

**Compression with gzip, from 2026-12-05 to 2026-12-12.** `hw` asks every question
with `Accept-Encoding: gzip`. The indexer then compressed an answer of
1 KiB or more for a client of another machine that asks for it, at level
1 of zlib, and gave a client on the loopback every answer plain
(`Haskoin.Indexer.Web.Compress`). haskoin-store 2 compressed every answer,
83 bytes included, at level 1 too, with the same bytes. On the sync of
250 wallets (13,877 answers of 68,978 bytes on average), level 1 made an
answer 2.76 times smaller for 385 µs of processor time, and level 6 2.97
times for 844 µs, and level 6 arrives sooner only on a link slower than
some 30 Mbit/s. Below 1 KiB an answer shrinks 2 times at most, and
compression costs it 14 to 26 µs, one to two times the processor time of
a whole answer of `/health`: those answers are 63 % of the answers of the
sync and 0.25 % of its bytes. For a client of another machine, the sync
sends 347 MB instead of 957, and with no limit on the rate of the link
the server pays for it: +23 % of processor time an answer and 19 to 21 %
fewer answers a second (haskoin-store loses 24 %, on this machine).
Through a link of 10 Mbit/s, gzip made the sync of 5 wallets take 6.3 s
instead of 16.6, and at 1,000 Mbit/s 0.33 s instead of 0.36.
Compression reads the plain answer a piece at a time as the socket takes
the compressed pieces, and frees it as it goes: the page of 200,000
unspent outputs (59.4 MB), sent through a link of 10 Mbit/s, held 16 MiB
of live data above the idle server in gzip, and 52 MiB plain.
