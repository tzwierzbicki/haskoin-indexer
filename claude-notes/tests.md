# Tests

Writing and running a spec: its data, the helpers already there, the checks
of the kernels in C, and a spec that fails on CI alone.

- hspec: data loaded inside `ioProperty` is loaded for every case. Load it
  once with `beforeAll`.
- CI runs all the specs in one process, `haskell-dev test` in 8: a spec that
  depends on what others left fails on CI only. Check: `spec +RTS -N4 -H3g`.
- Before a helper is written in a spec, look in `test/Haskoin/Indexer`:
  `RegtestData` loads the regtest data (`…From cashRegtest`: of Bitcoin Cash
  Node), `RegtestReads` gives it through the readers, `Hex` decodes hex,
  `Scan.ScriptFields` makes script fields of every kind and changes a byte.
- Waits: `Backoff` holds the pauses of the tests (CI's `check-test-timing`
  warns on one elsewhere). `waitFor`/`eventually` poll 20 to 250 ms under a
  300 s backstop; `blockedOnStm` (`blockedOnMVar`) sees a thread wait in STM (a room, a
  reader's hold, the loop's next message); `newChildOf` sees the stand-in
  `fake-node.sh` start a new `sleep` (it has passed a trap point, so it
  lives); `asleep` sees a `sleep` program past its start; `hang` is the
  body of a thread that must be stopped; `stagger` widens a race only.
- `headers` of `/health` (`Programs.blocksHealthServed`) is the higher of
  the node's header and the best block: it cannot show that the indexer
  knows a header. Mine before the start (`withServing`,
  `WalletModeSpec.startBesideOn`): it asks at once, then every 10 s.
- A real `bitcoind`: `withBitcoind` of `Programs` (`TestBitcoind`): the
  `PATH`'s, else one downloaded once into `~/.cache/haskoin-indexer-tests`.
  Without one: a failure if `CI=true`, else pending. Prove the download:
  the spec binary with no `~/.local/bin` in `PATH` and a scratch `XDG_CACHE_HOME`.
- Python that imports `generate.py` leaves a `__pycache__`: run it with `-B`.
- The source archive (`cabal sdist`) holds only the data that
  `extra-source-files` names, and drops the executable bit: a new data
  folder goes in that list, and a program of the data that a spec runs goes
  in `test/SpecHook.hs`. Check the archive by listing it
  (`tar tzf`); no Cabal tests, ever: the way to test is `haskell-dev test` in the Nix shell.
- A rule of the answers (a balance, a list, a spender, a page, a start, an
  id that the index does not hold): the
  header of `AnswerRulesSpec.hs` is the home of the rules, each tested over
  every way the index holds the chain. A new path (a holding, a case of the
  mempool) is a new row there, not a test of its own in another spec. The
  rules of the three followers (17 to 19) are named there with their specs.
- A node copy `grownTo` block 215 follows to 213 only: the files hold blocks
  214 to 217 out of order (`test/data/regtest/README.md`). For a best block
  among them: `AnswerRulesSpec.pooledBefore` (block files to 214, undo to
  215, the block named to `withFollower`).
- A property over many generated cases: give hspec the first failure as a
  short `Maybe String` (`StateSpec.firstFailure`), never a list of failing
  values. A list of states with their fingerprints printed lines of 30 to
  100 MB, and the spec binary grew to 47 GB, which killed the session.
- Mutations, or any run that may fail big: the spec binary in `systemd-run
  --user --scope -q -p MemoryMax=12G -p MemorySwapMax=0`, its output through
  `head -c`, and the files put back by a `trap ... EXIT INT TERM`.
- A stop of the program in a spec: `throwTo` an exception whose `toException`
  is `asyncExceptionToException` (`GateStop`, `StopsSpec.FromAfar`, thrown by
  a forked thread in `stopFromAfar`). A plain one is synchronous to `trySync`,
  and `Chain.committing` takes it for a failed write.
- `cbits/check/run.sh` runs the kernels under the address and
  undefined-behaviour sanitizers. A new kernel adds a `*_check.c` there.
- An address in a form that haskoin-core may read wrong: make its text in
  Python apart from it (Base58Check), and read it offline with a node's
  `bitcoin-tx -regtest -create outaddr=0.1:TEXT`. `chain.json` of
  `bch-regtest`: `transactions`, each with `inputs` (`txid`, `vout`) and
  `outputs` (`addresses`), to check the literal of an answer.
- The formats of `blk`, `rev` and `xor.dat` are checked against Bitcoin Core
  32.1: `test/data/regtest/README.md` says what the check proves, the layout
  of the undo data, and `chain.json`, the node's own account of the chain.
- `haskell-dev test WORD` takes the module name without `Spec` (`Cases`)
  and prints counts only. The names of the examples: after `haskell-dev
  build`, run `build/spec/spec --match "/Haskoin.Indexer.Wallet.Cases/…/"`
  under `stack path --dist-dir`.
- `haskell-dev` builds no benchmark. Type-check one: `ghc-9.12.5 -fno-code
  -outputdir SCRATCH -package-env - -no-user-package-db -package-db` for
  each of the snapshot and local databases (`stack path`) and the dist dir's
  `package.conf.inplace`, `-package haskoin-indexer -XGHC2024 -ibench -itest`.
- A change of the JSON that the indexer writes or accepts fails
  `JsonRecordSpec`, which compares the code with `test/data/json/*.txt`. Its
  header says how to make the files again; the difference in git is the
  change that a client or the reader of the node sees.
- CI does not build `flake.nix`; its `nix build` runs the specs one after the
  other, in a sandbox with no network and only `sh` in `/bin`: a spec finds a
  program with `Programs.onPath`. Fast check: the package with `testFlags =
  [ "--match" WORD ]` (`overrideCabal`). An `extra-doc-files` goes in the flake too.
