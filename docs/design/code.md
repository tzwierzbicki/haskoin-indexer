# The code

The indexer is a Haskell package that uses haskoin-core 5 for the
types of the chain and haskoin-client, in its modules `Haskoin.Store.Data`
and `Haskoin.Store.Api.*`, for the values of the answers, the
parameters, the errors and the report of `/health`. Those modules were
the package haskoin-store-data until haskoin-core 4.0.0 took them in (they are in haskoin-client now):
where this document says haskoin-store-data, it names them. The JSON of
the large answers is written by the indexer itself, straight into bytes
(`Web/Json`): the bytes of the encoders of `Haskoin.Store.Data`, which
the tests compare on generated values, in a fraction of their time
("Through HTTP"). The small answers keep those encoders.

```
src/Haskoin/Indexer/
  Node/        the node's files and the node itself
    BlockFiles   pure: records of blk files, the XOR key
    UndoFiles    pure: records of rev files, their checksum, the spent outputs
    Splits       pure: whether a chain is the one of its network, by the splits of Bitcoin Cash
    Version      pure: the program and the release of the node, a refusal or a warning
    BlockTable   pure: the block records of all the files in three arrays
    HashIndex    pure: hashes in one string of bytes, a row found by its hash
    ChainMap     pure: headers to main chain, block to undo record
    BlocksFolder input/output: the files of the folder, the walk of all of them
    OpenFiles    input/output: the node's files kept open between reads, so many at most
    Rpc          input/output: the JSON-RPC of the node, with its cookie file
    Zmq          input/output: a subscriber of ZeroMQ, without a library
    Sequence     pure: the messages of the channel sequence, and a lost one
    Rest         what the indexer asks the REST interface of a node, and the formats of the answers
    Rest/Client  input/output: the client of that interface, on a connection that stays open
    Hints        pure: the hashtx and hashblock notifications of Bitcoin Cash Node, read as hints
    Inbox        input/output: the queue between the node's notifications and the follower
  Work         the work of a block header, to tell the best of two chains of the node's files
  Kernel/      the bindings of the kernels in C
    Sha256       the hashes that Haskell makes
    Scan         the scan of many blocks of a file in one call, the unmasking
    ScanRecords  the scan that fills the arrays of the records of step 2
    Route        the copy of each record of an array to the buffer of its bucket
    Spend        the index of the transactions of a range and the join of step 3
    Ids          the count of the ids of each bucket and the records of step 5
    Mark         the mark of the funding records whose output is unspent
    Crc32c       the CRC-32C of the groups of undo entries
    Hex          hashes in hex as the answers print them, reversed
    Gzip         the gzip of the answers
    Lookup       the record of a key in a sorted file, for a question
    Fetch        a settled transaction from its id to the raw bytes or the JSON of an answer
    SegWit       the witness program of an address from its text
    BytesHex     bytes in hex, for the raw transactions and the witnesses of the answers
    Descriptors  a file of the index opened once more for each core, for the kernels
    Rows         the rows of a page of an address: their ids and blocks, their order, and their JSON
  Scan/        the scan of a block
    Record       what a scan gives: a record for each transaction, the totals
    BuildRecord  the records of step 2 of the first build, as C lays them out
    AddressKey   pure: the address key of a script, with haskoin-core
    Reference    pure: the scan with the decoder of haskoin-core
    Plan         pure: the chain by block file, the memory of a task, how many at once
    Totals       pure: a block checked against the map, the totals of a scan
    Chain        input/output: every file of the chain, several at once
    Summary      pure: what one block changes
    Tokens       pure: the outputs that hold tokens on Bitcoin Cash, marked in an address record
    OutputIndex  pure: the index of an output in its transaction, in the amount of an address record
  Build/       the first build
    ScanPlan     pure: tasks, buckets and ranges from the machine and the map
    ScanFiles    the files of step 2, their records and the marker
    Doubt        pure: which undo record of a doubt the chain holds
    Scan         input/output: step 2, from the map to its files
    Tip          pure: the chain of the build, and the digest of its places
    Marker       pure: the first line and the end of every marker
    Step         what the steps share: their folders, their markers, a start over
    Machine      input/output: the processors, the memory and the open files
    SpendersPlan pure: the work and the memory of each range of step 3
    SpendersFiles the files of step 3, the layout of the bits and the marker
    SpendJoin    pure: the rules of the join of step 3, slowly
    UnspentBits  pure: the bits of a range
    BlocksFile   pure: the records of blocks.dat from the map and the totals
    Twins        which of two transactions with the same start of id is meant
    Spenders     input/output: step 3, from the files of step 2 to its own
    PartsFile    input/output: a file that several tasks write, and its checksum from their memory
    TxidsPlan    pure: the buckets and the groups of step 5 from the machine, the first id of a bucket
    TxidsFiles   the files of step 5 and the marker
    Txids        input/output: step 5, from txids.dat to the file of ids
    Replaced     the outputs of a transaction that a later one replaced
    UnspentMark  the mark of the unspent funding records of a bucket
    AddressesPlan pure: the memory of each bucket of step 4
    AddressesFiles the files of step 4 and the marker
    Addresses    input/output: step 4, from the buckets to the address file
    FirstBuild   input/output: the whole build, its states and its events
  Files/       pure: one module for each settled file, its format, read and write
    Blocks, Txs, IdTable, Spenders, Txids, UndoGroups, Manifest, Damage
    Address/     the record of an address: Record, Build, Pack, Lookup, Join, Fold
  Settled/     the answers of the settled files: what the tip and the mempool join
    Index        input/output: the open index, its checks, its reads at a place, its failures
    Confirmed    the facts of the chain that the readers take, from one layer or two
    CachedTxs    the settled transactions of an answer, through one kernel
    Txs          a transaction by number or by id, the outputs it spends, its spenders
    Blocks       a block as haskoin-store gives it, and its transactions
    Addresses    the record of an address, its history, its unspent outputs
    Rows         the rows of a page of an address, read and made JSON by parts
  Answers      the questions of the wallet, as values of Haskoin.Store.Data
  Networks     pure: the facts of each network, its files, its node and the blocks that prove its chain
  Options      the command line of the program
  Cores        input/output: the cores of the runtime that work for a question
  FanOut       input/output: the items of a question on the cores that have nothing to do, again after each wait for the bytes that they miss
  Cold         input/output: the reads whose bytes are not in memory, and one wait for many of them
  FolderLock   input/output: one indexer at a time on a folder, by the lock of the system in two places
  CheckDatabase  the check of the files of an index (`--check-database`)
  Exceptions   input/output: the failures that the program catches, apart from its stops
  Managed/     the node that the indexer runs
    Choice       pure: the node that the options ask for, the question before a first start
    Room         pure: the room on the drive that a network needs
    Program      pure: which program a bitcoind is, by its --version, and which one to run
    Release      pure: the archives of Bitcoin Core and of Bitcoin Cash Node that the indexer downloads, and their hashes
    Archive      pure: one file out of a tar archive
    Fetch        input/output: the program bitcoind, found or downloaded and checked
    Command      pure: the arguments of the node
    Spawn        input/output: the start of the node's process in C, its death signal, its confinement, the wait for its end
    Confine      the confinement of the node: what the system gives, the paths of its rule, its loader and libraries
    Node         input/output: the start, the watch and the stop of the node
    Sync         input/output: the wait for the RPC of the node and for its first download
    Nodes        input/output: the node with an RPC of its own, and the ordered stop of the program
    Answer       the user's answer to a question of yes or no
    IndexId      the id that ties a node's data folder to the wallet index that deletes its blocks
  Layers       the layers of an answer joined, and the summaries of new blocks
  FasterBlocks pure: where a chain of Bitcoin Cash switched to one-minute blocks, kept from one chain to the next
  Layers/      pure: the tip layer, the mempool layer, and the sorted records they keep
    Tip          the summaries of the blocks above the last settled block
    Mempool      the unconfirmed transactions, by id, spent output and address
    Outputs      pure: the outputs of a transaction read from its bytes, for the mempool
  Follow       input/output: the layers kept up to date with the node's files
  Follow/
    Watch        input/output: the blocks and undo records that the files hold beside the settled ones
    Remembered   input/output: the walk of the node's files that the next start takes, and the stamps that vouch for it
    Summaries    input/output: the summaries of the blocks of the tip layer, kept in files for the next start
    Chain        pure: the chain above the last settled block, a reorganisation too deep
    Fold         input/output: the lowest blocks of the tip layer written into the settled files
    Join         input/output: the base and recent files joined into a new base
    Loop         input/output: the calls of the follower while the program serves, the folds and joins beside them
    Node         input/output: the node's messages in their order, the mempool read whole, its state
  Web/         the routes of haskoin-store that the wallet asks, over HTTP
    Limits       the bounds of a request: items, offset, questions at once
    Routes       pure: the question of a request, or the error of haskoin-store
    Answers      the answers as a record of functions, those of one value of the layers, and their source
    Health       pure: the report of /health, in the format of Haskoin Store 3, from the layers and what the indexer knows of its node
    Json         pure: the JSON of the large answers, the bytes of Haskoin.Store.Data written at once
    Gate         input/output: the questions admitted and the turns of those that run, in order of arrival
    Application  the application of WAI: turns, bodies, encoding, failures to the log
    Compress     which answers are compressed, by the rules of haskoin-store, for a client of another machine
  Wallet/      wallet mode (its design: `wallet/README.md`)
    Mode/
      File       pure: the mode file, its fields, its frame and its refusals
      Start      pure: the mode of a start, or why it is refused
      Request    pure: a request of a new first sync, its file, and whether a start has taken it
      Folder     input/output: the mode file read and written, one change at a time, the request of a new first sync, the test of hard links
      Question   pure: the question before the first sync, and the one of a node folder of another
    Kept         input/output: the accounts that the index keeps, and the chains that it follows of them
    Node/
      Kind       pure: what wallet mode does with a node, by its own setting, or why it refuses it
      Prune      pure: the height to which the indexer prunes a node, and the node's answers
      Ceiling    pure: when the indexer turns the network of a node off, and on again
      Calls      input/output: the calls of the RPC that these decide, and the flag of the mode file
      Claim, Network  the claim on a node, and its network
    Account, Added, Derive, Descriptor/ (Checksum, Refusal), Export, Input, Record, Window
                 the accounts, their addresses and descriptors, what they add and export
    Index, KeyTable, Journal, Store/ (Manifest, Small), NewSync, View
                 the wallet index: its files, key table, journal and first sync
    Tip/ (KeySets, Match), Seen/ (Coder, Gather, Snapshot, State, Writer)
                 the tip layer and the seen set of the wallet index
    Follow, Follow/ (Chain, Course, Pool, SeenMerges, Statement, Steps, TipTxids, Web)
                 the follower of the wallet index
    Rest/ (Block, Range, Reference), Web/ (Answers, Published, Refusals)
                 its questions over REST and HTTP
  Embedded      the interface of a program that embeds the indexer, as hw: its calls, settings and failures
  Audience      pure: who reads a sentence, the user of the program or of a program that embeds the indexer, and who runs the node: so the remedy of a sentence, and whether it names an option
  Run           a run of the indexer: the lock, the mode of a start, the signals, and what a caller that goes on gets back
  Run/          what the program did, for its terminal or for a program that embeds the indexer
    Settings     what a run uses, the folders that it reads and writes among them, in place of the options
    Caller       where the lines of a run go, and who answers its questions
    Failure      why a run ended: typed failures, their sentences, the exception that carries them
    Node         the locks of the folders that a run keeps, the node that it runs up to its start, the version of a node
    Serve        the port taken before the node, the server beside the work that keeps its answers up to date, and their stop
    Whole        the whole index: the first build with its progress, the follower
    Wallet       wallet mode: its accounts, its questions, the follower of the wallet index
    Progress     pure: the lines of the first build
    Delete       input/output: the deletion of a wallet index and of its node's data folder
app/           the program: its options, its terminal, its exit code
  Main           the settings of a run from the options and the home folder, the run, its exit code (`exitCodeOf`: 78 for an index that must be built again, else 1)
  Lines          the lines that it says, warns, logs and asks, each written within a second or given up
cbits/         the C files, `haskoin_indexer_*.c`: sha256, crc32c, scan (the scanner), json (the JSON of transactions), route (the router), spend (the join), ids, gzip (the encoder of the answers), mark, match, seen, walk, lookup, cold (the wait for the drive), segwit, bytes_hex, memory, open_file, signal, spawn (the start of the node)
bench/         tools of the developers: the scans, the steps of the build and the answers, measured
  standard.py    the standard benchmark, which compares two builds ("The standard benchmark" of tests.md)
vendor/        packages with a fix that no release has yet, linked by stack.yaml: recv
```

The machinery of the files that knows nothing of Bitcoin is in the library
sediment (github.com/jprupp/sediment): the sort of records by a key and
its kernel in C, the sorted files and their table of first keys, records
of one size in one string of bytes, numbers of variable length, a file
written safely, reads from the page cache first, the bucket files, the
tasks that share a budget of memory, the fold and the join of sorted
files. Its modules are named `Sediment.*`.

Pure code and input/output are apart. The formats, the block summary, the
tip layer, the mempool layer and the join of the layers are pure functions.
Input/output is in thin modules: read a range of a file, write a file from
start to end, listen to the node.

## The kernels in C

Haskell is the language of the indexer. Seven small parts of the first build
do almost all of its processor work, and they are written in C (the sort of
steps 4 and 5 is in sediment). I call them
kernels. Cabal and Stack compile C files of a package with no other tool, as
haskoin-store does for its own.

- **SHA-256.** The `crypton` library that haskoin-core uses has no code for
  the SHA instructions of the processor. I checked its compiled code. The
  kernel asks the processor once, at run time, whether it has them, and
  uses plain C when it has not. A hash of a message of one block, such as
  an output script, takes about 33 ns on the development machine, of which
  14 ns are the instructions of the compression. The header of the kernel
  says what was tried to make it shorter, and why it was not kept.
  A caller with many messages, as the scanner is, gives them to a *pair*,
  which keeps two of them running at once, of any lengths: the rounds of
  one message wait for each other, and the processor runs those of the
  other meanwhile. The scanner hashes the ids, the address keys, the merkle
  tree and the undo checksums so. The scan with records of 60 recent block
  files of mainnet, in memory (2026-12-25, middle of 4 runs each, before
  and after): 11.3 and 9.3 seconds on 1 performance core, 3.2 and 2.6 on 4,
  1.85 and 1.6 on 8, and 3.0 and 2.7 on 4 efficiency cores, with the same
  memory. A processor without the SHA instructions runs one message after
  the other, as before.
- **CRC-32C.** The check of each group of undo entries ("The settled
  files"). As for SHA-256, the kernel asks the processor once whether it
  has the instruction of SSE 4.2 for it, compiled with an attribute of
  the function and not with an option of the compiler, and uses a table
  in plain C when it has not. The scanner of step 2 calls it, and a
  question calls it through a binding of its own.
- **The scanner of step 2.** It takes one block file and its undo file in
  memory, and fills arrays with the records of step 2: the place, the start
  of the id and the whole id of each transaction, the spend records, the
  funding and history records with their address keys, the totals of each
  block with its fees, and the place and the CRC of each group of undo
  entries. It reads the format as Bitcoin Core does, and refuses what
  Bitcoin Core refuses. It checks the undo record against its block: the
  checksum, the count of the transactions and of the inputs of each, the
  heights and the amounts. It computes the merkle root of each block from
  the ids, and a block with a root that is not the one of its header leaves
  no record. A second scan of the same code computes the ids only (1.6 GB a
  second for one thread: the 787 GB of mainnet, 978,161 blocks, took 8
  minutes of one core, and every merkle root was the one of its header),
  and a
  third scans one transaction alone, for a raw transaction asked by its id
  ("Against haskoin-store"). The scan with records agrees with the Haskell
  reference on 147,981 blocks of 48 files of mainnet, from 2009 to 2026,
  and one thread scans about 1 GB a second.
- **The router of step 2.** It copies each record of an array to the
  buffer of its bucket: by the first bits of the address key, in ranges of
  the same width, or by a table from the height to its range. It stops when
  a buffer is full, and its caller writes that buffer and calls again. It
  was added when the scan showed 11 billion records to route.
- **The sort of steps 4 and 5** (in sediment). It sorts an array of fixed-size records in
  place, by a key that is a range of bytes of each record, compared as
  unsigned bytes. So a number in a key is written with its most significant
  byte first. It is a radix sort from the first byte of the key, and needs
  no memory but its array. On one core it sorts 29 to 42 million records a
  second, 5 to 9 times as many as `qsort` of the C library: about 5 minutes
  of one core for steps 4 and 5 together. A version with a second buffer
  was at most 1.3 times as fast for twice the memory, and was rejected.
  The pass that moves the records asks the processor to fetch the next
  places of each group ahead, and each record size of the build has a copy
  of the sort of its own. On the four largest buckets of step 4 of
  mainnet, 16 to 18 million records each, 4 at once on 4 cores (2026-12-02),
  the funding records sort 4 to 7% faster and the history records 9 to 13%
  faster than before, with the same bytes.

- **The join of step 3.** It puts the transactions of a range of heights
  in a table by the first 8 bytes of their id, then writes the spender of
  each spend record at the place of its output, 16 records at a time so
  that the processor fetches their memory together. It refuses each record
  that does not fit the chain. Written in Haskell, the join took three
  quarters of the time of the threads, and step 3 took 99 seconds inside 4
  cores on mainnet, against 59 with the kernel.

- **The ids of step 5.** Two loops: one counts the starts of ids of each
  bucket, the other writes the record of each start, with its transaction
  number, at its place in the array of its bucket. On one core the first
  counts 1.5 to 2.1 billion starts a second, and the second makes 360 to
  660 million records a second.

- **The mark of step 4.** It sets the top bit of the amount of each
  funding record of a bucket whose output has its bit of step 3 set. It
  knows the first transaction number and the first output number of each
  block, and no format of the index.

Five kernels work for the questions, not for the first build:

- **The JSON of transactions.** The answers of `/transactions` and
  `/transactions/block/HASH` write the confirmed transactions from the
  bytes of the node's files ("A transaction written from the bytes of
  the node", in [Through HTTP](http.md)). It is the only kernel of the
  answers that writes text. It walks a transaction with the functions of
  the scanner (`haskoin_indexer_parse.h`, a header of the two C files
  only), so that the format has one reader in C. An eighth of the
  processor time of a wallet's sync went to the text of the addresses. So
  it takes six groups of five bits at a time into the checksum of a SegWit
  address (`haskoin_indexer_bech32.h`), where BIP 173 takes one, and writes
  such an address in 41 to 62 ns in place of 101 to 150.
- **The lookup of a key.** It finds an address, or the start of an id, in
  a sorted file of the index, in one call: it searches the table of first
  keys, reads the page into its stack and gives the few numbers that the
  question wants. In Haskell a lookup allocated 4 kB, under the lock of
  the storage of the runtime, and walked about 39 records. The keys are
  hashes, evenly spread, so the search guesses the place of a key from its
  value, and goes by halves only when 8 guesses did not find it: 0.27 µs
  instead of 0.87 on a table of 12 million keys, the size of the one of
  the addresses of mainnet, made at random, and 0.07 instead of 0.23 to
  0.46 on one of a million. The kernel answers only when the page is in
  memory and all is well. Else the path in Haskell runs: it waits for the
  drive, and names each defect.
- **The fetch of a transaction.** It takes the id of a settled transaction
  to its raw bytes or to its JSON in the buffer of the answer, in two
  calls, when all that it reads is in memory ("A transaction read by the
  kernel", in [The cost of each question](cost-of-questions.md)). It is
  made of the other kernels: the lookup, the scan of one transaction, the
  CRC-32C and the JSON. What it leaves goes to the path in Haskell.
- **The reader of SegWit addresses.** It reads the witness program of an
  address in one pass over its text, in the form that haskoin-core writes.
  haskoin-core reads any other text.
- **Bytes in hex.** It writes the raw transactions and the witnesses of an
  answer in one call a buffer: 0.06 to 0.16 ns a byte.

Four rules keep the C small and safe:

1. **One call does a lot of work.** Haskell calls a kernel once for a file
   or a bucket, never once for a transaction. The cost of a call then does
   not count, and the data stays in memory that the garbage collector does
   not manage. An answer is the exception: a transaction asked by its id
   has a call of its own, `unsafe` when it writes 128 kB at most.
2. **A kernel knows no format of the index.** It reads the node's formats
   and writes plain fixed-size records. Haskell alone reads and writes the
   settled files, so each format has one implementation. The lookup and the
   fetch are the exceptions: the first reads the start of an address
   record, the second the records of the flat files, whose layouts are in
   one small header (`haskoin_indexer_files.h`). A test compares each with
   the Haskell on every address and every transaction of the regtest chains
   of both nodes.
3. **A kernel does no input or output and keeps no state.** It works on the
   buffers it is given. Haskell opens the files, runs the threads and
   decides the order of the work. The lookup and the fetch are the
   exceptions here too: they read small parts of files that Haskell opened,
   with a function that they are given, and never wait for a drive.
4. **Haskell says what each kernel must do.** A slow, pure Haskell function
   does the same work with the decoder of haskoin-core. A test compares both
   on the same blocks, and the C is also run under the address and
   undefined-behaviour checkers of the compiler.

The kernels read only the files of the user's own node and of the index.
The code that reads requests from the network is Haskell, except for the
text of a SegWit address: that kernel reads at most 90 characters, and its
check changes and cuts them under the sanitizers.

Wallet mode has two kernels of its own, described with it: the coder of
the seen set ("The seen set") and the match of a block against the keys
of the wallet ("The tip layer", "The match of a block"). They keep the
four rules; the reference of the match is the pass of the tip layer in
Haskell, which a property compares with it on the blocks of both regtest
fixtures and on blocks made in the test.

One more C file is no kernel: `sediment_room.c`, in the library sediment,
asks the system the room on a drive (`statvfs`), which the `unix` package
has no binding for. The join of base and recent asks
it before it writes a second copy of the base files ("Following the
chain", "A join of base and recent"). Nor is `haskoin_indexer_spawn.c`,
the start of the node, which must run between a fork and an exec, and
confines the node there ("The node that the indexer runs", "The start,
in C", "The confinement"). Its check under the sanitizers runs real
children. Nor is `haskoin_indexer_signal.c`, which asks the system the
action of a signal (`sigaction`), so that a run for a program that
embeds the indexer puts GHC's handler of SIGINT back as the runtime
installed it ("The program in wallet mode"). Nor is
`haskoin_indexer_open_file.c`, which asks the system the size of an open
file of the node and whether a name still names it (`fstat`), at each read
of one by a reader in Haskell: the `unix` package gives both at more than
twice the cost.

The encoding of the address records in step 4 is Haskell, as rule 2 asks.
It was measured: 13 to 18% of the time of the threads of step 4, once it
allocated nothing for a record. A loop moves to C only when a measurement
shows that it limits the build.
