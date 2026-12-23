# The wallet index

What to know before work on the wallet index of wallet mode: the
watched window, the tip layer, the wallet store, its folds and its
journal (`Haskoin.Indexer.Wallet.KeyTable`, `.Window`, `.Tip`, `.Record`,
`.Journal`, `.Store`, `.Store.Manifest`, `.Store.Small`, `.Index`,
`.View`), their specs and the benchmark `wallet-index`. Descriptors, the
node and REST: `wallet.md`. The design: docs/design/wallet/wallet-index.md, "The wallet
index".

## The specs

- Drive a wallet index as its follower does with
  `test/Haskoin/Indexer/Wallet/WalletRun.hs` (`openedWallet`,
  `stepWallet`, `foldWhileDue`, `storeContents`); make blocks with
  `Wallet/MadeChain.hs` (a name is a P2PKH script; `paymentBlocks`).
- The larger folds far behind the node: `stepWalletTo best` (`WalletRun`)
  and `followsTo context best` (`FollowerRun`) read a block up to the
  node's best block `best`; `stepWallet` and `follows` never fold far. With
  `smallSettings`, more than 10 below `best`, a fold is due at 3 + 6 blocks.
- A collision of address keys cannot be made: force one with
  `forcedChain` (`WalletRun`), an index with the key of another name
  and its own script (`CasesSpec`, "a stranger's script").
- `smallSettings` cannot make a use past the gap (its lookahead is the
  gap, 3): widen the lookahead. After a start the tip layer is empty:
  connect the made blocks above `storeHeight` again. Both: `pastGapShared`.
- A merge that fails: at the `StoreAt Committed` of a merge, fill the run
  files with zeros at their size, linked from outside the folder, and give
  the bytes back after the call (`mergeFailedMidway`): `openSnapshot` reads
  each size once, so a file cut short breaks every snapshot of the call.
- haskoin-core's `buildMerkleRoot` gives an `Either`.
- A window of given keys and scripts, with no wallet: `watching`
  (`WalletRun`). Block 1 of the cases worked by hand, on `firstCoinbase`:
  `secondBlock` (`secondBlockOf` the kinds of Bitcoin Cash, for tokens),
  `paysW0Twice`, `paysNoAddress` (`MadeChain`).
- The node's history with its connected branches: `historyOf` in
  `Wallet/Followed.hs`. Watching every paid address of Bitcoin Core's
  fixture leaves no spender record: the spec deals a third to no chain.
- The whole index's answers: `Haskoin.Indexer.Answers`; its `Limits`
  comes from there, not from `Haskoin.Store.WebCommon`.
- `blocks.dat` of the wallet is the whole index's with bytes 80 to 87
  and 92 to 103 zero (`StoreSpec`).
- Two wallets that reach one chain by other steps fold at other
  heights: compare their store files only at the same folded height.

## Traps

- A start deletes each file of the folder named `txids-…`, `spenders-…`,
  `addresses-…`, `journal-…` or `….new` that the manifest does not name
  (`openManifest`), and each run of the seen set that its state does not
  name: a test moves a store file aside outside the folder.
- `unknown` is written before the files of the window: the spec that
  stops at each write (`stopsAtEachWrite`, `CasesSpec`) found a start
  that took an unknown key for a whole one.
- The spends of an unknown key are cut before the journal
  (`trimmedFor` in `Store`), or an undo gives its record outputs that
  it never held. A key left with no change must lose its entry: an
  address record of no transaction is refused.
- The fixtures place the first paid address of a chain past the window
  (`later`, `Wallet/Followed.hs`; Bitcoin Core's chains only). Compare
  with the whole index only what `answered` there holds: watched, not
  unknown. A kind that rises or an unknown key: by hand in `CasesSpec`.
- The seen set holds every output key of a folded block, watched or
  not: ask it only about `Entered.new`, never a key that joined. A
  spec of refusals checks `walletUnknown`: `addressTxRefs` of `View`
  answers an unknown key too.
- `closeWallet` of any wallet of a store closes every generation: close
  one wallet of a chain, once (`bracket` around the first open). A spec
  that leaves its wallets open leaks hundreds of descriptors, and CI has
  1,024. Check what a step leaves open with `filesOpenIn` (`OpenedFiles`).
- A test of readers holds a wallet in `withReader` with an `MVar`, then
  steps and gives the readers the new one (`CasesSpec`, "a wallet that a
  reader holds"). A wallet never given to readers and read after a
  commit reads closed descriptors.
- A tip block that left the chain during a stop leaves its ids in
  `recent-ids`: the caller names them left (`unheard`, `Follow/Steps.hs`).
  Its check: `StopsSpec`, the key that enters late, stopped after step 3
  with the node one step on (lag 1), on both starts.
- The files of a commit change name at each one: compare them by kind
  (`storeContents`), the seen set apart, and only the bytes that the
  manifest counts: an undo leaves lines past them for older readers.
- A fold syncs its files together (`Store.commitFold`). A spec reads the
  cache of the system: it sees neither a missing sync nor the bound of 16
  syncs at once. What a fold syncs is told at `StoreAt (Synced names)`
  (`syncPointOf` in `StoreSpec`).
- A spec that damages a numbered or a `seen-*` file gets `DamagedFile`
  thrown at the next fold, undo or first step of a merge. The journal is
  checked as held in memory: damage it before an opening. For a refusal
  that is retried, cut an input after the first step of a merge.
- The proof of the order of the syncs: a first sync of the release build
  under `strace -f -y -e trace=fsync,rename,openat`. A `seen-*` file
  written and not synced at a rename of the manifest is the step that the
  worker still writes: it is synced before the rename of its own commit.
- Mutations of a fold that the specs catch: a numbered file opened without the cut,
  the old manifest of `filesToSync` taken from the new one, a file missing
  from its list, `manifest.new` written before the runs, the rename before
  `Synced`, `syncTogether` after the rename or with its error swallowed.
- The bench `wallet-index` takes `MadeChain` from `test`: both folders
  are its `source-dirs`, and `other-modules` names the two modules.
  `haskell-dev` does not build it: type-check it (`tests.md`), or use
  `stack` in a release tree.
- The match kernel (`cbits/haskoin_indexer_match.c`, `Tip.Match`) reads
  the arrays of `KeyTable` and the records of `Rest.Block` as they lie in
  memory: its `_Static_assert` lines tie the records to the structs of
  `haskoin_indexer_walk.h` and a table to the bytes that `Tip.Match`
  writes. `TipSpec` compares it with `exactPass`; `match_check.c` too.
- An array kept for long and built by `old VS.++ VS.fromList xs` keeps
  up to as much again of spare room: vector fuses it into one array
  grown by doubling. Build it at its size (`appendWords` in `KeyTable`).
- A lookup loop local to its function and called not in tail position
  makes a closure at each call (40 bytes): `probe` in `KeyTable` is at
  the top level. `wallet-index lookup` prints the bytes of a lookup.
- The memory of a start, with no node: a program apart that calls
  `readKept`, `chainSettings` and `openWallet` on a copy of an index;
  `+RTS -hT` names the closures without a profiling build. Compare
  `Private_Dirty` and `LazyFree` of `smaps_rollup`, not the resident size.
- Time `wallet-index derive N` with `+RTS -NN`: under `-N` on many
  cores the collections stop every thread, and it runs 2 times slower.
- `wallet-index tip` times a growth that reads back from the drive the
  key sets whose pages other programs' reads dropped (1,791 major faults:
  338 ms, not 94): give the faults beside each time (`/usr/bin/time %F`).
