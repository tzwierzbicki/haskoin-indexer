# Wallet mode

What to know before work on wallet mode: the descriptors of the accounts,
their derivation, the export of `hw`, and the literals of their tests.

## haskoin-core 3.0.0

- One child of an extended public key without an exception:
  `tryDerivePubPath (Deriv :/ i) key`. `tryPubSubKey` is not exported,
  and `pubSubKey` throws.
- A key at depth 255 has no child (`nextDepth`): the addresses of a chain
  need an account at depth 253 at most. `chainOf` of
  `Haskoin.Indexer.Wallet.Descriptor` refuses the others.
- `unmarshal network bytes` reads an extended key and checks its version
  bytes against the network, the fields of a master key and the public
  key. A key of SLIP-132 is read after its version bytes are replaced by
  those of BIP 32 (`readKey`).

## The library

- `unix` 2.8 `fdRead` throws an error of end of file instead of giving
  an empty piece: `readPrivate` of `Haskoin.Indexer.Wallet.Input` catches
  it.

## The literals of the tests

- Keys, and the helpers `parsed` and `chainOf`:
  `Haskoin.Indexer.Wallet.TestKeys`. The export of `hw`:
  `test/data/wallet/hw-export.jsonl`.
- Addresses: `deriveaddresses` of Bitcoin Core 32.1 on a scratch node of
  each network, then `validateaddress` for the script. Bitcoin Cash Node
  29.2.0 has no `deriveaddresses`: its `validateaddress` of the legacy
  address that Bitcoin Core derives gives the cashaddr and the script.
- `getdescriptorinfo` of a descriptor `/<0;1>/*` gives the multipath
  checksum in `checksum`; its field `descriptor` is the `/0/*` form only.
- Scratch nodes: Bitcoin Cash Node refuses `-fixedseeds`; Bitcoin Core
  takes it, but `bitcoin-cli` refuses it: give it to the daemon only.
- Checksums apart from a node: the reference code in the text of BIP 380.
  Address keys: the first 12 bytes of `hashlib.sha256(script)`.
- Vectors: BIP 380 and BIP 389 (refused key expressions and paths),
  BIP 49 and BIP 84 (account keys and first addresses), SLIP-132 (version
  bytes and first addresses). Keys with changed bytes (depth, version,
  public key) are written by a script that encodes Base58Check apart from
  haskoin-core.
