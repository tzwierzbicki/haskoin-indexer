# Tests

Writing and running a spec: its data, the helpers already there, the checks
of the kernels in C, and a spec that fails on CI alone.

- hspec: data loaded inside `ioProperty` is loaded for every case. Load it
  once with `beforeAll`.
- CI runs all the specs in one process, `haskell-dev test` in 8: a spec that
  depends on what others left fails on CI only. Check: `spec +RTS -N4 -H3g`.
- Before a helper is written in a spec, look in `test/Haskoin/Indexer`:
  `RegtestData` loads the regtest data (`…From cashRegtest`: of Bitcoin Cash
  Node), `RegtestReads` gives it through the readers, `Hex` decodes hex.
- Python that imports `generate.py` leaves a `__pycache__`: run it with `-B`.
- `cbits/check/run.sh` runs the kernels under the address and
  undefined-behaviour sanitizers. A new kernel adds a `*_check.c` there.
- The formats of `blk`, `rev` and `xor.dat` are checked against Bitcoin Core
  32.1: `test/data/regtest/README.md` says what the check proves, the layout
  of the undo data, and `chain.json`, the node's own account of the chain.
- `haskell-dev test WORD` takes the module name without `Spec` (`Cases`)
  and prints counts only. The names of the examples: after `haskell-dev
  build`, run `build/spec/spec --match "/Haskoin.Indexer.Wallet.Cases/…/"`
  under `stack path --dist-dir`.
- `haskell-dev` builds no benchmark. Type-check one: `ghc-9.12.4 -fno-code
  -outputdir SCRATCH -package-env - -no-user-package-db -package-db` for
  each of the snapshot and local databases (`stack path`) and the dist dir's
  `package.conf.inplace`, `-package haskoin-indexer -XGHC2024 -ibench -itest`.
