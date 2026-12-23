# Decisions

Each numbered item is a decision of the maintainer, decided or open. The code
cites them by number. An open one starts with "Open."

1. **The interface. Made on 2026-11-30: the one of haskoin-store.** The
   same routes, parameters, JSON, errors and status codes as haskoin-store,
   for the 11 routes above, so that `hw` needs no change.
   `Haskoin.Indexer.Web.Routes` follows the router of haskoin-store step
   by step. The large answers are written by `Haskoin.Indexer.Web.Json`
   in the bytes of the encoders of haskoin-store-data, which a property
   of the tests compares on generated values of every network ("Through
   HTTP"); the small ones use those encoders. The alternative was a new
   binary interface, which is faster to encode but needs a second client
   in `hw`.

   The library once kept haskoin-store-data for the records of the
   answers, the parsing of the parameters, the errors with their messages
   and the report of `/health`. Without it the program would have built 39
   packages fewer (146 instead of 185), but the indexer would have kept its
   own copy of parts whose bytes must stay those of haskoin-store, for no
   gain of speed. Since 2026-12-12 the question is closed: haskoin-core
   4.0.0 holds these parts itself (`Haskoin.Store.Data`,
   `Haskoin.Store.WebCommon`), and the package haskoin-store-data is gone.
   The indexer takes them from haskoin-core, with the report of `/health`
   in the format of Haskoin Store 3.
2. **The dependency on the node's undo files. Made on 2026-12-01: Bitcoin
   Core 32.1, and a warning for any other node.** The undo files make the
   first build parallel. Their format, and those of the block files and
   `xor.dat`, are internal to Bitcoin Core and can change with a release.
   The indexer is checked against Bitcoin Core 32.1 only: the readers are
   tested on files that 32.1.0 wrote, and the trial on testnet4 ran on
   32.1.0. The README guarantees that release and no other. Two versions
   are the same release when their major and minor numbers are: 32.1.0 and
   32.1.1 are 32.1. The indexer asks the node its version
   (`getnetworkinfo`) at its start and every 10 seconds while it serves,
   and writes one line when the node is another release or another client
   than Bitcoin Core, once for each version that the node gives
   (`Haskoin.Indexer.Node.Version`). It goes on: another release may keep
   the formats, and the checksum of each undo record and the checks of the
   readers would stop it on most changes. A refusal would stop a user who
   upgrades the node before the indexer is checked against the new
   release. To support a new release: run the checks of
   `test/data/regtest/README.md` on a node of that release, then change
   the checked release of `bitcoinCore` in `Haskoin.Indexer.Networks` and
   the README and `docs/own-node.md` together, with the archives of the
   release and their SHA-256 in `Haskoin.Indexer.Managed.Release`, which
   the indexer downloads. Bitcoin Cash Node is checked against 29.2 in the
   same way (`test/data/bch-regtest/README.md`, `bitcoinCashNode`), and a
   node of the other chain is refused (edge cases 24 and 26). The
   alternative to the undo files, all unspent outputs in memory, works with
   any node but reads the blocks one after the other: hours, not minutes.
3. **Bitcoin Cash Node reads like Core's.** Bitcoin Cash Node writes the block and undo files of
   Bitcoin Core, with no `xor.dat`: the readers read them with no
   unmasking, and compare each record with the magic bytes of the files
   of the network (`Haskoin.Indexer.Networks`), which are not those of
   its messages. Its undo data keeps a coin with a token, and a P2SH32
   script, whole (`test/data/bch-regtest/README.md`). The scanner gives an
   output with a token the address of its locking script (edge case 11).
   The node has no `sequence` channel: the indexer follows its mempool by
   its hints and by comparisons with the whole mempool of the node
   ("Following a node of Bitcoin Cash").

   Measured on a mainnet node of Bitcoin Cash Node 29.2.0 at height
   980,542: every undo record of the main chain decodes (1,031,323,344
   spent outputs, 11,546,207 of them with a token), and the scan with the
   kernels reads the 218 GB of blocks and the 30 GB of undo data in 43 s,
   5.0 GB/s. The first build at height 980,550 (2026-12-06, 24 cores, a
   budget of 34 GB, a trimmed drive) took 137 s: the map 4.1, step 2 87,
   step 3 20, step 5 4.3 and step 4 20. It held 13.3 GB at most, in step
   2. The index is 41.0 GB, for 418,487,947 transactions, 1,156,696,240
   outputs and 368,626,339 address keys. Its unspent outputs are those of
   `gettxoutsetinfo` at that block, 58,784,019 outputs for
   20,126,444.32740003 coins (`bench/check/totals_check.c --cash`), of
   which 908,523 hold tokens. The unspent outputs of 267 addresses paid in
   its last 60 blocks are those of `scantxoutset`, tokens included, and
   300 of their transactions in full are those of `getrawtransaction`.
4. **Answers that differ from haskoin-store.** Step 3 found these, in
   `Haskoin.Indexer.Answers`:
   - The indexer returns only blocks of the main chain at a height.
     haskoin-store also returns the blocks of other branches that it saw.
     `hw` keeps only the main chain.
   - It never returns a deleted transaction. `hw` treats a missing
     transaction as a dead one. haskoin-store keeps a transaction that
     left the mempool without a block, marked deleted; the indexer forgets
     it.
   - The two pairs of coinbases with the same id (edge case 6): an id
     gives the later one, as in haskoin-store. haskoin-store also moves
     the earlier one to the later block, so the transactions of the
     earlier block give the later transaction there. The indexer gives
     each in its own block. `hw` asks the transactions of its own
     addresses, and these four pay to a public key, which has no address.

   **The comparison with Haskoin Store 3.** The trial `store-compare`
   (`bench/trials`, in Haskell, since 2026-12-13) makes a regtest chain of
   each network (every kind of output, a busy address, large
   transactions, times that go back, a reorganisation that leaves a stale
   block, tokens and one-minute blocks on Bitcoin Cash) and follows it
   with both servers. By default the store is the one of the flake of
   haskoin-store at its release 3.0.0 (commit 07e974cb, the tag `v3.0.0`),
   on haskoin-core 4.0.0; the indexer links haskoin-core 5. The result
   below was of its code of 2026-12-12. The trial asks every route, method and
   error, forms, a grid of limits, offsets and starts on four addresses
   spread evenly over the sorted ones, compression with each coding, more
   than 5,000 items, the subsidy of every block across the switch to
   one-minute blocks, and
   `/health` check by check. It then makes unconfirmed transactions in
   stages (a chain, a replacement by fee, a confirmation, a conflict in a
   block, a return to the mempool by a reorganisation; on Bitcoin Cash,
   with tokens) and asks the same of both, with `POST /transactions` too.
   The result of 2026-12-12, with the final code (commit 4764d31), and
   the same on Haskoin Store 2 before it:
   - On Bitcoin, at block 287: 56,189 requests, 56,016 answers the same
     bytes, with the same status, type and headers, 173 differences, all
     with a known cause. The mempool stages: 5,274 requests, 3
     differences, all of `/health`.
   - On Bitcoin Cash, at block 280 once the cases are folded: 58,200
     requests, 1,162 differences. The five stages: 8,274 requests, 402
     differences.
   - `hw` of haskoin-wallet master (89db82f0) passed the whole trial
     against Haskoin Store 3 and the indexer, with wallet mode too: 50
     checks on Bitcoin, 55 on Bitcoin Cash. A throwaway wallet synced,
     received a payment unconfirmed then confirmed, sent one through the
     indexer, followed a reorganisation, and on Bitcoin Cash named, locked
     and refused to spend a coin with tokens. It gave the same balance,
     transactions and coins as on haskoin-store. On mainnet, the wallet of
     the public test mnemonic of BIP 39 synced at block 978,231 from the
     indexer inside 4 cores and 8 GB (413 transactions on 89 addresses, in
     0.9 s with the start of its container). On testnet4 a wallet synced,
     published two payments, the second on the unconfirmed change of the
     first, and sent every coin back ("The trial on testnet4").
   - Run twice on 2026-12-15 against haskoin-store cc09fef (indexer
     a3eb679): the chain had 133 differences on Bitcoin (56,189 and
     56,181 requests) and 987 on Bitcoin Cash (58,200), all with a known
     cause, once the form bound of the store (below) joined the cause of
     more than 5,000 items. The mempool stages gave 3 differences on
     Bitcoin, and 402 then 446 on Bitcoin Cash: the 44 more were the
     second of a transaction given back by a reorganisation (below).
   - Run on 2026-12-19 against the release 3.0.0 of haskoin-store, with
     the indexer built on haskoin-core 4.0.0 and `nightly-2026-12-18`: the
     chain had 128 differences on Bitcoin (56,189 requests) and 987 on
     Bitcoin Cash (58,200), and the mempool stages 3 and 402, all with a
     known cause. `hw` passed its 116 checks on Bitcoin and its 79 on
     Bitcoin Cash. One difference was new, on Bitcoin Cash: after
     `invalidateblock` took back 37 blocks, `/health` of the indexer
     failed, 35 blocks below a best header that the node no longer had.
     The indexer asks its node for that height every 10 seconds, and the
     request came before the next time. The indexer now asks again when
     blocks leave the chain, before it serves the new best block: a
     second run on Bitcoin Cash, with that change, had no new difference.

   The causes of the differences. The trial counts each apart, and
   `Trial.Known` holds them. Three causes of the result above are gone
   from the code of haskoin-store at cc09fef, and the trial no longer
   counts them: a height of 2^32 or more, which the store read as block
   0 and which now names no block in both (`blocksAtHeight` of its
   `Web.State`); `OPTIONS` (39 answers), which the store answered with
   204 and named in `Allow`, and now answers as any method that a path
   does not take, as the indexer does; and `held` above `known` in the
   check of the mempool of `/health`, which its mirror now counts as a
   part of `known` (`counts` of its `Mirror`). An offset of 2^32 or more
   was refused alike in both already.
   - **A block of another branch** (93 answers on Bitcoin, 1,087 on
     Bitcoin Cash), the first item above. `/block/heights` also gives the
     stale block at its height. `/transactions/block/HASH` of a stale
     block is `[]` in haskoin-store and 404 in the indexer. A list that
     starts at the hash of a stale block starts at its height in
     haskoin-store, and at its newest item in the indexer, as for any hash
     it does not know.
   - **The page of the reference of the API**, `GET /` (1 answer). The
     indexer serves only the routes that `hw` asks: the other routes of
     haskoin-store are 404.
   - **`/health`** (6 answers): the version, the time, the ages, the
     database and Redis of haskoin-store, the sources of a whole mempool,
     the warnings. The status, the checks and their limits are the same.
     In the format of Haskoin Store 3, the indexer has no check of a
     database, a fleet or prices, and differs in the cases that "The
     mempool and the node" lists under "Health".
   - **Compression for the loopback** (20 answers): the store compresses
     for every client that asks, the indexer never for the loopback
     ("Compression as Haskoin Store 3, since 2026-12-12"). Both answer
     zstd, gzip or plain with the same bytes once decoded.
   - **More than 5,000 items** (5 answers): see the bounds below.
   - **The second that a transaction entered the mempool.** The indexer
     gives the node's time (`getmempoolentry`); Haskoin Store 3 does the
     same, except that it may keep the second of the first entry for a
     transaction that a reorganisation gave back, against its own rule
     (`docs/mempool-mirror.md`, "The time of a transaction of the pool";
     44 answers in one run, none in the final one, by the order in which
     the store hears the node). Haskoin Store 2 gave its own clock.
   - **A transaction that left the node's mempool with no message** (395
     answers on Bitcoin Cash): the node evicted it from its full mempool,
     or let it expire. haskoin-store keeps it unconfirmed, and the indexer
     forgets it ("Following a node of Bitcoin Cash"). The trial also
     checks that the indexer gives the unspent outputs and balances of the
     node's `scantxoutset` for the addresses concerned.
   - **A transaction that haskoin-store refuses before the node does**:
     both answer 400, haskoin-store with the words of its own checks, the
     indexer with the node's reason, `A node refused the transaction:
     REASON`. The indexer does not check a transaction itself: the node
     does, and says why.

   **`POST /transactions`**, read against the code of Haskoin Store 3
   (`Web/Publish.hs` and `Web/ToNode.hs`, commit a79e7343), not run. Both
   answer 200 with `{"txid":ID}` for a transaction that a block holds; 202
   with `A full node took the transaction.` for one that the node takes or
   has in its mempool; 400 with `A node refused the transaction: REASON`;
   400 `Failed to parse request body`; 413 for a body that is too long;
   500 when the node cannot be asked. hw reads 200 and 202 alike. Three
   cases differ on purpose:
   - **A Bitcoin Cash Node past its date of expiry** (error −100): 400
     `A node refused the transaction: RPC is disabled…` in haskoin-store,
     500 in the indexer. The node judged nothing, and hw then says that
     the server could not hand the transaction to a node, which is true.
   - **The words "already"**: haskoin-store reads the node's words alone,
     a success for any message with "already", the indexer the code of
     the error. Both answer the same for every message that the two nodes
     give today; a later refusal that says "already" would be a success in
     haskoin-store.
   - **`txn-already-known`** (−26): 202 in haskoin-store, 200 in the
     indexer. The reason says that the outputs of the transaction are in
     the coins of the chain. Neither node gives it through
     `sendrawtransaction` today.

   One case differs because it is not written yet: **`protect=true`**,
   with `exempt`, of haskoin-store 3.0.0 (its `docs/publishing.md`,
   "Refusing key exposure, when asked"). The store then refuses, before
   the node sees it, a transaction that would make or leave a coin on an
   address whose key is shown, with 400 `key-exposure`, and marks an
   answer that it checked with `"checked": true`. The indexer takes no
   parameter on this route and answers 400 `Unknown parameter: protect`:
   it publishes nothing, where an ignored parameter would publish
   without the check. hw does not send `protect` (2026-12-19), and the
   comparison does not ask it.

   In wallet mode, a confirmed transaction that the wallet does not keep,
   and whose outputs are all spent, gets 400 with the node's reason (−25,
   `Missing inputs` or `bad-txns-inputs-missingorspent`), where
   haskoin-store, which has every block, answers 200: the wallet index
   cannot tell it from a transaction that no block holds.

   What the comparison does not ask differs by design:
   - A request names at most 200,000 addresses or heights, and 5,000 ids
     of transactions or heights of full blocks; more is refused with 400.
     Haskoin Store 3 refuses more than 5,000 of any, in the same words
     (`addresses exceeded: 5001 > 5000`, the indexer with its own
     bound). A form is read up to 80 bytes for each item that it may
     name, 16 MB; more is refused with 413. Haskoin Store 3 reads a form
     up to 1,284,096 bytes, two lists of its 5,000 items at 128 bytes an
     item and 4,096 spare (`maxFormBytes` of its `Web.State`, since
     cc09fef), and refuses a longer one with 413 `request-too-large`
     before it counts the items: a form of 200,001 addresses gets 413
     there, and 400 `addresses exceeded: 200001 > 200000` in the indexer.
   - The errors of Haskoin Store 3, its bytes: the store's own record of
     its refusals, on the routes that the indexer serves, is asked of the
     indexer by `Haskoin.Indexer.Web.StoreWireSpec` (448 requests, of
     Bitcoin Core and of Bitcoin Cash Node).
   - Haskoin Store 3 admits a request (429 when it is full) before it
     parses the parameters; the indexer refuses a wrong request with 400
     before it takes a turn, so that it does not wait for one.
   - No headers for the pages of other sites. Compression only for a
     client of another machine, with the rules and the bytes of
     haskoin-store; a client on the loopback gets every answer plain.

   Defects of the indexer that the comparison found, now fixed:
   `POST /transactions` was read as a list of ids; an unknown parameter of
   `/block/heights` did not name `heights`, where Haskoin Store 3 names
   only the parameters that the route does not take (the indexer too since
   2026-12-12); and after a reorganisation `/health` gave a best header 2
   below its best block, the node's header of 10 s before.
5. **A reorganisation deeper than 100 blocks rebuilds the index.** The
   alternative is code that takes blocks out of the settled files. I would
   not write it for a case that costs 30 minutes and has never happened on
   mainnet. The follower refuses such a chain with `DeepReorganisation`.
   A node that is only behind, at a block of the index's own chain, is no
   such chain, however far below it is (edge case 29).
   The program then stops with a message that says to build the index
   again, and does not delete the index by itself. On Bitcoin Cash, from
   the switch to one-minute blocks of May 2027, 100 blocks are 100
   minutes of work, not 17 hours, and the upgrade makes a block final
   at 100 blocks and 120 minutes of age (CHIP-2025-03, "Block
   Finalization"). **Decided on 2026-12-12: the depth stays 100
   blocks.**
6. **The command and its options. Made on 2026-11-30: a few conventional
   ones, which can change later.** One program, `haskoin-indexer`, with
   `--net`, `--node`, `--dir`, `--temp`, `--host`, `--port`,
   `--build-memory`, `--build-cores`, `--cores`, `--node-rpc`,
   `--block-timeout` and `--tx-timeout`; `docs/options.md` lists them with
   their defaults. The node needs `zmqpubsequence` in its `bitcoin.conf`,
   and the indexer reads its cookie file: no option names the channel,
   which the node gives by RPC. The first start builds the index and says
   how far it is; each start then opens it, and follows the node. SIGINT
   and SIGTERM stop it. **Changed on 2026-12-04**: `--node` has no default
   any more, and names a node that the user runs; without it the indexer
   runs its own node (decision 9), with `--node-data` for its folder and
   `--bitcoind` for its program. `--node-rpc` goes with `--node` only.
7. **The channels to the node. Made on 2026-11-30: a copy.** haskoin-store
   has a ZeroMQ subscriber and an RPC client (`NodeZmq.hs`,
   `NodeRpc.hs`). The indexer copies what it needs, in `Node.Zmq` and
   `Node.Rpc`: about 250 and 370 lines. A small library shared by both
   would tie the releases of the two packages, for code that changes only
   with the protocols of ZeroMQ and of Bitcoin Core.
8. **The cores of the runtime and the questions at once.** A question
   runs its reads 32 at a time, and nothing bounds the reads of all
   questions together ("The cost of each question"). So the server must
   bound the questions that it answers at once, and choose the cores of
   the runtime: a block of 5,000 transactions took 30 to 50 ms with 4
   cores and up to 180 ms with 24. haskoin-store also bounds each list
   (`WebLimits`), and the answers give all for a limit of 0, as the
   library of haskoin-store does, so the routes must apply the same
   bounds. **Made on 2026-11-30: reasonable limits, which can change
   later.** `defaultLimits` of `Haskoin.Indexer.Web.Limits` holds them:
   - 4 cores by default; `--cores` gives more, never more than the
     machine has.
   - 100 questions at once. A question keeps its turn until its answer
     is encoded; one that finds no turn within a second gets 429, as
     from a full haskoin-store.
   - The defaults of haskoin-store 2.0.0, as its `--help` gives them:
     200,000 items, 5,000 full transactions, an offset of 50,000 at most,
     and 100 items when no limit is given.

   In a scope of 4 cores and 8 GB, 100 requests at once for the
   transactions of a block of 6,083 took 3.5 s each, and 200 at once
   gave 129 answers in 5.7 s and 71 refusals after 1.4 s. The server
   then held 4.6 GB, and still held it after minutes without a request;
   the next questions brought it down to 1.4 GB ("Through HTTP"). A
   smaller count of questions at once would bound that memory, at the
   price of more refusals.
9. **The node. Made on 2026-12-04: the indexer runs it by default.**
   Without `--node`, the indexer runs a `bitcoind` of its own, in the
   folder `node` of its index, with no connection from outside, and
   stops it when it stops. It takes the `bitcoind` of the machine, or
   asks, downloads Bitcoin Core 32.1, or Bitcoin Cash Node 29.2.0 on
   Bitcoin Cash (since 2026-12-07), and checks the SHA-256 that its
   source holds; `docs/node-downloads.md` gives the steps to check that
   hash against the signatures of the release. When a node of the network
   has its files in `~/.bitcoin`, or the `PATH` has a `bitcoind`, and no
   option chose, it asks before it starts a second one. `--node DIR` keeps
   the way of before: a node that the user runs. "The node that the
   indexer runs" gives the design, what was rejected, and what was tried.
10. **The confinement of the node. Made on 2026-12-08: Landlock and a
    filter of Unix sockets, applied by the indexer.** No container. The
    indexer confines every node that it starts, in both modes, the
    starts of the watch too; on a kernel without Landlock, the node
    starts as before, with a line ("The confinement"). Open. Three
    points are proposed, not decided:
    - A system that has Landlock and refuses a later step stops the
      start, with the step and `--node`. The alternative: start
      unconfined with the warning of a system without Landlock, which
      never stops a user, but lets a defect of the rule pass unseen.
    - The lines: one on the standard output for a confined node, with
      the ABI, and a warning on the standard error for one that is not.
      The alternative: a line only when the node is not confined.
    - No option to turn the confinement off. The alternative: an option
      for a user whose `bitcoin.conf` needs a file or a Unix socket
      outside the folder, who can also run the node and give `--node`.
11. **A new first sync beside the index. Made on 2026-12-10: not
    built.** A new first sync of wallet mode runs in the folder of the
    index, with its one node, and the index does not answer until it
    ends. The indexer never runs a second node. A sync in the background
    would keep the answers of every account during a rare sync, at the
    lasting cost of a second node to pilot, two indexes on the drive,
    and a switch with a recovery at each point ("A new first sync in
    place", "Rejected"). A user who needs answers during the sync runs a
    second indexer by hand (`docs/wallet-mode.md`, "Answers during a new
    first sync").
