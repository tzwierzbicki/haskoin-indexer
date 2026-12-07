# The export of a wallet of hw

`hw-export.jsonl` is the file that `hw exportwallet` wrote for a throwaway
wallet, made for these tests from a random seed that was never written
down: no coin can ever be spent from it. The wallet has two portfolios,
each with its accounts on every network of `hw`, and a few labels of
addresses on regtest. Its master key has the fingerprint `0d434833`.

The file is BIP 329 in JSON lines, with the field `network` that `hw`
adds. The tests of wallet mode read its `xpub` records
(`test/Haskoin/Indexer/Wallet/ExportSpec.hs`), and its keys are the keys
of `test/Haskoin/Indexer/Wallet/TestKeys.hs`, whose addresses Bitcoin
Core and Bitcoin Cash Node derived
(`test/Haskoin/Indexer/Wallet/DeriveSpec.hs`).
