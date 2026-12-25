# Why these choices

- **Why no database.** A database gives a write-ahead log, transactions and
  a sync to disk after each write. An index needs none of them, because it
  can be computed again from the chain. Databases such as LMDB and RocksDB
  are also at their slowest on the work of a first build: billions of keys inserted in random
  order.
- **Why not one file for each address.** There would be over a billion
  files. The file system would spend more on its own tables than any
  database does.
- **Why the address key has 12 bytes and the transaction id only 8.** The
  record of an address holds its amounts, and nothing checks them at read
  time. So the key itself must make a collision practically impossible:
  with 8 bytes, there is about a 6% chance that two addresses of the chain
  share a key. A transaction is read and checked against its full id
  anyway, so 8 bytes are enough there.
- **Why an unspent output is not checked against its transaction.**
  Since 2026-12-05 an unspent output comes from the record of its
  address, the table of ids and `txs.dat`, and its script is the one
  that haskoin-core makes of the address asked. On the Bitcoin networks
  that is, byte for byte, the script of every output whose key is the
  key of the address: haskoin-core gives an address to one form of each
  kind of script, with the shortest pushes, and no address, so no key,
  to the same form with longer pushes. The check of each output against
  its transaction, which read the transaction from the node's files,
  compared the same 12 bytes of the key, so it could not see two scripts
  of one key either. Such a pair takes about 2^48 attempts to someone
  who chooses both scripts. The balance of the key is then the sum of
  both, before and since. The unspent outputs of the second script came
  with their own script and address, and now come with those of the
  address asked. `hw` keeps only the coins of its own addresses, and
  refuses an answer in which a coin has another script than its
  transaction pays: before, it dropped those coins; now, it refuses the
  answer. Its addresses are of one key of its own, so a pair with one of
  them takes 2^96 attempts. A guard would carry more bytes of the
  SHA-256 for each output in the address file.
- **Why the spenders need a step of their own.** The undo data gives the
  script and the amount of a spent output, but not the number of the
  transaction that made it. Only the join of step 3 gives that number.
- **Why the tip has no file.** It is a value in memory that is computed
  again from the node's files. So there is no undo log to keep correct.
- **Why a group of undo entries has a CRC, and a file of its own.** The
  checksum of an undo record covers the whole undo data of its block: a
  full transaction that reads only its entry cannot check it. The first
  build proves the checksum of each record, and the scanner computes the
  CRC-32C of each group of bytes that it proved, as it steps over them:
  a question finds with the CRC a byte of the node's files that changed
  since, as after a reindex or on a damaged drive. A CRC of 32 bits finds
  every change of 32 bits in a row or fewer, and misses a random change
  once in four billion; it is no defence against someone who writes the
  node's files, and neither is the index, which the same user writes. The
  CRC-32C has an instruction on x86-64 processors since 2008 (SSE 4.2),
  which the program chooses when it runs, with no option of the compiler
  for the processor that builds it, and a table in plain C elsewhere.
  The groups have a file of their own, not 8 more bytes in each record
  of `txs.dat`: a record for each group of K entries is K times smaller
  than one for each transaction, `txs.dat` keeps its format and its
  bytes, and the tip layer keeps the groups of its blocks for the fold.
- **Why the whole id of each transaction, against principle 4.** The
  index found an id from a number by reading the transaction from the
  node's block file and hashing it. The comparison with haskoin-store
  ("Against haskoin-store") showed three answers slower for that
  reason: a page of 200,000 transactions of an address (1.2 s against
  0.23 s on 4 cores), the ids of a block of 12,475 transactions (5.8 ms
  against 1.7 ms), and the spenders of a transaction with many spent
  outputs (52 ms against 13 ms). The table of ids gives an id with one
  read of 32 bytes, and the ids of a block or of a page of history with
  one read of records next to each other. On mainnet, on 4 cores, the
  page now takes 76 ms against 1.16 s before, the ids of the largest
  block 1.3 ms against 3.3 ms, and a payout with 1,298 spenders 12.5 ms
  against 51 ms ("The cost of each question"). Its price is 48 GB of drive on
  mainnet, half of the index before it. The scanner computes every id
  anyway, so step 2 writes the table with no more work of the
  processor. The build keeps `txids.dat`, the first 8 bytes of each id,
  for steps 3 and 5: they read 12 GB of it, where the starts in the
  table would be 48 GB, and step 5 reads its file two to six times; it
  costs 12 GB of writes in step 2 and of room until step 5.
- **Why the table of ids has no checksum.** The records of the index
  are trusted as the indexer wrote them, as are the history numbers of
  the address file: a record of the table that the drive damaged gives
  a wrong id, as a damaged history gives a wrong transaction. A check of
  an id against its transaction costs the read and the hash that the
  table saves. The checksums of the sorted files cover whole files that
  never change, and are compared before a fold or a join reads them, not
  at a question; the table grows at each fold.
  The checks are on the node's files instead: the
  merkle root, the checksum of the undo records and the CRC of the
  groups, because another program writes them, and writes them again at
  a reindex.
- **Why the file of spenders holds the index of the input.** A full
  transaction gives, for each spent output, the id of the spender and
  the index of its input that spends the output. Until 2026-12-05
  `spenders.dat` held the number of the spender alone, and an answer
  read the record of each spender in `txs.dat` and its bytes in the
  node's block file, and walked its inputs to the one that spends the
  output: on mainnet, with the files in memory, 14 µs of the 42 µs of a
  whole answer of a recent transaction, and 26 of 59 at random heights;
  79 to 135 µs of 404 to 536 µs with the pages dropped. The index costs
  2 bytes a record, 6 in place of 4: 8.1 GB on mainnet. 2 bytes hold any
  index: the largest count of inputs of one transaction of mainnet is
  20,000, to height 978,084, and Bitcoin Core refuses a block whose
  bytes without the witnesses pass 1,000,000 (`bad-blk-length`), where
  an input has 41 such bytes at least: 24,390 inputs at most. 1 byte,
  with the walk for an index past it, would leave the walk to 244
  million spends, 6.8% of those of mainnet, and to 14.9% of those of
  testnet4; 4 bytes would cost 16.2 GB, and a file of its own a second
  read. An answer no longer checks that an input of the spender spends
  the output, as it reads nothing of the spender. The index comes from
  the scanner, which reads it in the bytes of a block that its merkle
  root proves, in the first build and in a fold alike, and step 3 of the
  first build checks that each spend names an output of the chain that
  nothing else spends. A record that the drive damaged gives a wrong
  spender, as a damaged history gives a wrong transaction (the decision
  above).
- **Why the runtime keeps its default options, all but three.** On
  2026-12-01 the options of the collector that the GHC user guide
  suggests were measured against the defaults on mainnet, on 24 cores and
  inside 4 cores and 8 GB, with the benches of the join, the fold, the
  start and the answers: a larger limit of large objects (`-AL256m`), a
  larger allocation area (`-A64m -n4m`), fewer threads of collection
  (`-qn4`) and one thread (`-qg`). A larger limit changed nothing but the
  start, by 0.6 s. A larger allocation area cut the collections of a join
  from 71,000 to 2,000, but the join held 5.2 GB in place of 2.8, and the
  questions slowed inside 4 cores. Fewer threads of collection made the
  folds, the joins and the start faster on 24 cores, where each
  collection stops 24 threads (a fold of 144 blocks took 35 s with the
  default and 23 s with `-qn4`). But they slowed the question that reads
  100 transactions at once, which runs on many cores, by 65 to 90 %
  (147 to 182 ms with the default, 266 to 283 ms with `-qn4`, on 24
  cores). The server answers, folds and joins on 4 cores by default
  (`--cores`), where `-qn4` is what the runtime does anyway and `-qg` is
  slower: so the defaults stay. A server that is given many cores, and
  whose folds matter more than its reads of many transactions, can take
  `+RTS -qn4`.

  On 2026-12-05 four more options were measured, on a server of testnet4
  inside 4 cores and 8 GB (8 connections for 10 s on each question) and on
  mainnet (8 threads that asked 100 whole transactions for 30 s): the
  size of the stack chunks (`-kc4k`, 32 KiB by default), a larger
  allocation area (`-A16m`, 4 MiB a core by default), two threads of
  collection (`-qn2`) and the non-moving collector (`-xn`). A smaller
  chunk of stack gains only where a thread is forked for each
  transaction: such a thread outgrows its first stack of 1 KiB. One
  transaction whole allocated 227 KB in place of 312, but Warp's own
  threads gain nothing, and the transactions read one by one were 4 %
  slower. A larger allocation area slowed `/health`, the transactions of
  an address and the balances by 15 to 18 % on testnet4, and costs its
  size on each core that the runtime starts with: a server on 24 cores
  held 313 MiB with `-A16m` in place of 184. Two threads of collection
  and the non-moving collector were slower or the same everywhere, and
  the second holds more memory. A smaller growth of the old generation
  (`-F1.5`) held 1,018 MiB on mainnet in place of 1,286, for 1.5 % fewer
  answers, but made twice as many major collections, whose cost grows with
  the mempool. So the defaults stay: what the forks of the transactions
  cost is for the code to remove. Neither `-n` nor `-I` was measured then.

  The slice is the first of three exceptions. Since 2026-12-06 the program runs with a
  time slice of 1 ms, in place of GHC's 20 ms: `package.yaml` links it
  with `-N -C0.001`. A thread runs for a slice before the next thread of
  its core. Only `-C` counts: the runtime ticks as often as the slice
  needs it, and `-V0.001` alone changed nothing. Beside pages of 200,000
  items, a light request waits for the slice of a thread of a page to end
  ("A huge question on a thread of its own" has the table). Over HTTP on
  testnet4 inside 4 cores and 8 GB (2026-12-06), among light requests at
  12,606 a second on 64 connections beside 2 or 8 clients that asked
  pages of 200,000 transactions, the slice cut the 99th percentile of the
  light requests from 25.2 and 26.1 ms to 7.1 and 8.1 ms, for 2 % fewer
  pages a second with 8 clients. On five light questions with 16 and 64
  clients the slice moved the answers a second by −1.0 to +2.5 %, within
  the spread of two runs. An earlier measure (2026-12-05) found a cost of
  1.7 to 3.7 % on the balances of 100 addresses, as each core goes
  through the scheduler 1,000 times a second; the later one found 1 to
  4 % more answers with the slice, from a server just started against
  one that had served for 3.4 hours.
  An idle server wakes more often (70 times a second instead of 15, for
  50 ms of processor in 60 s against 40). The first build of mainnet
  (24 cores, a budget of 30 GB, 2026-12-06) took no longer with the slice
  than the drift of the drive from one build to the next: eight builds in
  turn took from 475 to 777 s, whatever the slice, and the time that the
  threads computed was the same. `+RTS -C0.02 -RTS` gives a user GHC's
  slice back. The benchmarks are linked with the slice of the program, so
  that they measure what the program does: a measure made before
  2026-12-06 ran with 20 ms, and a run with `+RTS -C0.02` compares with
  it.

  The pieces of the allocation area are the second one, since 2026-12-24.
  The runtime gives each core 4 MiB to allocate in, and collects, on all
  cores at once, when one of them has used its own. A core that writes a
  large answer so made the others collect with most of their memory
  unused. With `-n256k` the area of all cores is cut into pieces of 256
  KiB, and a core takes the next one when it needs it. The memory of the
  process stays the same. On testnet4 inside 4 cores, answers a second
  before and after, three runs each:

  | Question | Clients | Before | After |
  |---|---|---|---|
  | The sync of a wallet | 1 | 7,502 | 7,657 |
  | The sync of a wallet | 4 | 17,490 | 18,365 |
  | The sync of a wallet | 16 | 18,564 | 19,196 |
  | The sync of a wallet, gzip | 4 | 13,136 | 13,615 |
  | Transactions of a block | 4 | 351 | 357 |
  | Transactions of a block | 16 | 356 | 369 |

  The balances, the lists of 100 and the pages of 200,000 items moved by
  less than 2 % either way.
  Pieces of 128 and of 512 KiB gave the same. With `-n256k`, areas of 2
  MiB a core gave 5 to 9 % fewer answers of the sync, of 100 transactions
  and of 200,000 transactions; areas of 8 MiB gave 1 to 4 % more of the
  large answers and 7 % fewer balances of 100 addresses, for twice the
  memory. So the area stays at 4 MiB.

  The first build pays for it. With pieces of any of these sizes, or of 1
  MiB, the scan of mainnet to block 300,000 took 6.2 s in place of 5.9 and
  the step of the spenders 2.3 in place of 2.0; those of testnet4 3.5 in
  place of 3.3, and 1.2 in place of 1.0. That is 2 to 6 % of a build,
  which a server runs once: the answers count for more. `+RTS -n4m -RTS`
  gives a first build the whole area back.

  Memory that goes back to the system at once is the third one, since
  2026-12-25 (`--disable-delayed-os-memory-return`). After a full
  collection the runtime gives back the memory that it has no use for. By
  default it tells the system that it may take the pages when it needs
  them (`MADV_FREE`), and until then they count as memory of the program:
  150 MiB on average in a first sync of wallet mode. A user, or a limit of
  a container, sees them as used. With the option the pages go at once
  (`MADV_DONTNEED`), and the system clears new ones when the heap grows
  again. On 40,000 blocks of mainnet from 878,000 on, two runs each:

  | | At its leisure | At once |
  |---|---|---|
  | Time | 63.6 and 64.3 s | 64.6 and 64.9 s |
  | Largest resident memory | 583 and 586 MiB | 482 and 489 MiB |
  | Mean resident memory | 476 and 479 MiB | 348 and 352 MiB |

  The server does not pay for it. The standard benchmark of 2026-12-25 compared
  the program of 5a2f893 with one that has this option and the faster first
  sync, on testnet4 inside 4 cores: the small requests moved by -0.3 %, the
  lists of 100 by +0.7 % and the huge pages by +1.6 %, all within its noise.
  While 300 new blocks came, the program held 231 MiB at most in place of 283.
  `+RTS` has no word that turns the option off again: a user who wants GHC's
  default builds the program without it.
