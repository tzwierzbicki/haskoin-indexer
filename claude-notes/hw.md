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
- `hw sync` refuses a server whose `/health` fails: the indexer's fails
  while it does not hear the node or reads its whole mempool.
- A mnemonic goes on standard input (`podman run -i`): the 12 words,
  then an empty line for no passphrase. Write the output to a file, and
  show it only after a check that it holds none of the words.
- `hw` spends its own unconfirmed change, but never an unconfirmed
  payment from another wallet: wait for a block before you spend it.
- `hw preparesendall --coin` refuses `--leave-dust`.
