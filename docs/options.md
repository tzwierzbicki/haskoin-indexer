# Options

| Option | Default | What it gives |
|---|---|---|
| `--net NAME` | `btc` | The network of the node, by the names of haskoin-store: `btc`, `btctest4` or `btcreg` for Bitcoin, `bch`, `bchtest4` or `bchreg` for Bitcoin Cash |
| `--node DIR` | the indexer runs a node of its own | The data folder, or the `-blocksdir`, of a node that you run: `--node ~/.bitcoin` for the default folder of Bitcoin Core and of Bitcoin Cash Node. The block files are in `DIR/blocks` for `btc` and `bch`, `DIR/testnet4/blocks` and `DIR/regtest/blocks` for the others. The indexer then starts and stops no node. Not with `--node-data` or `--bitcoind` |
| `--node-data DIR` | the folder `node` of the index | The data folder of the node that the indexer runs: 910 GB for mainnet of Bitcoin, and 254 GB for that of Bitcoin Cash, in December 2026 |
| `--bitcoind PATH` | the `bitcoind` of the `PATH`, or the one that the indexer downloads, after a question | The program of the node that the indexer runs: Bitcoin Core on Bitcoin, and Bitcoin Cash Node on Bitcoin Cash. The program of the other chain ends the indexer |
| `--dir DIR` | `~/.haskoin-indexer/NAME` | The folder of the index: 152 GB for mainnet in December 2026, and 68 GB more for a few minutes every 3 months, while the indexer joins its files. The node that the indexer runs keeps its files in its folder `node`, unless `--node-data` gives another. Its folder `follower` keeps what a start reads, for the next start: the program makes again what is missing in it. Each network has a folder of its own by default. A start refuses an index that was built from the files of another node or of another network, and leaves it as it is ([Messages](messages.md)) |
| `--temp DIR` | the folder of the index | The folder of the temporary files of the first build. A folder on another drive takes most of the writes away from the drive of the index. One build at a time uses a folder: [One indexer on a folder](running.md#one-indexer-on-a-folder) |
| `--host ADDRESS` | `127.0.0.1` | The address to listen on: `*` for every address of the machine. Wallet mode refuses it. The server does not limit how many finished answers wait for slow clients, and a page of 200,000 unspent outputs takes about 57 MiB while it waits. Put a server that clients you do not trust can reach behind a reverse proxy that buffers the answers and limits the connections: [Who can reach the server](running.md#who-can-reach-the-server) |
| `--port PORT` | `3000` | The port to listen on, the one of haskoin-store |
| `--build-memory SIZE` | half of the memory available | The memory that the first build may use: bytes, or MiB and GiB with `M` and `G`, such as `8G` |
| `--build-cores N` | all the cores of the machine | The cores that the first build computes on, and the start of the server, which reads the node's newer blocks; at most those of the machine. Up to N more threads read the node's files ahead of the scan of the blocks: they wait for the drive, or copy from the cache of the system. The walk of the node's files at the start of the build and of the server reads 64 of them at once, whatever N, for the same reason. With 4, a build of the first 300 block files of mainnet used 4 cores at most, but 6.5 in the scan of the blocks |
| `--cores N` | `4` | The cores that answer requests and follow the node once the server listens, at most those of the machine |
| `--node-rpc URL` | `http://127.0.0.1:PORT`, with the cookie | With `--node` only: the RPC of the node that you run, `http://[USER:PASSWORD@]HOST[:PORT]`. PORT is 8332 for `btc` and `bch`, 48332 for `btctest4`, 28332 for `bchtest4`, and 18443 for `btcreg` and `bchreg`. Without a user, the indexer reads the cookie file of the node's data folder |
| `--block-timeout SECONDS` | by the network | `/health` fails when the best block is older; `-1` for no limit on any network. Without the option, the limit is the one of haskoin-store for the network: `14400` (4 hours) on Bitcoin; `28800` (8 hours) on Bitcoin Cash, and `5400` (90 minutes) once its blocks are one minute apart, from May 2027; none on regtest, whose blocks come only when asked for. With no limit, `max-age` of the check `blocks` is `-1` |
| `--tx-timeout SECONDS` | `1800` | The check of the mempool of `/health` is degraded when no transaction or block came for that long, as in haskoin-store. `/health` does not fail for it |
| `--wallet` | the whole index | At the first start of an index, wallet mode: an index of the accounts of `--descriptors` only. A later start needs no option of wallet mode: [Wallet mode](wallet-mode.md) |
| `--descriptors FILE` | | In wallet mode, the accounts: a file of output descriptors, one a line, or the file of `hw exportwallet`, that only its owner can read; `-` for the standard input. At the first start, and at a later one to add accounts: [Adding an account](wallet-mode.md#adding-an-account) |
| `--fingerprint-bits BITS` | `64` | At the first start of wallet mode, the width of the fingerprints of the addresses that the chain has paid: 48, 56, 64, 72, 80, 88 or 96 |
| `--yes` | | In wallet mode, answers yes to its questions, for a program with no terminal; not to the question of a node folder that holds the blocks of another, which only a terminal answers: [The node of wallet mode](wallet-mode.md#the-node-of-wallet-mode) |
| `--new-sync` | | In wallet mode, at a later start: a new first sync of the index in its folder, after a question: [A new first sync](wallet-mode.md#a-new-first-sync) |
| `--check-database` | | Reads the files of the index that never change once written, compares each with the checksum of the manifest, prints one line for each damaged file and a last line with the result (the files and bytes checked, that the index must be built again, or why the files cannot be checked), and ends with 0 when all are sound and 1 otherwise. It starts no node and no server, needs no node, and reads only, so it is safe beside a running indexer. It takes the folder of `--dir`, or of `--net`. It does not cover the flat files, which each fold changes: they have no checksum. In a folder of wallet mode it checks the wallet index of the live generation. [Check the database](running.md#check-the-database) |
| `--version` | | Prints the version |
| `--help` | | Prints the options |

`--cores` is 4 by default because more cores made the common answers
slower: on mainnet, through HTTP, the transactions of a block of 6,000
took 80 to 110 ms with 4 cores and 110 to 220 ms with 24, and the balances
of a wallet of 5,000 addresses 55 ms and 80 to 90 ms. Of the lists of
200,000 items, measured without HTTP, the unspent outputs of an address
take 0.67 s with 24 cores against 0.74 s with 4, and the transactions of
an address 0.12 s against 0.08 s.

The runtime of GHC takes options of its own, between `+RTS` and `-RTS`
on the command line. The program runs with a time slice of 1 ms
(`-C0.001`), in place of GHC's 20 ms. A thread runs for a slice before
the next thread of its core, so a small request that comes to a core
busy with a request of 200,000 items waits less. On testnet4 inside 4
cores and 8 GB, beside clients that asked such requests, the 99th
percentile of the small requests was 7 to 8 ms in place of 25 to 26.
Idle, the program wakes about 70 times a second in place of 15. Started
with `+RTS -C0.02 -RTS` among its options, it runs with GHC's slice. The
memory that the cores allocate in is cut into pieces of 256 kB
(`-n256k`), so that a core with a large answer uses what the others
leave. Memory that the program no longer uses goes back to the system at
once (`--disable-delayed-os-memory-return`), so that the memory you see is
the memory it uses.
