# The wallet index

What to know before work on the wallet index of wallet mode: the
watched window, the tip layer, the wallet store, its folds and its
journal (`Haskoin.Indexer.Wallet.KeyTable`, `.Window`, `.Tip`, `.Record`,
`.Journal`, `.Store`, `.Store.Manifest`, `.Store.Small`, `.Index`,
`.View`), their specs and the benchmark `wallet-index`. Descriptors, the
node and REST: `wallet.md`. The design: architecture.md, "The wallet
index".

## The specs

- Drive a wallet index as its follower does with
  `test/Haskoin/Indexer/Wallet/WalletRun.hs` (`openedWallet`,
  `stepWallet`, `foldWhileDue`, `storeContents`); make blocks with
  `Wallet/MadeChain.hs` (a name is a P2PKH script; `paymentBlocks`).
- A collision of address keys cannot be made: force one with
  `forcedChain` (`WalletRun`), an index with the key of another name
  and its own script (`CasesSpec`, "a stranger's script").
- A merge of the seen set that fails: cut the run files short at the
  `StoreAt Committed` of a merge, and give the bytes back after the call
  (`mergeFailedMidway`, `CasesSpec`): the next merge cannot read them.
  The names of the runs come from the points `SeenAt FileWritten`.
- haskoin-core 3.0.0's `buildMerkleRoot` gives an `Either`.
- The node's history with its connected branches: `historyOf` in
  `Wallet/IndexSpec.hs`. Watching every paid address of Bitcoin Core's
  fixture leaves no spender record: the spec deals a third to no chain.
- The whole index's answers: `Haskoin.Indexer.Answers`; its `Limits`
  comes from there, not from haskoin-store-data.
- `blocks.dat` of the wallet is the whole index's with bytes 80 to 87
  and 92 to 103 zero (`StoreSpec`).
- Two wallets that reach one chain by other steps fold at other
  heights: compare their store files only at the same folded height.

## Traps

- `unknown` is written before the files of the window: the spec that
  stops at each write (`stopsAtEachWrite`, `CasesSpec`) found a start
  that took an unknown key for a whole one.
- The spends of an unknown key are cut before the journal
  (`trimmedFor` in `Store`), or an undo gives its record outputs that
  it never held. A key left with no change must lose its entry: an
  address record of no transaction is refused.
- `IndexSpec` watches every address from the first block: no key enters
  the window late, so it cannot see a kind that rises or an unknown key.
  Write such chains by hand in `CasesSpec`.
- A test of readers holds a wallet in `withReader` with an `MVar`, then
  steps and gives the readers the new one (`CasesSpec`, "a wallet that a
  reader holds"). A wallet never given to readers and read after a
  commit reads closed descriptors.
- The files of a commit change name at each one: compare them by kind
  (`storeContents`), the seen set apart, and only the bytes that the
  manifest counts: an undo leaves lines past them for older readers.
- The bench `wallet-index` takes `MadeChain` from `test`: both folders
  are its `source-dirs`, and `other-modules` names the two modules.
- An array kept for long and built by `old VS.++ VS.fromList xs` keeps
  up to as much again of spare room: vector fuses it into one array
  grown by doubling. Build it at its size (`appendWords` in `KeyTable`).
- A lookup loop local to its function and called not in tail position
  makes a closure at each call (40 bytes): `probe` in `KeyTable` is at
  the top level. `wallet-index lookup` prints the bytes of a lookup.
- Time `wallet-index derive N` with `+RTS -NN`: under `-N` on many
  cores the collections stop every thread, and it runs 2 times slower.
