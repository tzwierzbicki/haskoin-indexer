# The tip layer and the follower

What to know before work on `Haskoin.Indexer.Layers`, `Haskoin.Indexer.Follow`
and their modules, or the benchmark `follow`. The design and the measures
are in `docs/design/layers.md`, "The three layers of an answer" and "Following
the chain"; each module header says why it is built as it is.

## The regtest chain

- Blocks 205 to 207, 210 and 212 have stale rivals; a copy grown to block
  205 or 206 has stale 207 as best block. Stale 210 and block 210 have undo
  records of the same bytes: the undo place of `blocks.dat` must follow the
  order rule of `Follow.Chain` (`inTurn`), or the flat files differ.
- `RegtestData.grownTo` makes a copy of the node's files as they were
  just after a record: a node that has not seen the later blocks yet.
  The node stored blocks 214 to 217 in the order 217, 215, 216, 214: a
  copy grown to 215 or 216 has the best block 213. Grow to 218 or more.

## Tests

- `FollowSpec` compares a follower with indexes that the first build made
  at other heights (`unsettledBlocks`), through `RegtestAnswers`
  (`everyAnswer`, `differences`): every answer of the chain, as text.
- A fold stopped after a step: `onFoldStep` throws `Runs.Stopped` at that
  `FoldStep` (`stopping`). A follower writes: give it
  `RegtestIndex.withIndexCopy`.
- An `onFoldStep` that waits on an `MVar` hangs the spec when one call
  folds twice: with `RegtestIndex.followerSettings`, a call folds again
  while 22 blocks or more are left. Count the blocks of the call.
- A wait on an `MVar` lets an asynchronous exception in even under a
  mask: it cannot show that a stop waits. To stand for work that cannot
  be stopped, spin on an `IORef` with `yield` (`FollowSpec.stoppedStart`).
- The regtest chain of Bitcoin Core has no spend of a block of the recent
  file of ids, nor of a later transaction of its own block: a wrong rule
  passes its follower runs. `FollowSpec.inEachPart` asks a transaction of
  each part; `IdOrderSpec` follows blocks 117 to 119 of Bitcoin Cash Node.
- A restart: `RememberedSpec.twoStarts`; `onStart` tells the files walked
  and the summaries read. Files that a test copied are younger than the
  trust window: with the default `trustAfter`, nothing is remembered.
- The recent files of regtest fit in one block of their table: a fold
  there writes one part, whatever `partBytes`. Parts of a fold are tested
  in `Follow.FoldSpec`, on `writeRecent` with reads from memory.

## Measures on mainnet

- Never on the index of the cache folder itself: a follower folds. Make a
  copy with real copies of `manifest` and the five flat files (`blocks`,
  `txs`, `ids`, `spenders`, `undo-groups`), and links to the base `txids`,
  `addresses` and their `.keys`: a fold writes in place in the flat files.
- An index at another height: `first-build ... --best HASH --unsettled N`,
  about 9 minutes on 24 cores. `follow ... --hash-at HEIGHT` prints the
  hash of a height.
- The node may run and add blocks: name the best block (`--best`,
  `--then`), or the follower follows the newest block and may fold.
- A start writes the folder `follower` into the index: delete it to time
  a first start. `follow --start` skips the open and walk alone, which
  fill the cache: needed for a cold start.
- A fold while the program serves: build with `--unsettled 242` below
  the best block, start the program, and the second new block folds.
  `follow A --best HASH --compare B` on two indexes at other heights
  still compares the answers with the tip layer.
- A part of the follower alone (the walk, `chainAbove`, `summarise`): a
  throwaway program, as the working notes say for a timing. Or `follow
  --network btctest4 --start --keep 20000` on testnet4 settled 10,000
  below: a start of 37 s, 107,000 transactions; delete `follower` first.
- A fold of 144 blocks on 1.5 GB of recent files: a copy of index D
  (join section below) made as above, then `follow ... --best
  HASH(978,285) --keep 57`. The copy of its flat files takes 76 GB.
- To time the spenders in place (`Appended` to `SpentInPlace`): after
  the `cp` of `spenders.dat`, `sync` and drop the pages of the copy
  (`posix_fadvise` `DONTNEED` on each file). A fresh copy is in the
  cache, and its writes never wait for the drive.
- Where the recent address file of that fold goes (3.9 s, 4 cores):
  `changesOf` 0.5 s, reads 0.7, `foldPart` of 16 parts 2.5, writes 0.4.
  `foldPart` decodes and encodes whole each of the 757,000 changed records.
- `follow` folds only when the tip layer holds `--keep` + `--fold`
  blocks, or prints no `fold step`. `fold step X done at` counts from the
  start of the follower, which summarises first: compare the gaps.

## The join of base and recent

- A join test sets `joinAt = 1`: the 2 GiB of the default are never
  reached on regtest. The regtest file of ids is one bucket, and the
  address file one part unless `partBytes = 1`, which makes a part of
  each block: the only way to test the turn of the parts there.
- On mainnet a join leaves no recent file: for each run, `cp -al` a
  followed index whose files are `chmod a-w`. A join writes new files and
  deletes names, never in place: the links take no room of their own. `follow ... --join`
  times each step; `answers ... --follow --join MODE` asks a mode again
  and again during a join. Compare with a first build at the height of
  the last fold: `txids-base-H` is `txids`, and so on; the manifest
  differs only by these names.
- Recent files near 2 GiB: a first build 9,936 blocks below the best block
  (`--unsettled`), then `follow` without `--join`: 69 folds, 31 minutes on
  24 cores, 1.5 GB of recent files. Copy that index before each join.
- Where a join allocates (284 GB on index D): per quarter of the address
  parts, the reads 12 GB, `BS.concat` of each part in `joinPart` 12, the
  joined records 7, the new ones 5, the walk 3 and its edits 1.6; the ids
  9 GB per quarter of buckets. Most is buffers of what it reads and writes.
- A join or a fold on 24 cores is slower than on 4: each collection of
  the runtime stops every core (`+RTS -qn4` takes most of it back: "Why
  the runtime keeps its default options, all but three", in
  `docs/design/choices.md`). Time both.

## Traps that cost a measure

- A loop over the heights of the table of blocks with `blockAt` decodes
  each header: 15 s for 978,000 heights. Decode each entry once.
- A spend of a block of the same batch searched all the ids of the block:
  16 blocks took 11 s. `Layers.ranksOf` gives the ranks by id prefix.
- What the follower keeps across a fold (the watch in its `IORef`) must be
  evaluated: a lazy `settleWatch` held the table of blocks of each index
  before it, 1.4 GB of live data after the 7 folds of a start.
- `follow` prints the live data after the start and after each `--then`:
  look at it after a start with several folds, not only one.
- The table of each bucket of a join, kept unevaluated in the list of
  results, held its 64 MB of records: 25 GB resident on mainnet. A value
  that threads hand on (a table, a `Seam`) is evaluated in the thread.
  `follow --join` prints the peak of the join alone: look at it.
