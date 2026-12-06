# haskoin-wallet against the indexer

What to know before a trial of `hw` against the indexer: how to run it
apart from the user's wallet, and what it asks of a server.

- `hw` keeps everything in `~/.hw`, with no option for another folder,
  and a worktree refuses a command that sets `HOME`. Run it in the image,
  with a scratch folder as its home: `podman run --rm -i --network=host
  --entrypoint /usr/local/bin/hw -v ~/.local/bin/hw:/usr/local/bin/hw:ro
  -v SCRATCH:/root localhost/hw-regtest-services COMMAND`.
- Its setup reads 5 lines for one network: the networks, the default
  network, the type, the journal, the server.
- `bench/check/hw_trial.py` runs a whole trial, on both chains: see
  `compare.md`.
- `hw sync` refuses a server whose `/health` fails, or says that its
  mempool is `syncing`: the indexer's while it does not hear the node or
  reads its whole mempool, haskoin-store's for 20 s after its chain
  moves by more than 2 blocks at once.
- A mnemonic goes on standard input (`podman run -i`): the 12 words,
  then an empty line for no passphrase; `newportfolio --existing` asks
  the words twice. Write the output to a file, and show it only after a
  check that it holds none of the words.
- `hw txs` and `hw coins` show what the last sync stored: sync first.
- On Bitcoin Cash, `hw` locks a coin whose `pkscript` starts with `ef`,
  refuses `send --coin` of it, and leaves it out of `sendall`; a sync
  gives the values of the new ones in `tokencoins`.
- `hw` spends its own unconfirmed change, but never an unconfirmed
  payment from another wallet: wait for a block before you spend it.
- `hw preparesendall --coin` refuses `--leave-dust`.
