# Wallet mode

What to know before work on wallet mode: the descriptors of the accounts,
their derivation, the export of `hw`, the literals of their tests, and
the node that it prunes (`Haskoin.Indexer.Wallet.Node`, `withWalletNode`).
The start of a node in C: `managed.md`.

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

## Calls that change the node

- A call that changes the node (`pruneblockchain`, `setnetworkactive`)
  checks `Calls.networkRefusal` on the `nodeFacts` of the same request,
  as `pruneDue` and `turnOnIfOff` do: `--node-rpc` may reach a node of
  another network, also one swapped in under a running program.
- A new prune passes `Env.pruneRight` to `pruneTo`: on a node of the
  user's it is the claim of `Wallet.Node.Claim`, held again at each call.
- The lock of a claim is on the node's folder (`FolderLock.lockedIn`),
  taken before the file is written (`Claim.claimHeld`): a lock on the
  file let a copy run once the user deleted it. `flock` of a folder's
  read-only descriptor holds on ext4 and tmpfs; on NFS, `EBADF` (`flock(2)`).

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

## A console of the README

- `--yes` answers the questions of wallet mode, not `Run a node of its
  own?` of `Managed.Choice`, nor the question of a node folder of another
  (`nodeQuestion` of `app/WalletMode.hs`): run the start in a pseudo-terminal
  (Python `pty`) and answer each `[y/N] `, or give `--bitcoind`. Then put
  the README's paths and ports in place of the run's.
- A node folder of another without a node: `indexer-node` of a whole index
  (`pid N`, `rpc N`, `sequence N`) and any `regtest/blocks/blk00000.dat`;
  the checks before the question read names and that file only.

## The node on regtest

- A prune that deletes a file, on Bitcoin Core: `fastprune=1` under
  `[regtest]` in the node's `bitcoin.conf` (small files, pruning from
  height 100), and 1300 blocks of an OP_RETURN of 5000 bytes each.
- Bitcoin Cash Node has no `-fastprune`, and files of 128 MiB: on a miner
  with `-acceptnonstdtxn=1`, coinbases paid to P2SH(OP_TRUE)
  (`2ND8PB9RrfCaAcjfjP1Y6nAgFd9zWHYX4DN`) and spent by 150 transactions of
  950 kB of OP_RETURN fill the first file by height 1019. Mine to 1400.
- Both programs delete whole files and keep their 288 newest blocks: a
  prune to the node's height keeps far more. Below height 1000 (100 with
  `fastprune`): "too short".
- `pruneblockchain` succeeds on a node with automatic pruning: only
  `checkPruned` after it refuses that node. A node not pruned answers
  (-1) "Cannot prune blocks because node is not in prune mode.".
- `withWalletNode` on chosen ports: write `indexer-node` first with them
  and pid 1 (`renderOwnedNodeFile`); the start takes them while free.
- A call of `Wallet.Node.Calls` on a real bitcoind: `withRegtestNode`
  of `Managed/WalletNodeSpec.bitcoindSpec`.
- The program beside a node of the user's with `prune=1`:
  `withPruningUserNode` of `Programs`. `withUserNode` passes `-prune=0`,
  which wins over a `prune=1` of `bitcoin.conf`.
- A node of another network under a running program: a signet node in an
  empty folder starts at once (`-signet -connect=0 -listen=0 -dnsseed=0
  -fixedseeds=0`) on the port of the stopped one; `-rpcauth` on both
  gives them one user for `--node-rpc`.
- The node of a running program: its ports are in `NODE/indexer-node`
  (`nodeRpcOf` of `WalletModeSpec`). On a new chain, Bitcoin Core's
  `fundrawtransaction` has no fee estimate: give it `fee_rate`.
- A reorganisation of hundreds of blocks with the node's wallets loaded:
  mine with `generatetodescriptor N raw(51)`. Coinbases to a wallet cost
  a write each, which waits for the drive: a `loadwallet` after a reorg
  of 400 passed 60 s. A question on a terminal: `script -qfec`, whose
  `-f` flushes the typescript that the trial reads.
