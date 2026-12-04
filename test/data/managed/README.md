# Test data of the node that the indexer runs

The files of this folder stand for what the indexer downloads and runs
when it runs a node of its own. None holds a part of Bitcoin Core.

| File | What it is |
|---|---|
| `release.tar` | An archive with the layout of a release of Bitcoin Core, in the format of GNU tar: `bitcoin-32.1/README.md`, `bitcoin-32.1/bin/bitcoin-cli` and `bitcoin-32.1/bin/bitcoind`, three short text files. `bitcoind` holds the two lines `#!/bin/sh` and `echo not a node`. |
| `release.tar.gz` | `release.tar`, compressed by gzip: 268 bytes, with the SHA-256 `3ea372244aca96c4287149fb70f737f6eb658f473668dd2944f63327e5e9ba10`. |
| `ustar.tar` | An archive in the format of POSIX (`ustar`), with a file whose path has 111 bytes, which that format cuts in a prefix and a name, and the same `bitcoin-32.1/bin/bitcoind`. |
| `fake-node.sh` | A program that runs until SIGTERM and does nothing: the tests start it in the place of `bitcoind`. |
| `make.sh` | Makes the three archives again, with GNU tar and gzip: the same bytes at each run. |

The archives are committed, so that the tests need neither `tar` nor
`gzip`, and so that the hash that a test names stays the hash of the file.
