# haskoin-wallet against the indexer

What to know before a trial of `hw` against the indexer: how to run it
apart from the user's wallet, and what it asks of a server.

- `hw` keeps everything in `~/.hw`, with no option for another folder,
  and a worktree refuses a command that sets `HOME`. Run it in the image,
  with a scratch folder as its home: `podman run --rm -i --network=host
  --entrypoint /usr/local/bin/hw -v HW:/usr/local/bin/hw:ro -v
  SCRATCH:/root localhost/hw-regtest-services COMMAND`. HW is a copy of
  `~/.local/bin/hw`, which the work on `hw` replaces: note its
  `sha256sum` and `--version` (not `version`) in the trial's log.
- Its setup reads 5 lines for one network: the networks, the default
  network, the type, the journal, the server.
- `bench/check/hw_trial.py` runs a whole trial, on both chains: see
  `compare.md`.
- `hw sync` refuses a server whose `/health` fails, or says that its
  mempool is `syncing`: the indexer's while it does not hear the node or
  reads its whole mempool, haskoin-store's for 20 s after its chain
  moves by more than 2 blocks at once. Wallet mode just started is `ok`
  with `mempool.sync` `syncing` until it has read the node's mempool
  ("still loading"): a trial waits for `synced`.
- `hw --json addresses [--change]` lists them in `groups[].addresses[]`,
  one group for each portfolio and network.
- `hw` 0.10.0 cannot read the database of `testnet4-wallet` (`The stored
  summary of transaction … does not decode`), nor export it. Its
  accounts, in a copy of `portfolios.sqlite`: `d_b_account` (`x_pub_key`,
  `purpose`, `network`) and `d_b_wallet.fingerprint`.
- A mnemonic goes on standard input (`podman run -i`): the 12 words,
  then an empty line for no passphrase; `newportfolio --existing` asks
  the words twice. Write the output to a file, and show it only after a
  check that it holds none of the words.
- A second `newportfolio` does not make the new portfolio active, and
  `receive`, `txs` and `coins` work on the active one: `hw switch 1`
  first. `sync` syncs every portfolio, one `syncres` each.
- A portfolio with an address that the server refuses: `sync` keeps the
  portfolios before it, puts its network in `notsynced` with the refusal,
  and ends with status 1 (seen with 0.10.0 in `hw_trial.py`).
- `hw txs` and `hw coins` show what the last sync stored: sync first.
- On Bitcoin Cash, `hw` locks a coin whose `pkscript` starts with `ef`,
  refuses `send --coin` of it, and leaves it out of `sendall`; a sync
  gives the values of the new ones in `tokencoins`.
- `hw` spends its own unconfirmed change, but never an unconfirmed
  payment from another wallet: wait for a block before you spend it.
- `hw preparesendall --coin` refuses `--leave-dust`.
