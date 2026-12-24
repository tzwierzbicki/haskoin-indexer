# Edge cases the design handles

1. Blocks are not in chain order in the files, and the files hold blocks
   that are not in the main chain. Step 1 finds the place of every block of
   the main chain. The others are skipped.
2. Block files are XOR-masked since Bitcoin Core 28. A node without
   `xor.dat` has a key of zeros: Bitcoin Core before 28, and Bitcoin Cash
   Node. A key of zeros masks nothing, and the readers do not pass over
   the bytes (on testnet4 the pass was 1.83 s of the 7.9 s of processor
   time of a scan, summed over 24 workers).
3. The node reserves space ahead in its files, so a file can end with zero
   bytes. The node does not mask them: once the file is unmasked, they read
   as the key repeated, not as zeros. The reader stops at the first record
   that does not start with the magic bytes of the network's files or does
   not fit in the file. A file that the node has left for the next one ends
   exactly at its last record. A record that passes the end of its file is
   refused, and bytes that are neither a record nor reserved space are
   reported. The magic bytes of the files are not always those of the
   network's messages, which haskoin-core keeps: Bitcoin Cash Node writes
   those of Bitcoin in its files, `f9beb4d9` on mainnet, where its messages
   start with `e3e1f3e8` (`Haskoin.Indexer.Networks`).
4. An undo file holds its records in the order in which the node first
   connected the blocks. This is not the order of the block file. It holds
   the records of blocks that left the main chain, and no record for a block
   that was never connected. A record does not name its block. The pairing
   has two rules, and neither needs to know the main chain:
   - When all the blocks of a block file are on one chain, the records of
     its undo file belong to its lowest blocks, in height order, because the
     node connects a block only after the block before it. No undo data is
     read. Every file of a mainnet node that was synced once is paired this
     way.
   - Any other undo file is read whole. A record belongs to the block whose
     parent makes its checksum right and whose count of transactions fits.

   Whoever reads an undo record checks its checksum. If it fails in a file
   that was paired by order, the file is paired again by the second rule.
   The checksum cannot tell apart two blocks of one file with the same
   parent and the same count of transactions. When their records are the
   same bytes, either record is correct for both. When they are not, the
   map lists the blocks as a doubt with each record they can have. Step 2
   of the first build settles it: it tries every record of the doubt on the
   block, and the scanner refuses a record that has not one output for each
   input. When the scanner accepts several records that differ, the chain
   decides: the block at the height that the undo data names must hold that
   output, with that amount and that script. A doubt that no record
   settles stops the build. Step 2 writes the record that it chose for each
   such block to a file, so that `blocks.dat` names the right undo data.
   Such a doubt needs two rival blocks with the same count of transactions
   in one file, so it is rare.
5. The first block has no undo record. A coinbase has no entry in the undo
   record of its block.
6. Two coinbase transactions of 2010 have the same id as two earlier ones.
   The `txids` file returns the later one, as the node does. The spend
   records carry the height, so they name the right one. None of the four
   outputs is spent. The node counts the later output of each pair only:
   the earlier one was replaced in its set of unspent outputs. Step 3
   leaves the bit of the earlier ones as unspent. Step 4 does not count
   them, and needs no constant of mainnet for that: step 5 notes the
   transactions that share the first 8 bytes of their id, step 4 reads
   their whole ids in the node's files, and the outputs of the earlier
   transaction of a pair with the same id are not unspent. On mainnet the
   two outputs pay to a public key, which has no address, so the address
   file is the same with or without this rule. The table of ids has the
   same 32 bytes at the two numbers of a pair, so the blocks of the four
   coinbases, with every id and with their transactions, and the two ids
   in full, give the same bytes as when each id was hashed from the
   block file (checked on mainnet, 2026-12-04).
7. Two transactions can share the first 8 bytes of their id. A lookup reads
   the transaction and compares the full id. In step 3, the height tells
   them apart. When it does not, because both are in one block, the step
   reads that block and the block of the spender in the node's files and
   compares the full ids with the one that the input of the record names.
   Mainnet has no such pair up to height 978,169.
8. An input can spend an output of its own block: of a transaction before
   it, and on Bitcoin Cash also of one after it. Since November 2018
   (height 556,767) a block of Bitcoin Cash has its transactions after the
   coinbase in the order of their ids, and the node adds all the outputs
   of a block before it spends any. The undo data covers the first build,
   whose step 3 looks at every transaction of the block. At the tip, the
   lookup also searches the blocks in progress, each of their
   transactions but the spender: a transaction cannot spend its own
   outputs, since its id is a hash of its inputs. One rule serves both
   chains. On Bitcoin, a transaction after the spender is found only when
   it shares the first 8 bytes of its id with the one that is spent, and
   the whole ids tell them apart (edge case 7). The regtest chain of
   Bitcoin Cash Node has 281 such spends, in blocks 117 to 119: the first
   build, the tip layer, a fold and a join of these blocks give the
   answers that the node's description of the chain gives
   (`IdOrderSpec`).
9. An address that appears several times in one transaction has that
   transaction once in its history, and each output in its unspent outputs.
10. The undo files store the three oldest kinds of script in a short form:
    pay to public key hash, pay to script hash and pay to a public key. For
    an uncompressed public key they keep x and the parity of y only, so the
    full script needs a square root modulo the prime of the curve. The full
    script is computed again when a transaction is served.
11. On Bitcoin Cash, the script field of an output can start with a token
    prefix: the byte 0xef, a category of 32 bytes, a byte of flags, then a
    commitment, an amount of tokens, or both. The address key comes from
    the locking script after a valid prefix, as haskoin-core
    (`scriptToAddressBS`) and Bitcoin Cash Node do: an output with tokens
    has the address of its locking script. A field whose prefix is not
    valid, such as `ef00` or a commitment longer than the field, is a
    script like any other, with no address. The scanner kernel in C parses
    the prefix by the rules of haskoin-core (the header of
    `cbits/haskoin_indexer_scan.h`), only on the networks of Bitcoin Cash
    (`Haskoin.Indexer.Networks.hasTokens`): on Bitcoin the same bytes are
    a script with no address. The tests compare the kernel with
    haskoin-core on generated fields, valid and not, and on every block of
    the regtest node of Bitcoin Cash Node. The scanner sets bit 62 of the
    amount of the funding record of such an output, and of the spent
    output in the summary of a block of the tip layer ("The settled
    files"). `/address/unspent` gives the whole script field of an output,
    as haskoin-store does. For an output with no mark, that is the script
    of the address, with no read. For a marked output, `unspentParts` of
    `Haskoin.Indexer.Settled.Rows` reads its transaction from the
    node's block, one read for the outputs of one transaction, and checks
    that the field holds tokens and the script of the address. A page of
    200,000 outputs with no tokens reads no block. The JSON of an output
    with tokens has its `token` field, and the plain CashAddr of its
    locking script, as haskoin-core 4.0.0 writes them. A token-aware
    address (CashAddr of type 2 or 3) has no key, as in haskoin-store,
    which keys its tables by the address as asked: no transaction, no
    unspent output and a zero balance. A script hash of 32 bytes (P2SH32)
    may also be asked in Base58, the legacy form that Bitcoin Cash Node
    reads and writes. haskoin-core 4.0.0 reads it on the networks of
    Bitcoin Cash only, and the key of an address is that of its script, so
    both texts get the same answer, which names the address in CashAddr,
    as from haskoin-store (`WebSpec`).
12. A pruned node is refused at the start. A node that was reindexed has
    its blocks at other places, with the same hashes. The first build sees
    it by the digest of the places in the marker of step 2 ("The build as
    one run"), and builds everything again. An index that is complete is
    refused at its start, and left as it is: its open finds that the
    node's files no longer hold its last settled block at its place
    (`checkNode` of `Haskoin.Indexer.Settled.Index`), or the first walk of
    the follower finds it for another settled block
    (`Haskoin.Indexer.Follow.Watch`).
13. A block that the node announced can be incomplete in the files for a
    moment. The walk of a file reads only the start of a record, so it
    cannot see that. Whoever reads a block checks that its header has the
    hash that the map gives, and checks the checksum of its undo record.
    When a check fails, the indexer reads again after a short wait. The
    scan gives a second proof: the merkle root that it computes from the
    ids must be the one of the header in the map. It proves every byte of
    the block but the witnesses, which no id covers. The follower of the
    chain walks only records that end inside their file, and stops at
    bytes that are not yet a record, where its next walk starts. An undo
    record whose end is not written yet ends inside its file, in the room
    that the node reserved, and fits no block by its checksum: the
    follower keeps it, and tries it again at each call on the blocks that
    have no undo record (`addRecords` of `Follow.Watch`). A block
    whose scan fails ends the call with `BlockRefused`, the layers stay
    as they were, and the next call reads the block again.
15. Two rival blocks with one parent and one count of transactions in one
    block file can have undo records of the same bytes; the regtest chain
    of the tests has such a pair. Either record is then correct, but the
    first build names the record that the order of the file gives, and the
    follower names the same one ("Following the chain"), so that the
    flat files are the same byte for byte. When the records differ and
    the scan accepts both, the follower refuses the block, where the first
    build asks the chain (edge case 4).
16. Two blocks with the same work: without a best block that the node
    names, the follower takes the first in the files, as the map of the
    first build does. The node names its best block in step 5, which
    settles the tie as the node did.
14. Bitcoin Core before version 0.15 wrote undo records that give no height
    for most spent outputs, and the node never writes its undo files again.
    Step 3 of the first build needs the height. So the indexer refuses a
    node whose undo files still hold such records, and asks for a
    `-reindex` of the node. The scanner has a status of its own for a spent
    output with no height.
17. The node drops the messages of its `sequence` channel that a slow
    subscriber does not read, a thousand behind, and a connection can
    end. The counter of the messages shows a gap, and a new connection
    knows nothing of what came before, so the indexer reads the whole
    mempool again in both cases. The mempool changes while it is read:
    the list gives the sequence of the next change, and a message below it
    is in the list already. A transaction of the list that left the
    mempool before its request is left out, and its `R` or its block
    comes after ("The mempool and the node").
18. The drive has no room for a join of base and recent, which writes a
    second copy of the base files before it deletes the first: 67 GB on
    mainnet. The join asks the room first, and needs 1 GiB more than its
    files, so that the node, which stops below 50 MB, keeps room for its
    blocks. Without the room it writes nothing, the log says what it needs
    and what is free, and the index goes on with its recent files. The
    next fold, about a day later, tries again.
19. A follower that cannot open its index after a fold or a join keeps
    the index before, while the manifest on the drive names the new
    files. The next fold then starts from the manifest before. The files
    that the manifest on the drive names are never deleted, nor any file
    when that manifest cannot be read: the follower deletes only the
    sorted files that neither manifest names. Its next fold names the
    files that it keeps, and a crash at any point leaves a manifest whose
    files are all there.
20. The time of a block can be up to two hours ahead of the clock, and
    before the time of its parent. On testnet4 both are common: 33 of 300
    blocks had a time before their parent's, by up to 100 minutes, and
    the best block was 116 minutes ahead. The indexer orders the blocks
    by their height and never by their time, so it takes them as they
    come. `/health` then gives the best block the age 0, never a
    negative one, and counts it as new.
21. Another version of the indexer built the index, in another version
    of the format of its files. The first line of the manifest gives the
    version. The first build leaves such an index as it is, and the
    program stops with a reason that asks to build it again: it never
    builds over the user's files, nor answers from files that it reads
    wrongly. Until the first release, a change of format keeps the
    version; after it, each change of format changes it.
22. The node's undo files change under the index, by a reindex or a
    damaged drive, at a byte that a full transaction reads. The settled
    path reads only the group of its entry, which the checksum of the
    node does not cover: the CRC-32C of the group, which the first build
    took from proven bytes, refuses it. A changed byte of the undo data
    outside the groups that a question reads, such as the count of the
    entries or the checksum, is found by the questions that read the
    whole undo data: the transactions of a block, and the tip layer.
23. A file of the node is deleted or replaced while the indexer keeps it
    open for its reads ("The node's files kept open"): each reader in
    Haskell asks the count of its names, and a file with none is closed
    once no read uses it, and opened again by its name, as if it had never
    been kept. The kernel that answers the settled transactions in memory
    does not ask: until a sweep closes the file, after 23 seconds of reads
    at most on mainnet, it reads the old bytes, which give the right
    transaction, or fail its hash or checksum and are left to a reader
    that asks. The sweep closes in turn all such files. A
    file that the node rewrites in place, as a reindex rewrites its undo
    files, is the same file: its new bytes are read, and the checks of
    edge case 22 apply.
24. A node of the other chain. Bitcoin and Bitcoin Cash were one chain up
    to block 478,558. Bitcoin Cash Node writes the files of Bitcoin Core,
    with the magic bytes of Bitcoin, in the same folders, and its first
    block is the one of Bitcoin, on regtest too: the readers would map its
    files as a chain of Bitcoin. The indexer refuses such a node twice.
    At its start, it asks the node its name (`getnetworkinfo`), and stops
    on a program of the other chain: Bitcoin Cash Node for a network of
    Bitcoin, Bitcoin Core for one of Bitcoin Cash
    (`Haskoin.Indexer.Node.Version`). A program that it does not know,
    such as Bitcoin Knots or Bitcoin Unlimited, gets the warning of
    decision 2 and goes on. Then the files prove their chain by the blocks
    where the chains split (`Haskoin.Indexer.Node.Splits`): the chain of
    Bitcoin must not hold block 478,559 of Bitcoin Cash, and the chain of
    Bitcoin Cash must hold its blocks 478,559, 556,767 and 661,648, its
    first blocks after its splits from Bitcoin, Bitcoin SV and eCash
    (from the checkpoints of Bitcoin Cash Node 29.2.0, confirmed on a node
    of Bitcoin Cash). The first build checks the chain that it maps,
    before its first step, and each start checks the chain of the index
    and of the node's newer blocks. A chain that ends below a height
    proves nothing there, and passes: its blocks are those of both
    chains. The follower does not check each new block: a node passes a
    split while it is followed only in its first download, and the next
    start checks it. The chains of regtest have no split, so only the name
    of the node tells them apart. A node whose RPC does not answer at the
    start is asked its name every second while the indexer serves
    (`watchFacts` of `Haskoin.Indexer.Follow.Node`), and the follower ends
    on the same refusal, which stops the program. Until its RPC answers,
    the indexer serves the files of such a node, with the warning that the
    RPC does not answer. On
    testnet4, the files of the other chain start with other magic bytes:
    each start reads those of the first block file before it builds or
    opens the index, and names the networks whose magic bytes start it
    (`otherNetworks` of `Haskoin.Indexer.Node.BlocksFolder`). Without
    this check, a start on an index that exists, which runs no survey,
    reads the files with the magic bytes of its network, finds none of
    its blocks, and says that the node was reindexed.
25. An index of one network opened with another. The default folder of the
    index is one for each network (`~/.haskoin-indexer/NAME`), so only
    `--dir` names the index of another network. The files of another node,
    or of another network, do not hold the last settled block of the index
    at its place: the open refuses them (edge case 12), with a reason that
    asks for the folder of this node's index, or a new folder, and never
    to delete this one. Each start stops at once, and every file of the
    index keeps its bytes. The files of one node read as another network
    of the same folder are refused by their magic bytes (edge case 24),
    except on the two regtests, which share them and their first block:
    only the name of the node tells these apart.
26. A `bitcoind` of the other chain, for the node that the indexer runs.
    Both programs are `bitcoind`, and a machine may have both. The indexer
    asks each one `--version`, in a temporary data folder, and never runs
    the program of the other chain: `--bitcoind` of it ends the indexer
    with a line that names the program and the chain, and one of the
    `PATH` is passed over with a line, and the indexer looks for or
    downloads the program of the network ("The node that the indexer
    runs"). A program that answers nothing that names one of the two runs,
    with a line that quotes its answer.
27. The indexer in a container, or in a service with a filter of system
    calls. The filter may refuse the calls of Landlock with an error, or
    end the process that makes them. The probe asks in a child whose
    signals are blocked, so a kill ends the child only: the node then
    starts unconfined, with a warning that gives the reason ("The node
    that the indexer runs", "The confinement"). A filter that allows the
    question and refuses a later call stops the start of the node, with
    the call and `--node`. `cbits/check/spawn_check.c` checks it with a
    helper under a filter of its own that refuses the question with
    `ENOSYS`, with `EPERM`, and kills the process that asks.
28. A node of the user's, given to wallet mode with `--node`, that
    Bitcoin Core loaded from a snapshot of the unspent outputs
    (`loadtxoutset`), and that still validates the chain below the
    snapshot in the background. It is at the tip, but it does not hold
    the blocks below the snapshot, gives as its `pruneheight` the height
    above the snapshot although it deleted nothing, deletes nothing
    below the snapshot on `pruneblockchain`, and sends no ZeroMQ
    notification of the blocks of the background. Every start of wallet
    mode with `--node` asks `getchainstates`, and refuses a node with
    more than one chainstate or one that is not validated, until the
    validation ends (`validationOf` of `Wallet.Node.Kind`). Bitcoin Cash
    Node has no snapshot and no such call: its answer "Method not
    found" is a chain validated from its first block. The node that the
    indexer runs never loads a snapshot, and is not asked. (Seen on
    Bitcoin Core 32.1 on testnet4, and on Bitcoin Cash Node 29.2.0.)
29. A node that is behind the index, on the index's own chain. A node
    that was killed starts from the chain state that it wrote last, up
    to a day of blocks back, and its RPC names that block while it
    connects the blocks above it again; a `-reindex-chainstate` starts
    from the first block. The follower does not take it for a
    reorganisation, also when the block named is below the last settled
    block: the blocks in memory above the node's best block leave, the
    settled blocks stay, and the blocks join again as the node names
    them ("A node that is behind" of "Following the chain"). `/health`
    fails meanwhile, by the node's best header.
