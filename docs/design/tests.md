# Tests

- **Scanner against haskoin-core**: the same ids, inputs and outputs, on
  blocks of every kind (before and after SegWit, a coinbase, a transaction
  with thousands of outputs).
- **Undo records**: each undo record of Bitcoin Core ends with a checksum
  of the record and of the hash of the previous block. The indexer checks
  it for every block it reads. A record that is paired with a block of
  another parent cannot pass. The checksum does not tell two blocks with the
  same parent apart: edge case 4.
- **Build against fold** (build-order step 4): an index built at once
  over N blocks answers the same as an index built over fewer blocks and
  then followed up to N, through the tip layer and its folds. On the
  regtest chain, an index built at height 200 and followed to 240, with
  folds of 12 blocks, gives every answer of an index built at 240, and
  its flat files are those of an index built at the height of its last
  fold, byte for byte, `ids.dat` and `undo-groups.dat` included. The
  folds write `ids.dat` also from summaries that a restart read from their
  files. Reorganisations from copies of the node's files cut at earlier
  points, the refusals, a node that is behind at a block below the last
  settled one, a fold stopped after each of its steps (the
  repair cuts the table of ids back to the one before the fold), and a
  start that another thread stops while it folds are checked the same way.
  On mainnet, indexes built at 977,940 and at 977,076 were followed to
  978,184, with one fold and with 7 folds of 144 blocks, and compared
  with the index built at 978,084: the five flat files are the same byte
  for byte, and 4,138 questions get the same answers, with the tip layer
  and from the settled files alone. The questions sample the blocks, the
  transactions of 12 blocks, the transactions that they spend and 3,000
  of their addresses; not every address is asked. The `undo-groups.dat`
  that the scanner in C computes is the file that a throwaway program
  computes with the walk of the entries and the CRC in Haskell
  (`Node.UndoFiles.entryOffsets`, `Kernel.Crc32c`).
- **Join against build** (build-order step 6): on the regtest chain, the
  join of base and recent after the folds to 224 writes the file of ids,
  the address file and their tables of an index built at 224, byte for
  byte, also with parts of one block each; its manifest is the one of
  that index but for the names of the base files, and the flat files do
  not change. A join stopped after each of its steps, a join without
  room and a join that fails leave an index that answers as before, and
  the next start leaves only the files of the manifest and the folder
  `follower`. A question that took the layers before the join answers
  from the files before.
- **Spends of a later transaction in the same block** (`IdOrderSpec`): on
  the regtest chain of Bitcoin Cash Node, the first build, a follower
  whose tip layer holds blocks 117 to 130 and a follower that folded
  blocks 117 to 128 give each output of blocks 117 to 119 the spender
  that the node gives, each input its amount and its address, and each
  address its transactions and unspent outputs of blocks 117 and 119.
  Both followers, and a join after the fold, answer every question as
  the first build, and the fold and the join write its files. The
  regtest chain of Bitcoin Core cannot show this: no transaction there
  spends one after it (edge case 8).
- **Restart against start** (`Follow.RememberedSpec`): on the regtest
  chain, a restart that takes the walk and the summaries of the start
  before walks no file and summarises no block, and answers every
  question as that start. A file of the node that grew, or that was
  written again with its time of change set back, is walked again; so
  is every file that changed within the window before the stamp. A
  remembered walk cut short, with a changed byte, of another folder of
  the node or of another table of blocks, gives a walk of every file,
  and a table whose places changed is still refused. A summary file with
  a changed byte is summarised again and written again as it was. On
  mainnet, a restart at 978,327 answered 4,295 questions as a start with
  no folder `follower` ("Measured" of "Following the chain").
- **Answers against haskoin-store** (step 3): the trial `store-compare`
  (`bench/trials/StoreCompare.hs`, a benchmark that the tests do not
  run) makes a regtest chain, serves it with a real Haskoin Store 3 and
  with the indexer, both following one node, and asks both the same
  requests; decision 4 of `decisions.md` gives the result. testbed
  runs the node, and Valkey and the store in containers, for as long as
  the trial runs. The store is the one of the flake of haskoin-store at
  its release 3.0.0 (commit 07e974cb), on haskoin-core 4.0.0, which Nix
  builds or takes from a binary cache; `--store-image` runs the
  store of an image instead. Both servers follow the chain while it
  grows, and the indexer folds once. Three stages of unconfirmed
  transactions follow, with `/health` and `POST /transactions`. With
  `--chain bch`, the same runs on a regtest node of Bitcoin Cash Node, on
  the chain of the test data of Bitcoin Cash, with each address in every
  form that haskoin-store reads, five stages that move tokens, two of
  which end with no message of the node, and blocks across the switch to
  one-minute blocks. With `--hw BIN`, the trial then runs `hw` against
  the indexer, against wallet mode, and on Bitcoin against wallet mode on
  a pruned node, and syncs the same wallet on the store (`Trial.Hw`). The
  test suite pins each route on the regtest data (`WebSpec`), and the
  routes and the loop of a follower (`Follow.LoopSpec`): a block of the
  tip layer, a block that joins at a wake, a block that joins during a
  fold beside the calls, each kind of failure, and a stop during a fold
  that the next start repairs.
- **The mempool** (step 5): the messages that a regtest node of Bitcoin
  Core 32.1 published for each case (`test/data/sequence`) are read as the
  node meant them (`Node.SequenceSpec`). The ZeroMQ subscriber talks to a
  server of ZMTP in the test (`Node.ZmqSpec`), and the reading of the RPC
  is checked on answers of a regtest node (`Node.RpcSpec`). The mempool
  layer and its join into each answer are checked against values worked
  out by hand from the rules of haskoin-store (`Layers.MempoolSpec`,
  `AnswersSpec`), and a follower takes out of the mempool the
  transactions that a new block confirms or conflicts with (`FollowSpec`).
  The loop of a follower also runs beside a node that the test process
  serves, RPC and channel `sequence` (`RpcNode`): each step of the node
  is a step of the test, so a block comes between two questions of the
  indexer without a race. It proves that a transaction left out for an
  output of a block not followed yet joins after that block
  (`Follow.LoopSpec`), and that a node which still loads the mempool of
  its drive is waited for, on both programs (`Follow.NodeSpec`).
  haskoin-wallet was then run against the indexer with no proxy, on
  regtest and on mainnet: decision 4.
- **Answers against the node and the bytes of the chain** (step 3): on the
  regtest chain, each answer of the settled files is compared with what
  the node says in `chain.json`, and each kind of damaged file gives its
  failure. On mainnet, `bench/check/answers_check.py` parses the blocks
  itself and checks the answers of 25 blocks, from the first ones to the
  last settled one: 42,499 transactions against their bytes, 9,633
  inputs and 280 spenders against the bytes of the other transaction,
  the balance, history and unspent outputs of 50 addresses against their
  transactions, raw transactions, and the two repeated coinbases. That an
  output is unspent, and that a history is complete, is not checked
  there: it rests on the checks of the first build.
- **The rules of the answers, over every path** (`AnswerRulesSpec`): one
  fact of the chain is answered from the base files, the recent files,
  the tip layer or the mempool, by the whole index or by wallet mode, on
  Bitcoin or on Bitcoin Cash, and the usual fault is a rule that one of
  these paths keeps and its sibling does not. The header of the spec is
  the one home of the rules of a balance, a list, a spender, a page, a
  start and an id that the index does not hold, each with its source. Each rule is one group of tests, made from
  a table of the ways in which the index holds the chain and a table of
  what the mempool holds, with the expected values written by hand from
  `chain.json`. A new path is a new row there. A rule that an older spec
  tests over every path is named there with that spec.
- **Totals against the node** (step 2): the count and the sum of unspent
  outputs must match what `gettxoutsetinfo` reports, once the outputs that
  the node never stores are set apart: a script that starts with
  `OP_RETURN` or has more than 10,000 bytes, the coinbase of the first
  block, and the two coinbases of 2010 that a later one replaced (edge
  case 6). `bench/check/totals_check.c` shares no code with the indexer.
  It maps the chain from the node's block files, parses every block,
  checks its merkle root, and sums the outputs that `spenders.dat` leaves
  unspent. It fails on a spender that no chain allows: before the block
  of its output, or the transaction of the output itself. It counts apart
  the spenders before their output in its block, which only a block of
  Bitcoin Cash has (edge case 8): the files of both chains have the same
  magic bytes on mainnet and on regtest, so it cannot tell which rule
  holds. On mainnet at height 978,084, its numbers are those of
  `gettxoutsetinfo none 978084` of the node, with `coinstatsindex`, to
  the satoshi:

| | The node and the index |
|---|---|
| Hash of the block | `0000000000000000000105d18302f3dae1bd5f77b364c43700dad839a13a8819` |
| Unspent outputs (`txouts`) | 162,493,261 |
| Their amount (`total_amount`) | 20,118,785.47272472 BTC |
| Never stored, up to the block (`total_unspendable_amount`) | 230.15227528 BTC |
| Block 978,084: the outputs it spends, its coinbase, its other outputs, never stored | 1,741.63904228, 3.13541080, 1,741.62863148 and 0 BTC |

The amount never stored is 50 BTC of the first block, 100 BTC of the
replaced coinbases, 51.19382624 BTC of unspendable scripts and
28.95844904 BTC that miners did not claim. The node gives only the sum,
and it is the subsidies of all the blocks less the amount of the set, so
it adds no check to the amount. A check of each block adds one: the
outputs that `spenders.dat` says a block spends are one for each of its
inputs, and their amounts less its outputs are the fees of `blocks.dat`,
which come from the undo data. A spender moved to another block leaves
the totals as they are, and fails this check in both blocks. Every block
passed it. The address file holds 159,858,066
of the unspent outputs, 18,401,631.51921205 BTC, and the 2,635,195
others, 1,717,153.95351267 BTC, have no address.

- **The table of ids against the blocks**: on the regtest chain, the
  scanner gives each transaction the id that the node gives in
  `chain.json` (`Scan.RecordCases`), and step 2 writes it at 32 times its
  number (`Build.ScanSpec`). `bench/check/ids_check.py` shares no code
  with the indexer: it maps the chain from the node's block files, parses
  sample blocks (the first and the last, one in each sixteenth of the
  chain, the three with the most transactions and, on mainnet, the
  blocks of the two pairs of coinbases with the same id), checks the
  merkle root of each, and compares the id of each transaction with its
  record of `ids.dat`. It passes on the regtest index, and fails when one
  byte of the table is changed. On mainnet at 978,084 it checked 68,445
  transactions of 24 blocks, the block of 12,239 transactions at 367,853
  among them, with no failure, and found the same 32 bytes at the two
  numbers of each pair of coinbases with the same id. It took 4 minutes
  with the node's files out of the cache.
- **The answers that read the table of ids**: `countedIndex` pins their
  reads on regtest (`AnswersSpec`): the 260 transactions of an address
  are one read of the table and no read of a transaction, a block with
  every id one read of the table and nothing else, the spender of an
  output one read of the table. `Settled.TxsSpec` pins the runs of
  numbers that share a read and the refusal of a number past the chain,
  and `FollowSpec` the ids of numbers on both sides of the last settled
  block, through the tip layer.
- **The node of the specs**: the specs of wallet mode, of the log, of a
  node of the user's and of the node that the indexer runs need a real
  `bitcoind` of Bitcoin Core on regtest (`withBitcoind` of `Programs`).
  They take the one of the `PATH`, so a developer's node keeps working;
  else the one that an earlier run of the tests downloaded into
  `$XDG_CACHE_HOME/haskoin-indexer-tests` (or
  `~/.cache/haskoin-indexer-tests`); else they download it there, with
  the code and the table of releases of the product (`findNode` and
  `downloadNode` of `Embedded`): the same release, the same SHA-256, and
  a program kept only once whole. A program of the cache that does not
  answer `--version` as Bitcoin Core is downloaded again. The specs run
  in 8 processes at once: a lock file of the cache makes one download,
  and the others wait, then take its program. A case that gets no node
  fails when `CI` is `true`, as GitHub sets it, and is pending elsewhere,
  with the reason: CI can no longer skip these specs in silence. Not a
  node in a container: the indexer starts, confines and reads the files
  of its own node, and a container would test a setup that no user runs.
  Not Nix: CI and many machines have none.

## The standard benchmark

Is a build faster or slower than an earlier one? A whole first build of
mainnet with the trials of its answers takes hours, too long to ask this
at each change. `bench/standard.py` answers in about 12 minutes, the same
way each time. It is a tool of the developers, and the tests do not run
it. The head of the script gives its commands, and
`bench/standard_parts/design.py` holds what is measured and the limits.

A run measures seven areas:

- **First build**: mainnet cut at block 300,000, a scan of 60 recent files
  of blocks of mainnet, and the whole of testnet4 up to block 167,876,
  each 3 times.
- **Small requests**, **lists of 100** and **huge pages**: every route
  that reads, one request at a time, then 13 workloads with 1, 4 and 64
  clients (the two heaviest with 1 and 4), and light requests at a fixed
  rate beside clients that ask huge pages. All is done in two passes.
- **Compression**: the sync of a wallet with gzip and zstd.
- **Cold files**: ten of the workloads with their files not in memory.
  Before each request of 1 client, or before the first of a series for 4
  and 64 clients, every file that the server reads leaves the page cache.
  The files of mainnet take 1,060 GB, so most of its requests read the
  drive, and a build that is only fast from memory would pass the other
  areas. The report also gives what each request read from the drive, and
  the time of a read of the drive without the server: when that one moved,
  the drive did.
- **Follower**: its start, 300 new blocks and 3 folds, 5 times.

One more area is measured only when it is asked for by name, and has no part
in the score of all, so that the runs made before it stay comparable:

- **Wallet sync** (`--area wallet`): the first sync of wallet mode on the
  whole of testnet4, with the accounts of a public test wallet. It needs a
  node, and a node on the network gets new blocks. So `prepare-wallet`
  copies the block files and the chain state of a stopped node once (14 GB),
  and the benchmark starts Bitcoin Core on this copy with its network off
  and no peer. Each sync gets a node that has just started, on cores of its
  own, with all its files in the page cache: the drive is shared with the
  rest of the system, and its speed would hide a change of the program. The
  report gives the time until the indexer answers a question about an
  address, its processor time, its largest resident memory, the bytes that
  it wrote to the drive and the size of its index. The processor time of the
  node is given apart, in no score. The files of the two indexes are
  compared, and a few answers too: they stay the same when a build only
  changed the format of a file.

The server of the requests is `bench/ServeIndex.hs`: the code of the program
over the index of testnet4 that the run has just built, with no node. Its
best block and the time of its `/health` are fixed, so two builds give the
same bytes. The run asks every request once and keeps the digest of each
answer: a build that is faster because it answers something else is found
out.

Four choices make two runs comparable:

- **A pinned program.** A build that never changes is measured at the
  start and at the end of each run. When its figures moved by more than
  2 %, the machine changed, and the report says that the comparison is not
  reliable.
- **Costs beside times.** For each request the report also compares the
  processor time, the bytes allocated and the read calls of the server.
  The last two hardly depend on the machine, nor does the live data of the
  server, which the report compares once.
- **Scores.** The score of an area is the geometric mean of the changes of
  its tests, and says nothing within 2 %, nor the score of all within 1 %.
  A single test is listed only past 8 % (12 % for a route asked one request
  at a time; a noisy test, a limit of its own), and when the repeats of the
  two builds do not overlap.
- **Frozen inputs.** The requests, the cores of the server and of the
  clients, and the load tool are kept outside the repository, and never
  change from one run to the next.

What it does not measure: how the indexer follows a node, the mempool, the
speed of the answers of wallet mode, the answers of mainnet, and the late
blocks of a whole first build of mainnet, whose sorts and joins are larger
than the memory. The first build of mainnet reads its blocks from the drive,
past the page cache, as the program does.

**Measured** on 24 December 2026, by five whole runs of 10 minutes, of two
builds in turn. The runs of one build differ by 0.3 % at most in the score
of all, and by 1.0 % in the score of an area, in speed and in processor
time. The bytes allocated for a request agree within 0.4 %, and the live
data within 0.1 %. The merge of the libraries bytewise and sediment
(`ba10184` to `f2fbc07`) gives 42 % more speed on the requests, for 31 %
less processor time; the benchmark of a whole day had said 1.4 times on the
same counts of clients. A few measures are noisy by nature: they have a
wider limit of their own and no part in the scores. Such are the speed of
whole blocks for 64 clients (51 to 73 a second in repeats of one run), two
routes that take 0.19 to 0.61 ms and 0.40 to 1.1 ms for the same work, the
processor time of the scan (16.5 seconds in most runs, 18 to 28 in a few, such
as those after a program that filled the page cache), and the resident memory
of the server, which settles at 210, 260 or 340 MiB when it starts.

The two routes are the 1,000 transactions of one address (`limit=0`) and 100
unspent outputs of the busiest address, asked one request at a time. Their
time swings only when the server has several cores. In 96 series of requests
for each of two builds (`f362aaf` and `11c2da6`), the medians of the series lie
between 0.20 and 0.48 ms, and 0.42 and 0.74 ms, on 4 cores, and within 4 % on 1
core. It is not how the runtime shares its work: with one core of the runtime
(`+RTS -N1`) that Linux may place on any of the 4, or with no parallel
collector, the time swings as much. More repeats help little: with 3 times
as many, two runs would still be up to 40 % and 20 % apart. The fastest answer
of a series hardly moves: at most 1 % and 5 % between two runs of one build, in
26 pairs. So the report has it as a test of its own, with the limit of a route
and a part in the scores. It does not show a change that slows only some of
the requests: the median stays in the report for that, with a limit of 50 % and
35 % and no part in the scores.

The cold files came later the same day. Four measures of them on one build
differ by 0.5 % at most in the score of the area and by 0.3 % in its
processor time; a single test by 5 % at most, but for the balance of one
address for 1 client (13 %), which is one read of the drive and has a limit
of its own. They take 36 seconds of a run.

The first sync of wallet mode came last, on a copy at block 167,956. In four
runs of one build (`11c2da6`), two syncs each, a sync took 47.8 to 49.6
seconds, 65.6 to 69.2 seconds of the processor and 259 to 281 MiB of memory,
and wrote 259 to 269 MiB to the drive for an index of 72 MiB. Runs of one
build, of two builds, differ by 2.5 % at most in time and in processor time:
the limit of its score is 3 %. A run takes a little over 2 minutes. Measured
in turn with `f5048f5` of 12 December, the build took 4.8 % less time and
5.6 % less processor time, for the same answers.

## The trial on testnet4

The first trial on a public chain with payments: testnet4, beside a node
of Bitcoin Core 32.1 on the same machine, with the release build and the
option `--net btctest4` alone, which finds the node's files, its RPC and
its ZeroMQ channel (December 2026). The chain held 164,068 blocks at the
first build, 14,953,122 transactions and 57,486,719 outputs, in 94 block
files and 13.8 GB. The node's best block was 164,167, so the index took
blocks 0 to 164,067.

**The first build.** Each run started from an empty folder, with the
node's files dropped from the page cache, while the node ran. The small
machine is the scope of "The build as one run". There were eight runs on
each machine.

| | 24 cores | 4 cores, 8 GB allowed |
|---|---|---|
| Map | 0.7 seconds | 1.3 seconds |
| Reading the blocks (step 2) | 5.4 to 6.8 seconds | 5.9 to 6.1 seconds |
| The spenders (step 3) | 1.6 to 2.3 seconds | 1.1 to 1.2 seconds |
| The ids (step 5) | 0.3 to 0.4 seconds | 0.3 seconds |
| The addresses (step 4) | 1.7 to 1.9 seconds | 2.9 to 3.0 seconds |
| Whole build | 10.1 to 12.2 seconds | 11.7 to 12.1 seconds |
| Most memory | 5.0 to 5.4 GiB | 1.35 to 1.47 GiB |
| Memory of the program after the build | 375 MiB | 241 MiB |
| Room on the drive at the peak | 2.82 GiB | 2.82 GiB |

The memory after the build is that of the build with one arena, which
gives back what `malloc` holds free at its end ("The build as one run").
The ways of `malloc` that "The build as one run" compares changed neither
the times nor the most memory, and builds on 24 and on 4 cores wrote the
same bytes. The index at 164,067 is 992,266,613 bytes: 431.5 MB of
addresses, 229.9 MB of `spenders.dat`, 179.4 MB of ids, 119.6 MB of
`txs.dat`, 29.5 MB of `blocks.dat`, and 2.2 MB of the tables of the two
sorted files.

**Totals against the node.** At 164,067, `totals_check` gives the
numbers of `gettxoutsetinfo none 164067` to the satoshi:

| | The node and the index |
|---|---|
| Hash of the block | `0000000000eb340809f2101740ce4ba79cf7c391eb5be462d6525205d56e39fa` |
| Unspent outputs (`txouts`) | 14,304,891 |
| Their amount (`total_amount`) | 7,256,200.89461911 BTC |
| Never stored, up to the block (`total_unspendable_amount`) | 947,199.10538089 BTC |

The address file holds 14,293,272 of the unspent outputs,
7,256,000.72151861 BTC, and the 11,619 others, 200.17310050 BTC, have no
address. The amount never stored is 50 BTC of the first block,
946,899.06224078 BTC of unspendable scripts, which testnet4 burns in
large amounts, and 250.04314011 BTC that miners did not claim.

**Answers against the bytes and the node.** `answers_check.py`, with
`--network btctest4`, checked 27 blocks from the first one to the last
settled one: 2,954 transactions against their bytes, 264 inputs and 159
spenders against the bytes of the other transaction, 30 raw
transactions, and 25 addresses: no failure. `bench/check/node_check.py`
asks the running program and the node's RPC: each block of a list
against `getblock`, each of its transactions against `getblock HASH 3`,
with the amount and script of each spent output from the node's undo
data, and 40 addresses that the blocks pay against `scantxoutset`. On 14
blocks of the settled files and of the tip layer, 2,709 transactions,
5,002 inputs and 40 addresses: no failure.

**A fold.** A second program served an index built with 242 blocks in
its tip layer (`first-build --unsettled 242`) and folded 144 blocks at
the arrival of block 164,169. Its `txs.dat`, `spenders.dat` and
`blocks.dat` are then those of a first build at 164,069, byte for byte,
and the totals at 164,069 are those of the node. The bench `answers` gave
the same answers from both indexes for 146 blocks around the fold with
their 9,122 transactions, and for 60 of their addresses.

**Following.** The program followed the node for about 3.5 hours on 1
December 2026, through blocks 164,168 to 164,194, and started again four
times on the built index: each start read the node's whole mempool within
the second. Some blocks were dated up to 2 hours ahead (edge case 20). A
watch compared the program with the node: every 20 seconds the best block,
at each new block the last 30 heights by hash, every hour the last 300,
and every 10 minutes `/health` and the mempool against `getrawmempool`.
Every check agreed: the same blocks, `/health` 200, no transaction of the
node's mempool missing and none left over. The node did not reorganise.
The program held 329 to 338 MiB after each start on the built index, and
no more after hours. The node gave the version 320100, `/Satoshi:32.1.0/`,
so the program wrote no line on it (decision 2).

**A wallet.** A wallet of `hw` held test coins of the user. Through the
indexer alone, `hw` synced, published a payment and a second payment that
spent the unconfirmed change of the first, and confirmed both. At each
stage, unconfirmed and then confirmed, the balances and unspent outputs of
the five addresses of the wallet were those worked out by hand by the
rule of haskoin-store, on both programs, and each unspent output was
unspent at the node. `hw sendall` then sent every coin back to the user
(172,764 satoshis less a fee of 2,512, 314 vB × 8 sat/vB, in one output
of 170,252). The node then had none of the outputs of the wallet unspent,
and `hw` showed no coin. A transaction that the wallet had signed before,
on an output that the return spent, got 400 and the reason of the node:
`A node refused the transaction: bad-txns-inputs-missingorspent`. Neither
the indexer nor `hw` showed it afterwards.
