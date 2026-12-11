# haskoin-indexer

An indexer of the chains of Bitcoin and Bitcoin Cash for
[haskoin-wallet](https://github.com/jprupp/haskoin-wallet). It answers the
questions the wallet asks its server, with the routes and the JSON of
[Haskoin Store](https://github.com/jprupp/haskoin-store), and it has no
database.

The indexer keeps no copy of the chain. It reads the block and undo files of
a node of Bitcoin Core 32.1 on the same machine, and keeps flat arrays and
sorted files that say where things are. The formats of these files are
internal to Bitcoin Core, and another release may change them: the
indexer is checked against Bitcoin Core 32.1 only, and warns of any other
node. On Bitcoin Cash, it reads the files of a node of Bitcoin Cash Node
29.2.0: "Bitcoin Cash".

By default the indexer runs its node itself, of Bitcoin Core on Bitcoin
and of Bitcoin Cash Node on Bitcoin Cash. It starts `bitcoind`, which
downloads the chain the first time, and stops it when it stops: "The node
that the indexer runs". When the machine has no `bitcoind` of that
program, the indexer asks, then downloads Bitcoin Core 32.1 or Bitcoin
Cash Node 29.2.0 and checks its SHA-256: "The Bitcoin Core that the
indexer downloads" and "The Bitcoin Cash Node that the indexer
downloads" say how to check that hash yourself. It confines that node
to its own folder: "What the node may reach". With `--node DIR` the
indexer uses a node that you run instead: "Configure a node that you
run".

- [Status](#status)
- [Requirements](#requirements)
- [The Bitcoin Core that the indexer downloads](#the-bitcoin-core-that-the-indexer-downloads)
- [The Bitcoin Cash Node that the indexer downloads](#the-bitcoin-cash-node-that-the-indexer-downloads)
- [The node that the indexer runs](#the-node-that-the-indexer-runs)
- [Configure a node that you run](#configure-a-node-that-you-run)
- [Bitcoin Cash](#bitcoin-cash)
- [Build](#build)
- [Run](#run)
- [Wallet mode](#wallet-mode)
- [Options](#options)
- [Routes](#routes)
- [Limits](#limits)
- [Messages](#messages)

## Status

The indexer runs a node of Bitcoin Core or of Bitcoin Cash Node, or uses
one that you run. It builds its index from the files of the node, and
answers the routes of haskoin-store that haskoin-wallet asks. It follows
the node's best block and its mempool, as the node announces them on its
ZeroMQ notifications, and publishes transactions through the node's RPC.
haskoin-wallet syncs and publishes with it as with haskoin-store. On
Bitcoin Cash, it answers the outputs that hold tokens as haskoin-store
does.

In wallet mode, it indexes the accounts of one wallet only, with the
whole history of each, and its node deletes each block once the indexer
has read it: "Wallet mode".

The design is in [architecture.md](architecture.md): the files, the first
build, how the indexer follows the chain, the tests and the build order.

## Requirements

- Linux. With Landlock, in Linux 5.13 or later, the indexer confines the
  node that it runs: "What the node may reach".
- Room on the drive. For mainnet in December 2026, the node that the
  indexer runs takes 910 GB, and the index 152 GB, with 338 GB at the
  peak of its first build: "The node that the indexer runs", "Room on the
  drive". For testnet4: 15 GB and 1.6 GB, with 3.7 GB at the peak. On
  Bitcoin Cash, for mainnet: 254 GB for the node, and 41 GB for the
  index, with 113 GB at most at the peak of its first build; for
  testnet4: 0.5 GB and 0.13 GB, with 0.2 GB at the peak.
- The C library `libsecp256k1`, which haskoin-core needs.
- No node to install or to set up, by default. To use a node that you
  run: Bitcoin Core 32.1 on the same machine, not pruned, with its ZeroMQ
  sequence notifications on, and run by the same user as the indexer.
  "Configure a node that you run" gives its `bitcoin.conf`.
- On Bitcoin Cash, no node to install either. To use a node that you
  run: Bitcoin Cash Node 29.2.0 on the same machine, not pruned, with its
  ZeroMQ notifications `hashtx` and `hashblock` on one address, and run by
  the same user as the indexer. "Bitcoin Cash" gives its `bitcoin.conf`.

## The Bitcoin Core that the indexer downloads

The indexer downloads Bitcoin Core in one case only: it runs its own node
on a network of Bitcoin, `--bitcoind` names no program, neither the
`PATH` nor the folder of the indexer has a `bitcoind` of Bitcoin Core,
and you say yes. It then downloads the archive of Bitcoin Core 32.1 for
the machine from `bitcoincore.org`, 94 MB, at its first start. The
repository of the indexer holds no part of Bitcoin Core.

It asks first, and the Enter key alone is a yes:

```console
The machine has no bitcoind of Bitcoin Core. The indexer can download Bitcoin Core 32.1 for its node: 94 MB, from https://bitcoincore.org/bin/bitcoin-core-32.1/bitcoin-32.1-x86_64-linux-gnu.tar.gz.
It keeps bitcoind in /home/u/.haskoin-indexer/bitcoin-core-32.1/bitcoind, and only when the archive has the SHA-256 61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963.
Download it? [Y/n]
```

`n`, `no`, and any answer that is not `y` or `yes`, download nothing: the
program ends with `Nothing was downloaded. Install Bitcoin Core 32.1
yourself, and give its program with --bitcoind PATH.` A program with no
terminal, such as a service, cannot ask, and downloads nothing either:
start the indexer once in a terminal, or install Bitcoin Core yourself.
No option answers the question in advance.

The indexer holds the SHA-256 of each archive in its code
(`src/Haskoin/Indexer/Managed/Release.hs`). It keeps `bitcoind` out of an
archive only when the archive has that SHA-256, and deletes the rest. It
does not check signatures. So the download is as good as these three
hashes, and you can check them against the signatures of the builders of
Bitcoin Core, once, before the first start:

| Machine | Archive | SHA-256 that the indexer holds |
|---|---|---|
| x86-64 | `bitcoin-32.1-x86_64-linux-gnu.tar.gz` | `61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963` |
| 64-bit ARM | `bitcoin-32.1-aarch64-linux-gnu.tar.gz` | `7ed37c7373eb6aa3e3f72842596a1afeba1b223717033cade9842b25773e1922` |
| 64-bit RISC-V | `bitcoin-32.1-riscv64-linux-gnu.tar.gz` | `bb2baffb815972e4ec8f188fa32bd76aec19a3b2c798c1f4093ad619de2d1388` |

1. Download the list of the hashes of the release, and its signatures:

   ```console
   $ curl -O https://bitcoincore.org/bin/bitcoin-core-32.1/SHA256SUMS
   $ curl -O https://bitcoincore.org/bin/bitcoin-core-32.1/SHA256SUMS.asc
   ```

2. Get the keys of the builders, which Bitcoin Core keeps in its
   repository `guix.sigs`, and import them:

   ```console
   $ git clone https://github.com/bitcoin-core/guix.sigs
   $ gpg --import guix.sigs/builder-keys/*
   ```

3. Check the signatures of the list:

   ```console
   $ gpg --verify SHA256SUMS.asc SHA256SUMS
   gpg: Signature made Tue 27 Oct 2026 02:09:47 PM CET
   gpg:                using RSA key 152812300785C96444D3334D17565732E08E5E41
   gpg:                issuer "me@achow101.com"
   gpg: Good signature from "Ava Chow <me@achow101.com>" [unknown]
   gpg:                 aka "Ava Chow <github@achow101.com>" [unknown]
   gpg:                 aka "Ava Chow <achow101@pm.me>" [unknown]
   gpg: WARNING: The key's User ID is not certified with a trusted signature!
   gpg:          There is no indication that the signature belongs to the owner.
   Primary key fingerprint: 1528 1230 0785 C964 44D3  334D 1756 5732 E08E 5E41
   …
   ```

   The same lines follow for each builder who signed: 8 for this release.
   Each must say `Good signature`, and none `BAD signature`. The warning
   says that gpg cannot tell whose key this is: that part is yours. Bitcoin
   Core explains how to choose the keys that you trust in "Verify your
   download" of <https://bitcoincore.org/en/download/>.

4. Compare the hashes of the signed list with the table above, and with
   the file `src/Haskoin/Indexer/Managed/Release.hs` of the source that
   you build:

   ```console
   $ grep -E '(x86_64|aarch64|riscv64)-linux-gnu.tar.gz' SHA256SUMS
   7ed37c7373eb6aa3e3f72842596a1afeba1b223717033cade9842b25773e1922  bitcoin-32.1-aarch64-linux-gnu.tar.gz
   bb2baffb815972e4ec8f188fa32bd76aec19a3b2c798c1f4093ad619de2d1388  bitcoin-32.1-riscv64-linux-gnu.tar.gz
   61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963  bitcoin-32.1-x86_64-linux-gnu.tar.gz
   $ grep -c -E '61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963|7ed37c7373eb6aa3e3f72842596a1afeba1b223717033cade9842b25773e1922|bb2baffb815972e4ec8f188fa32bd76aec19a3b2c798c1f4093ad619de2d1388' src/Haskoin/Indexer/Managed/Release.hs
   3
   ```

After a yes, the indexer prints the hash that it checked:

```console
Download it? [Y/n]
Downloading Bitcoin Core 32.1.
Downloaded 94 MB.
Its SHA-256 is the one that the indexer holds for this archive: 61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963.
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind that the indexer downloaded: /home/u/.haskoin-indexer/bitcoin-core-32.1/bitcoind.
```

It keeps the program at that path, for every network of Bitcoin, and
downloads nothing at the next start. The signed list has the hashes of
the archives, not of the files inside them. To check the program that
the indexer kept, compare it with the one of an archive that you
downloaded and checked yourself:

```console
$ tar -xzOf bitcoin-32.1-x86_64-linux-gnu.tar.gz bitcoin-32.1/bin/bitcoind | sha256sum
580ac61190154da31aac3f82d13c4254ef453d70e1bf2c39d338dac5129c92ac  -
$ sha256sum ~/.haskoin-indexer/bitcoin-core-32.1/bitcoind
580ac61190154da31aac3f82d13c4254ef453d70e1bf2c39d338dac5129c92ac  /home/u/.haskoin-indexer/bitcoin-core-32.1/bitcoind
```

The program of the archive for 64-bit ARM has the SHA-256
`b128ee1d90f4517433d094925ac6a2e7f57b0cb354e9dc1c2c44cf0aa09716bd`, and
the one for 64-bit RISC-V
`4db1c53bddf16280d8fdff74cbe19cfbe1aecea8df952cead8c2b7bab1b1f563`.

To have no download at all, install Bitcoin Core 32.1 yourself: the
indexer takes the `bitcoind` of the `PATH`, or the one of `--bitcoind
PATH`. With a `bitcoind` on the `PATH`, the indexer asks once whether to
run a node of its own ("What a start does"); `--bitcoind PATH` is an
answer. With `--node DIR` it runs no node, and downloads nothing.

## The Bitcoin Cash Node that the indexer downloads

On a network of Bitcoin Cash, the node of the indexer runs Bitcoin Cash
Node, and the indexer downloads it as it downloads Bitcoin Core on
Bitcoin: when `--bitcoind` names no program, neither the `PATH` nor the
folder of the indexer has a `bitcoind` of Bitcoin Cash Node, and you say
yes. A `bitcoind` of Bitcoin Core on the `PATH` does not count: the
indexer never runs the program of the other chain ("What a start does").
It downloads the archive of Bitcoin Cash Node 29.2.0 for the machine, 33
MB, from the release of the project on GitHub, where the download page
of <https://bitcoincashnode.org> sends you. The repository of the
indexer holds no part of Bitcoin Cash Node.

It asks first, and the Enter key alone is a yes:

```console
The machine has no bitcoind of Bitcoin Cash Node. The indexer can download Bitcoin Cash Node 29.2.0 for its node: 33 MB, from https://github.com/bitcoin-cash-node/bitcoin-cash-node/releases/download/v29.2.0/bitcoin-cash-node-29.2.0-x86_64-linux-gnu.tar.gz.
It keeps bitcoind in /home/u/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind, and only when the archive has the SHA-256 23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc.
Download it? [Y/n]
```

As for Bitcoin Core, any answer that is not `y` or `yes` downloads
nothing: `Nothing was downloaded. Install Bitcoin Cash Node 29.2.0
yourself, and give its program with --bitcoind PATH.` A program with no
terminal downloads nothing either. The project publishes no archive for
64-bit RISC-V: on such a machine, install Bitcoin Cash Node yourself.

The indexer holds the SHA-256 of each archive in its code
(`src/Haskoin/Indexer/Managed/Release.hs`), keeps `bitcoind` out of an
archive only when the archive has that SHA-256, and checks no signature:

| Machine | Archive | SHA-256 that the indexer holds |
|---|---|---|
| x86-64 | `bitcoin-cash-node-29.2.0-x86_64-linux-gnu.tar.gz` | `23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc` |
| 64-bit ARM | `bitcoin-cash-node-29.2.0-aarch64-linux-gnu.tar.gz` | `27e177e5a07dc78c2c0d18798ea2e3925111955509ecdc476e828e7ce8f46383` |

Bitcoin Cash Node signs its releases in another way than Bitcoin Core.
It signs no archive, and has no one list with the signatures of several
builders. Instead, some of its maintainers each publish a list of the
SHA-256 of the files of the release, signed with their own key, in the
repository `announcements` of the project on GitLab. For 29.2.0 there
are two such lists, by Calin Culianu and by im_uname, and both hold the
hashes of the table. The download page links a third one, of
freetrader, whose link answers 404. A good signature proves that the
holder of that key signed these hashes. It does not prove, as the
signatures of the builders of Bitcoin Core do, that several people
built the same files from the source. The project keeps the keys of its
maintainers in its source, in `contrib/gitian-signing/pubkeys.txt`, with
their fingerprints in `keys.txt` beside it.

1. Download the two signed lists, and the keys:

   ```console
   $ curl -O https://gitlab.com/bitcoin-cash-node/announcements/-/raw/master/release-sigs/29.2.0/SHA256SUMS.29.2.0.asc.Calin_Culianu
   $ curl -O https://gitlab.com/bitcoin-cash-node/announcements/-/raw/master/release-sigs/29.2.0/SHA256SUMS.29.2.0.asc.imaginary_username
   $ curl -O https://gitlab.com/bitcoin-cash-node/bitcoin-cash-node/-/raw/master/contrib/gitian-signing/pubkeys.txt
   $ gpg --import pubkeys.txt
   gpg: key C07A7C345E86B06C: public key "freetrader <freetrader@tuta.io>" imported
   gpg: key A9CA1D0EE3789741: public key "Andrea Suisani (sickpig) <sickpig@gmail.com>" imported
   gpg: key 21810A542031C02C: public key "Calin Culianu (NilacTheGrim) <calin.culianu@gmail.com>" imported
   gpg: key 33D777A4C467A4D1: public key "Jt Freeman <blockparty-sh@yandex.com>" imported
   gpg: key A93E50646A20ED95: public key "im_uname (2025) <im_uname@bitcoincashnode.org>" imported
   gpg: key C18C2DBD82B0202B: public key "freetrader-launchpad-signing (freetrader's launchpad signing key) <freetrader@tuta.io>" imported
   gpg: key 78642A8D1B590A7A: public key "BigBlockIfTrue (Gitian signing key for Bitcoin Cash Node) <info@bitcoinlogo.eu>" imported
   gpg: Total number processed: 7
   gpg:               imported: 7
   ```

2. Check the signature of each list:

   ```console
   $ gpg --verify SHA256SUMS.29.2.0.asc.Calin_Culianu
   gpg: Signature made Fri 02 Oct 2026 02:34:03 AM CEST
   gpg:                using DSA key D465135F97D0047E18E99DC321810A542031C02C
   gpg: Good signature from "Calin Culianu (NilacTheGrim) <calin.culianu@gmail.com>" [unknown]
   gpg: Signature notation: manu=2,2.5+1.12,0,3
   gpg: WARNING: This key is not certified with a trusted signature!
   gpg:          There is no indication that the signature belongs to the owner.
   Primary key fingerprint: D465 135F 97D0 047E 18E9  9DC3 2181 0A54 2031 C02C
   $ gpg --verify SHA256SUMS.29.2.0.asc.imaginary_username
   gpg: Signature made Fri 02 Oct 2026 02:32:04 AM CEST
   gpg:                using EDDSA key BA578BC691D53253036D02C8A93E50646A20ED95
   gpg:                issuer "im_uname@bitcoincashnode.org"
   gpg: Good signature from "im_uname (2025) <im_uname@bitcoincashnode.org>" [unknown]
   gpg: WARNING: The key's User ID is not certified with a trusted signature!
   gpg:          There is no indication that the signature belongs to the owner.
   Primary key fingerprint: BA57 8BC6 91D5 3253 036D  02C8 A93E 5064 6A20 ED95
   ```

   Each must say `Good signature`, and none `BAD signature`. The warning
   says that gpg cannot tell whose key this is: it imported the keys from
   the same project as the lists, and nobody that you trust has certified
   them. That part is yours. Compare the two fingerprints with a copy of
   the list of fingerprints that comes from another place than the keys,
   such as the mirror of the source of Bitcoin Cash Node on GitHub, or a
   copy of that source that you have:

   ```console
   $ curl -O https://raw.githubusercontent.com/bitcoin-cash-node/bitcoin-cash-node/master/contrib/gitian-signing/keys.txt
   $ grep -E 'D465135F97D0047E18E99DC321810A542031C02C|BA578BC691D53253036D02C8A93E50646A20ED95' keys.txt
   D465135F97D0047E18E99DC321810A542031C02C calin.culianu@gmail.com
   BA578BC691D53253036D02C8A93E50646A20ED95 im_uname@bitcoincashnode.org
   ```

   Both copies come from the project itself: they guard against a change
   of one of its places, not against the project. A key that someone you
   trust has certified, or a fingerprint that a maintainer gave you
   another way, proves more.

3. Compare the hashes of the signed lists with the table above, and with
   the file `src/Haskoin/Indexer/Managed/Release.hs` of the source that
   you build:

   ```console
   $ grep -h -E '(x86_64|aarch64)-linux-gnu.tar.gz' SHA256SUMS.29.2.0.asc.*
   27e177e5a07dc78c2c0d18798ea2e3925111955509ecdc476e828e7ce8f46383  bitcoin-cash-node-29.2.0-aarch64-linux-gnu.tar.gz
   23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc  bitcoin-cash-node-29.2.0-x86_64-linux-gnu.tar.gz
   27e177e5a07dc78c2c0d18798ea2e3925111955509ecdc476e828e7ce8f46383  bitcoin-cash-node-29.2.0-aarch64-linux-gnu.tar.gz
   23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc  bitcoin-cash-node-29.2.0-x86_64-linux-gnu.tar.gz
   $ grep -c -E '23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc|27e177e5a07dc78c2c0d18798ea2e3925111955509ecdc476e828e7ce8f46383' src/Haskoin/Indexer/Managed/Release.hs
   2
   ```

After a yes, the indexer prints the hash that it checked:

```console
Download it? [Y/n]
Downloading Bitcoin Cash Node 29.2.0.
Downloaded 33 MB.
Its SHA-256 is the one that the indexer holds for this archive: 23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc.
The node of the indexer is Bitcoin Cash Node 29.2.0, the bitcoind that the indexer downloaded: /home/u/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind.
```

It keeps the program at that path, for every network of Bitcoin Cash,
in a folder of its own beside the one of Bitcoin Core. As for Bitcoin
Core, the signed lists have the hashes of the archives, not of the files
inside them. To check the program that the indexer kept, compare it
with the one of an archive that you downloaded and checked yourself:

```console
$ tar -xzOf bitcoin-cash-node-29.2.0-x86_64-linux-gnu.tar.gz bitcoin-cash-node-29.2.0/bin/bitcoind | sha256sum
e883a170968fda3e05e6b9eedd5cf3216f2b392b2eb7c8517b345c341927f905  -
$ sha256sum ~/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind
e883a170968fda3e05e6b9eedd5cf3216f2b392b2eb7c8517b345c341927f905  /home/u/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind
```

The program of the archive for 64-bit ARM has the SHA-256
`2b3b5ff7fe46b57ff8ab3c6519e1625cb91fa081fb6ee00ff353e9ea8721f27c`.

To have no download at all, install Bitcoin Cash Node 29.2.0 yourself,
and give its `bitcoind` with `--bitcoind PATH`, or put it on the `PATH`
in the place of the one of Bitcoin Core.

## The node that the indexer runs

Without `--node`, the indexer runs a node for itself: of Bitcoin Core on
the networks of Bitcoin, and of Bitcoin Cash Node on those of Bitcoin
Cash. You install nothing and write no `bitcoin.conf`. What follows is
the same for both programs, except where it names one.

### What a start does

1. **It asks, when the machine may have a node already.** The indexer
   does not start a second node without a word in two cases. In the
   first, a node of the network has its block files in `~/.bitcoin`, the
   default folder of both programs:

   ```console
   $ haskoin-indexer
   A node of btc has its files in /home/u/.bitcoin. The indexer uses a node that you run only when asked: --node /home/u/.bitcoin does that.
   Without it, the indexer runs a node of its own, with its files in /home/u/.haskoin-indexer/btc/node, which downloads the whole chain.
   Run a node of its own? [y/N]
   ```

   On mainnet and on regtest, the block files of Bitcoin and of Bitcoin
   Cash begin with the same bytes, and the indexer does not read them
   all to tell them apart. The question then names both networks, and
   `--node` takes the folder only if it is a node of the network:

   ```console
   $ haskoin-indexer --net bch
   A node of bch or of btc has its files in /home/u/.bitcoin: the files of these networks look the same. If it is a node of bch, the indexer uses it only when asked: --node /home/u/.bitcoin does that.
   Without it, the indexer runs a node of its own, with its files in /home/u/.haskoin-indexer/bch/node, which downloads the whole chain.
   Run a node of its own? [y/N]
   ```

   On testnet4 they differ, and the files of the other chain are no
   reason to ask. In the second case, the `PATH` has a `bitcoind` of the
   program of the network: you may run a node whose files are
   elsewhere, where the indexer cannot find them, such as a node
   installed from a package, or one with a `-datadir`:

   ```console
   $ haskoin-indexer
   This machine has Bitcoin Core: /usr/local/bin/bitcoind. If you run a node of btc with it, the indexer uses that node only when asked: --node DIR does that, with the data folder of the node.
   Without it, the indexer runs a node of its own, with its files in /home/u/.haskoin-indexer/btc/node, which downloads the whole chain.
   Run a node of its own? [y/N]
   ```

   A `bitcoind` of the other chain on the `PATH` is no reason to ask.

   `y` or `yes` goes on. Any other answer starts nothing, and ends the
   program with `Nothing was started. To use your node, start the indexer
   with --node /home/u/.bitcoin.`, or `with --node DIR, the data folder of
   the node.` The indexer asks once: not when `--node-data` or
   `--bitcoind` say that you want its node, and not once the folder of
   its node is there. A program with no terminal, such as a service,
   cannot ask: it ends with a line that names the two options, `--node`
   and `--node-data`. The rule is the same on every network: on regtest
   the question says `on a new chain` in the place of `which downloads
   the whole chain`.
2. **It checks the room on the drive**, before the first start of its
   node: "Room on the drive".
3. **It finds `bitcoind`**: the program of `--bitcoind PATH`, or the
   `bitcoind` of the `PATH`, or the one that it downloaded before. It
   runs `bitcoind --version` on each, in a temporary data folder that it
   deletes after, to learn which program it is. It never runs the
   program of the other chain: a `bitcoind` of Bitcoin Core on a network
   of Bitcoin Cash, or the reverse. When `--bitcoind` names one, the
   indexer ends ("Messages"). When the `PATH` has one, the indexer says
   that it does not run it, and looks further:

   ```console
   $ haskoin-indexer --net bchtest4
   The bitcoind of the PATH, /usr/local/bin/bitcoind, is Bitcoin Core 32.1.0, and --net bchtest4 is Bitcoin Cash: the indexer does not run it.
   ```

   When it finds no `bitcoind` of the program of the network, it asks
   `Download it? [Y/n]`, and downloads it after a yes ("The Bitcoin Core
   that the indexer downloads", "The Bitcoin Cash Node that the indexer
   downloads"). It then names the program that it runs, as in `The node
   of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH:
   /usr/local/bin/bitcoind.` A `bitcoind` that names neither program,
   such as a build of another project, runs, with a line that says what
   its `--version` says. A release other than the one that the indexer
   is checked against gets the warning of "The version" when the node
   starts.
4. **It starts the node**, and waits until its RPC answers.
5. **It waits for the chain**, when it has no index yet: the node
   downloads and checks every block, for hours on mainnet, and days on a
   slow machine or line. The indexer prints a line for each hundredth of
   the chain. A stop keeps what the node has, and the next start goes on
   from there. With an index, the indexer serves at once, while the node
   catches up with the blocks that it missed.
6. **It builds the index, and serves**, as with a node that you run:
   "Run".

A first start on testnet4, from nothing, with a program that the option
names, so that the indexer asks nothing:

```console
$ haskoin-indexer --net btctest4 --bitcoind /usr/local/bin/bitcoind
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of --bitcoind: /usr/local/bin/bitcoind.
Starting the node of the indexer, with its files in /home/u/.haskoin-indexer/btctest4/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
The node downloads and checks the chain before the indexer builds its index: hours on mainnet, and days on a slow machine or line. A stop keeps what the node has.
The node has checked 0% of the chain: blocks 0 to 0, and the headers to 3801.
The node has checked 1% of the chain: blocks 0 to 27650, and the headers to 164707.
…
The node has checked 99% of the chain: blocks 0 to 163516, and the headers to 164707.
The node has the chain: blocks 0 to 164707.
Building the index in /home/u/.haskoin-indexer/btctest4 from the block files in /home/u/.haskoin-indexer/btctest4/node/testnet4/blocks.
```

The hundredths are those of the node's own measure, which counts
transactions and not blocks: the first blocks are almost empty.

### Its files

The node keeps its files in the folder `node` of the index:
`~/.haskoin-indexer/NAME/node`, or `DIR/node` with `--dir DIR`.
`--node-data DIR` gives another folder, such as one on a larger drive.
A folder that holds the blocks of a node of another network, and none
of the network of `--net`, is refused: the node would read the
`bitcoin.conf` of the other node, and the indexer notes one node only
in a folder. The folder is a data folder of Bitcoin Core or of Bitcoin
Cash Node, with three files of the indexer:

| File | What it holds |
|---|---|
| `indexer-node` | The process of the node and its two ports, in three lines: `pid 4242`, `rpc 40797`, `sequence 47611`. The third is the port of the notifications, with that name on both chains. In wallet mode, two more lines: `mode wallet`, and `index` with the id of the index ("What the folder of a wallet index holds") |
| `indexer-bitcoind.err` | What the node wrote on its standard error at its last start: why it did not start |
| `indexer-lock` | Nothing: the indexer that runs the node holds a lock on it, so that a second indexer does not take the node ("One indexer on a folder") |
| `debug.log`, or `testnet4/debug.log`, `regtest/debug.log` | The log of the node |

### Its settings

The indexer gives the node its settings as arguments, and writes no
`bitcoin.conf`:

| Argument | Why |
|---|---|
| `-datadir=DIR`, `-blocksdir=DIR` | The files of the node in its folder, the blocks too |
| `-chain=main`, `testnet4` or `regtest` | Bitcoin Core: the network of `--net` |
| `-regtest=0`, `-testnet=0`, `-testnet4=0`, `-scalenet=0`, `-chipnet=0`, with `=1` for the network of `--net` | Bitcoin Cash Node, which has no `-chain`: the network of `--net`. All five, so that a `bitcoin.conf` cannot add another |
| `-nowallet` | Bitcoin Cash Node, which otherwise makes a wallet that the indexer does not use |
| `-prune=0` | Every block: the index reads them in the node's files |
| `-server=1`, `-rpcbind=127.0.0.1`, `-rpcallowip=127.0.0.1`, `-rpcport=PORT` | The RPC, for this machine only, on a free port |
| `-rpcpassword=`, `-rpccookiefile=.cookie` | The cookie file of the RPC, in its usual place |
| `-zmqpubsequence=tcp://127.0.0.1:PORT` | Bitcoin Core: the notifications, for this machine only, on a free port |
| `-zmqpubhashtx=tcp://127.0.0.1:PORT`, `-zmqpubhashblock=tcp://127.0.0.1:PORT` | Bitcoin Cash Node, which has no `sequence`: the notifications, on one free port |
| `-listen=0` | No connection from other nodes. The node connects to other nodes itself |
| `-daemon=0`, `-printtoconsole=0` | The node is a child of the indexer, and logs to `debug.log` |

The two ports are not those of the program, so that the node runs
beside another node of the machine. The indexer takes two free ports at
the first start, and the same ones at each later start while they are
free.

Your own settings go in a `bitcoin.conf` of the folder of the node, which
you create: `dbcache=4000` for a faster first download on a machine with
memory, a proxy on a port, a limit of the traffic ("What the node may
reach" says what the node may not reach). On testnet4 and regtest they go
under `[testnet4]` and `[regtest]` for Bitcoin Core, and under `[test4]`
and `[regtest]` for Bitcoin Cash Node. An argument wins over the same
setting of the file, so the file cannot undo what the table sets.

To ask the node something, give `bitcoin-cli` of the same program its
folder and its port, which is in `indexer-node`, with `-testnet4` or
`-regtest` for those networks:

```console
$ bitcoin-cli -regtest -datadir=index/node -rpcport=40797 getblockcount
0
```

### What the node may reach

The node talks to strangers on the network all day. A flaw of the node
that one of them finds could let it run its own code in the node, as
your user, with every file of your user. So the indexer starts its node
confined, in both modes and at each start, with two features of Linux
that need no privilege:

- **Landlock** lets the node write only in its folder, where its blocks
  are too. It may read only there, in `/etc`, and in the folders of the
  system: `/usr`, `/lib`, `/lib64` and the like, `/bin` and `/sbin`, and
  the stores of Nix and Guix. It may run its program, and read its
  libraries, wherever they are. On Linux 6.12 or later, it also may not
  send a signal to another program of yours.
- **A filter of system calls** refuses the node every Unix socket.
  Through such a socket, such as the bus of your desktop session, a
  program can ask your session to start any command, outside the
  confinement.

The network is not confined: the node connects to its peers, and the
indexer reaches its RPC and its notifications. Nor are its memory and
its use of the processors.

The line after the start of the node says how it is confined:

```console
Starting the node of the indexer, with its files in /home/u/.haskoin-indexer/btc/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
```

What the system needs:

- **Landlock**, in Linux 5.13 or later, turned on at boot, as the common
  distributions do. Without it, the node starts as before, unconfined,
  and the indexer warns on its standard error. In a container whose
  filter refuses the calls of Landlock, for instance:
  `The node is not confined: this system does not give Landlock
  (Operation not permitted), and the node may read and write every file
  of this user.`
- **x86-64, 64-bit ARM or 64-bit RISC-V**, for the filter of Unix
  sockets. On another processor, Landlock alone confines the node, and
  the line says that the Unix sockets stay open.

When the system has Landlock but refuses a later step, the node does not
start: a confinement that falls away on an error would be none. The
indexer then ends with the step and the reason, as in `The indexer
cannot run PATH: it cannot be confined: landlock_restrict_self failed
(WHY). To run a node yourself instead, give its folder with --node.`

What this means for the settings of the node:

- A setting in its `bitcoin.conf` that names a file outside the folder
  of the node fails, as the node may not open that file: `debuglogfile`,
  `walletdir`, `loadblock` and the like. A link in the folder to a file
  outside does not help.
- A command of `blocknotify` or `alertnotify` runs confined too: it may
  run the programs of the system, and write in the folder of the node
  only.
- A setting of a Unix socket fails, such as a proxy on one
  (`proxy=unix:/run/tor/socks`): give a port on the loopback instead.
- A `--bitcoind` that is a script may start the programs of the system
  only. A script that starts a `bitcoind` of your own folders ends with
  `Permission denied`: give that `bitcoind` itself to `--bitcoind`.

The indexer does not confine a node that you run and give with
`--node`: you start that node yourself.

### Its stop, and what happens when it ends

The indexer stops its node when it stops, on Ctrl-C or SIGTERM. It asks
the node to stop and waits until the node has written its data to the
drive, which can take minutes:

```console
^CStopping.
Stopping the node, which writes its data to the drive first: this can take minutes.
The node has stopped.
Stopped.
```

The indexer never kills its node: a node that is killed can damage its
files, and download the chain again. A second Ctrl-C does not hurry the
stop.

- **The indexer is killed, or crashes.** Its node goes on. The next start
  finds it, by `indexer-node`, and uses it: `The node of the indexer runs
  already, with its files in DIR: the indexer uses it.` To stop such a
  node without the indexer: `bitcoin-cli -datadir=DIR -rpcport=PORT stop`.
- **The node ends by itself**, as on a full drive. The indexer says so on
  its standard error, with the last line that the node wrote, and starts
  it again 5 seconds later, on the same ports. A node that ends within a
  minute of its start waits twice as long each time, up to a minute.
  Meanwhile the indexer answers from the blocks that it has.
- **The node ends as it starts, at the start of the indexer**, as when
  another program holds its folder. The indexer ends with the last line
  that the node wrote.

### Room on the drive

Before the first start of its node, the indexer compares the free room
with what the network took when it was measured:

| Network | The node | The first build of the index, at its peak | Measured |
|---|---|---|---|
| `btc` | 910 GB | 338 GB | December 2026, height 978,160 |
| `btctest4` | 15 GB | 4 GB | December 2026, height 164,707 |
| `btcreg` | nothing | nothing | |
| `bch` | 254 GB | 113 GB | December 2026, heights 980,580 and 980,550 |
| `bchtest4` | 1 GB | 1 GB | December 2026, height 335,523 |
| `bchreg` | nothing | nothing | |

The figures are rounded up to whole gigabytes. The peak of the build of
`bch` was measured with its temporary files kept to the end, so it is
higher than the real one. The chain only grows: a drive with less cannot hold it, and the indexer
ends with the numbers, such as `The drive of /home/u/.haskoin-indexer/btc/node
has 719 GB free. The node of btc needs 910 GB there or more, and the first
build of the index 338 GB: 1248 GB in all. Free some room, or give folders
on other drives with --node-data and --dir.` A drive with a little more
may still fill up later. When the node and the index are on two drives,
each drive is compared with its part. After the build, the index of
mainnet keeps 152 GB: see `--dir`.

## Configure a node that you run

With `--node DIR`, the indexer runs no node. It reads the files of your
node, asks its RPC, and listens to its ZeroMQ notifications. This section
sets up such a node from nothing.

### The version

The indexer is checked against Bitcoin Core 32.1, and against no other
release. It reads the node's block files (`blk*.dat`), its undo files
(`rev*.dat`) and `xor.dat`, whose formats are internal to Bitcoin Core: a
release may change them without notice. The readers are tested on files
that Bitcoin Core 32.1.0 wrote (`test/data/regtest/README.md`). A version
32.1.x counts as 32.1.

The indexer asks the node its version at its start and every 10 seconds
while it serves. When the node is another release, or is not Bitcoin
Core, the indexer writes one line on its standard error, such as `The node
is Bitcoin Core 33.0.0, and the indexer is checked against Bitcoin Core
32.1 only. …` ("Messages"), and goes on. The index could then be wrong, or
the indexer could stop on files that it cannot read. The line comes once
for each version that the node gives, such as after an upgrade of the
node. `/health` does not change for it.

An indexer of Bitcoin refuses a node of Bitcoin Cash. Bitcoin Cash Node
keeps the data folder, the ports and the formats of the files of Bitcoin
Core, and its chain is the chain of Bitcoin up to block 478,558: the
indexer would read its files as those of Bitcoin. So, at its start, a node
that names itself Bitcoin Cash Node stops the indexer, with `The node at
URL is Bitcoin Cash Node VERSION, and --net NET is Bitcoin: …`. An indexer
of Bitcoin Cash refuses a node of Bitcoin Core the same way. A node whose
RPC does not answer at the start is asked its name every second while the
indexer serves, and the same line then stops the indexer, after `Cannot
follow the chain: `. On regtest, the files of both programs are alike, so
until the RPC answers the indexer serves the files of such a node. A node
of another name gets the warning above, and the indexer goes on. On
mainnet, the first build and each start also check the block files,
whatever the node says of itself: they refuse files whose block 478,559
is the first block of Bitcoin Cash, with `The block files in BLOCKS hold
the chain of Bitcoin Cash: …` ("Messages"), and an indexer of Bitcoin Cash
refuses files of Bitcoin the same way. A node below that height
holds the blocks of both chains, and passes: the first start after it
reaches that height refuses it. On testnet4, each record of the files
starts with magic bytes of its own on each chain, and each start refuses
files of the other network before it builds or opens the index: `The
node's block files start with the magic bytes of NAMES, and --net is NET:
…`.

The version of the node that runs:

```console
$ bitcoin-cli -testnet4 getnetworkinfo | grep -E '"(version|subversion)"'
  "version": 320100,
  "subversion": "/Satoshi:32.1.0/",
```

### One network

For a node of mainnet, `~/.bitcoin/bitcoin.conf` needs this line:

```
zmqpubsequence=tcp://127.0.0.1:28332
```

The node then announces each new block and each change of its mempool on
that address. The other settings that the indexer needs are the defaults of
Bitcoin Core:

- The RPC is on: `server=1` is the default of `bitcoind`. Only the
  program with a window, `bitcoin-qt`, needs the line.
- The node is not pruned. The index keeps no copy of the blocks: it keeps
  the place of each block and transaction in the node's files, and reads
  them there for every answer. The first build reads every block, from the
  first one, and stops on a pruned node.
- Nothing to set for the XOR mask of the block files: the node writes its
  key in `xor.dat` beside the block files, and the indexer reads it there.
  A node started with `blocksxor=0` has a key of zeros, which the indexer
  reads too.

The indexer needs no other line. `txindex=1` is of no use to it: it asks
the RPC for the transactions of the mempool only. `coinstatsindex=1` is of
no use to it either: only the check of the totals of an index against the
node, `bench/check/totals_check.c`, needs it, for `gettxoutsetinfo none
HEIGHT`.

### Two networks on one machine

Two nodes on one machine, here mainnet and testnet4, share one
`bitcoin.conf` with a section for each network:

```
server=1
coinstatsindex=1

[main]
zmqpubsequence=tcp://127.0.0.1:28332

[testnet4]
zmqpubsequence=tcp://127.0.0.1:48330
```

The node of testnet4 starts with `bitcoind -testnet4`, and the indexer with
`--net btctest4`. Two traps:

- A `zmqpubsequence` line above the sections applies to every network, as
  most lines do there. The two nodes then want the same address, and the
  node that starts second runs without notifications, with no error:
  `getzmqnotifications` answers `[]`, and the indexer says `The node
  publishes no ZeroMQ sequence notifications, …`. Put the line of each
  network in its section, with a port of its own. The line that this
  message suggests names port 28332: beside a node of mainnet that has it,
  give the other network another port.
- A node that listens for peers, with no `bind` line, also listens on
  127.0.0.1 on the port above its peer port, for peers that come through
  Tor: 8334 on mainnet, 48334 on testnet4, 18445 on regtest. ZeroMQ must
  not take that port: the node takes it for ZeroMQ first, then cannot
  listen, and stops at its start with `Unable to bind to 127.0.0.1:48334
  on this computer. Bitcoin Core is probably already running.` in its
  `debug.log`. The ports of the RPC (8332, 48332, 18443) and of the peers
  (8333, 48333, 18444) are taken too.

### The data folder and `-blocksdir`

`--node DIR` names the data folder of the node: `--node ~/.bitcoin` for
the default folder of Bitcoin Core. The indexer reads the block files in `DIR/blocks` for mainnet, and in
`DIR/testnet4/blocks` and `DIR/regtest/blocks` for the others, as Bitcoin
Core places them. It reads the cookie of the RPC in `DIR/.cookie`,
`DIR/testnet4/.cookie` and `DIR/regtest/.cookie`.

A node started with `-blocksdir=BLOCKSDIR` keeps its block files in
`BLOCKSDIR/blocks`, `BLOCKSDIR/testnet4/blocks` and so on: give `--node
BLOCKSDIR`. The cookie stays in the data folder, where the indexer then
does not look: give the RPC a user and a password, as below.

### The RPC and the user

The indexer reaches the RPC of a node that you run at
`http://127.0.0.1:8332`, 48332
for testnet4 and 18443 for regtest, with the cookie that the node writes
in its data folder at each start. Bitcoin Core makes its files readable by
their owner alone: the cookie, the block and undo files, and `xor.dat`
are `-rw-------`. So the indexer must run as the user that runs the node.

When `bitcoin.conf` sets `rpcpassword`, the node writes no cookie: give
`--node-rpc http://USER:PASSWORD@127.0.0.1:8332`, with the port of the
network. `rpcauth` lines leave the cookie on.

The node must be on the same machine, as the indexer reads its files. The
indexer connects to the address of the notifications that the node names
(`getzmqnotifications`); it reaches `0.0.0.0` and `*` at `127.0.0.1`.

### Check the node

The node is ready when `blocks` equals `headers`, `initialblockdownload` is
`false`, and `pruned` is `false`:

```console
$ bitcoin-cli -testnet4 getblockchaininfo
{
  "chain": "testnet4",
  "blocks": 164179,
  "headers": 164179,
  "bestblockhash": "000000002e7592a6c6f6c936592c97e436d49c61ee79c0610a0e3690bfd609e1",
  "bits": "1d00ffff",
  "target": "00000000ffff0000000000000000000000000000000000000000000000000000",
  "difficulty": 1,
  "time": 1796095646,
  "mediantime": 1796089641,
  "verificationprogress": 1,
  "initialblockdownload": false,
  "chainwork": "000000000000000000000000000000000000000000001016963413ce0d903856",
  "size_on_disk": 13727926390,
  "pruned": false,
  "warnings": [
  ]
}
```

It publishes the notifications that the indexer needs when
`getzmqnotifications` names `pubsequence`. A node without the line
answers `[]`.

```console
$ bitcoin-cli -testnet4 getzmqnotifications
[
  {
    "type": "pubsequence",
    "address": "tcp://127.0.0.1:48330",
    "hwm": 1000
  }
]
```

### A reindex of the node

After a `-reindex`, the node's files may no longer hold the blocks and
undo data of the index at the places that it noted. A first build that
goes on sees it, and reads every block again. A complete index stops the
indexer: `Cannot open the index: The node's files do not hold the last
settled block at its place, …` when the reindex moved its last block, or
else `Cannot follow the chain: The node's files no longer hold the settled
block at height HEIGHT, … Build the index again.` Delete the folder of the
index, or give another with `--dir`, and start the indexer: it builds the
index again.

### What the indexer says of a node that is not ready

| Line | Cause |
|---|---|
| `No block files in BLOCKS: give the data folder of a PROGRAM node of NET with --node.` | `--node` is not the data folder or the `-blocksdir` of a node of that network; PROGRAM is `Bitcoin Core` or `Bitcoin Cash Node` |
| `The build stopped: The node's block files do not hold the first block of the network: the node is pruned, or the files are those of another network. The indexer needs every block, from the first.` | The node is pruned, or `--net` is not its network |
| `The node at URL is Bitcoin Cash Node VERSION, and --net NET is Bitcoin: …`, `The node at URL is Bitcoin Core VERSION, and --net NET is Bitcoin Cash: …` | `--node` and `--node-rpc` name a node of the other chain ("The version") |
| `The node's block files start with the magic bytes of NAMES, and --net is NET: …` | The first block file starts with the magic bytes of other networks: the files are those of another network, such as the testnet4 of the other chain. Each start checks it, before it builds or opens the index |
| `The node publishes no ZeroMQ sequence notifications, …` | No `zmqpubsequence` line for this network, or another program, such as another node, holds the port of its address |
| `The RPC of the node at URL cannot be reached: WHY. Until it answers, …` | The node is stopped, or its RPC is elsewhere: see `--node-rpc` |
| `The cookie file of the node, PATH, cannot be read: WHY. …` | The node is stopped, runs as another user, sets `rpcpassword`, or keeps its data folder elsewhere than `--node` |
| `The RPC of the node at URL refused the credentials of the indexer: …` | The user and the password of `--node-rpc` are wrong |
| `The node is Bitcoin Core VERSION, and the indexer is checked against Bitcoin Core 32.1 only. …` | Another release of Bitcoin Core: the indexer goes on |

"Messages" lists every line.

## Bitcoin Cash

`--net bch`, `--net bchtest4` and `--net bchreg` are the networks of
Bitcoin Cash: its mainnet, its testnet4 and regtest, by the names of
haskoin-store. The indexer reads the files of a node of Bitcoin Cash Node
29.2.0, and answers the same routes as on Bitcoin, with the JSON of
haskoin-store for Bitcoin Cash: the addresses are in CashAddr, and an
output that holds tokens comes with them.

Without `--node`, the indexer runs that node itself, as it runs Bitcoin
Core on Bitcoin: "The node that the indexer runs". It takes the
`bitcoind` of Bitcoin Cash Node of `--bitcoind`, of the `PATH`, or that
it downloaded before, and otherwise asks whether to download it: "The
Bitcoin Cash Node that the indexer downloads". A first start on
testnet4, on a machine where the indexer downloaded it already:

```console
$ haskoin-indexer --net bchtest4
The node of the indexer is Bitcoin Cash Node 29.2.0, the bitcoind that the indexer downloaded: /home/u/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind.
Starting the node of the indexer, with its files in /home/u/.haskoin-indexer/bchtest4/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
The node downloads and checks the chain before the indexer builds its index: hours on mainnet, and days on a slow machine or line. A stop keeps what the node has.
The node has checked 0% of the chain: blocks 0 to 0, and the headers to 0.
The node has checked 1% of the chain: blocks 0 to 4436, and the headers to 335523.
…
The node has checked 99% of the chain: blocks 0 to 332195, and the headers to 335523.
The node has the chain: blocks 0 to 335523.
Building the index in /home/u/.haskoin-indexer/bchtest4 from the block files in /home/u/.haskoin-indexer/bchtest4/node/testnet4/blocks.
```

The node of testnet4 had the chain in 5 minutes, and the index was
built 12 seconds later (December 2026). The rest of this section is
about a node of Bitcoin Cash Node that you run, with `--node`, except
"The date of expiry of Bitcoin Cash Node", which is about both.

### The node of Bitcoin Cash Node

Bitcoin Cash Node keeps the data folder, the cookie and the ports of the
RPC of Bitcoin Core: `~/.bitcoin`, and the RPC at 8332 on mainnet and
18443 on regtest. On testnet4, its files are in `DIR/testnet4`, as with
Bitcoin Core, and its RPC is at 28332. So "The data folder and
`-blocksdir`" and "The RPC and the user" hold for it too. A machine
that runs a node of each chain gives one of them another data folder
(`-datadir`) and another port of the RPC (`rpcport`), and the indexer of
that one gets `--node DIR` and `--node-rpc`. Beside a node of Bitcoin
Core whose notifications are on port 28332, as in "One network", a node
of testnet4 of Bitcoin Cash Node cannot take that port for its RPC:
give it another too.

For a node of mainnet, the `bitcoin.conf` of its data folder needs these
two lines:

```
zmqpubhashtx=tcp://127.0.0.1:28342
zmqpubhashblock=tcp://127.0.0.1:28342
```

Bitcoin Cash Node has no notification `sequence`. It sends `hashtx` for
each transaction that enters its mempool, and for each transaction of a
block that joins or leaves the chain, and `hashblock` for each new best
block. The two must be on one address: the node then names the
transactions of a block before the block, and the indexer reads them in
that order. No default of Bitcoin Core or of Bitcoin Cash Node takes
port 28342. As with Bitcoin Core, the RPC must be on, which is the
default of `bitcoind`, the node must not be pruned, and the indexer runs
as the user that runs the node.

The node publishes what the indexer needs when `getzmqnotifications`
names `pubhashblock` and `pubhashtx` with one address. Here a node of
regtest, whose data folder is `node`, with the two lines on port 28343:

```console
$ bitcoin-cli -regtest -datadir=node getzmqnotifications
[
  {
    "type": "pubhashblock",
    "address": "tcp://127.0.0.1:28343"
  },
  {
    "type": "pubhashtx",
    "address": "tcp://127.0.0.1:28343"
  }
]
```

A node that publishes one of the two, or each on its own address, or
none, is followed without them: the indexer says which lines to set,
with `The node does not publish the ZeroMQ notifications hashtx and
hashblock on one address, …`, follows the node's files every 5 seconds,
and compares its mempool with the node's every 30 seconds. `/health`
fails meanwhile.

### The mempool of Bitcoin Cash

No message of the node says that a transaction left its mempool without
a block: in conflict with a block, expired, or evicted from a full
mempool. So the indexer takes each message as a hint, which it checks
through the RPC, and compares its whole mempool with the list of the
node's (`getrawmempool`) every 30 seconds, after each new best block,
and when a message was lost. A transaction that left the node's mempool
in silence leaves the answers within 30 seconds.

A lost message is normal. The node keeps 1,000 messages at most for the
indexer, and has no option for more: each block of more than 1,000
transactions loses some. The indexer then compares its whole mempool,
and `/health` does not fail. The log says it once for each connection to
the node: `Messages of the node were lost, and the indexer compares its
whole mempool with the node's. …`

`/health` fails while the indexer compares its whole mempool for the
first time after it connects to the node, while it cannot hear the
notifications or reach the RPC, and while the node is past its date of
expiry.

### Tokens

An output that holds CashTokens has the address of its locking script.
The answers about that address and its transactions give it, with two
fields more, as haskoin-store does: `pkscript` is the whole field of the
output, the prefix of the tokens (`ef…`) and then the locking script,
and `token` gives the category of the tokens, their amount, and the NFT
with its capability and its commitment, when the output holds one. A
token-aware CashAddr (type 2 or 3) gets the answers of an address that
nothing paid, as from haskoin-store. The routes of haskoin-store for
tokens (`/address/ADDRESS/tokens`, `/token/CATEGORY/holders`,
`/token/CATEGORY/unspent`, `/token/CATEGORY/transactions`) answer 404:
haskoin-wallet does not ask them.

### The date of expiry of Bitcoin Cash Node

A release of Bitcoin Cash Node expires at the next upgrade of the
network: on mainnet, 29.2.0 expires on 2027-05-15 at 12:00 UTC. From 30
days before, the indexer writes on its standard error, once a day: `The
node's release of Bitcoin Cash Node expires in N days, on DATE: update
the node before then. …`. After that date, the node refuses every call
of its RPC until it is updated, or started with `expire=0`. The indexer
then writes `The node refuses every call of the indexer: its release of
Bitcoin Cash Node is past its date of expiry. …`, and `/health` fails. It
answers from the blocks and the mempool that it saw last, follows
nothing new, and asks the node every 5 seconds. When the node answers
again, the indexer compares its whole mempool with the node's, and goes
on.

The node that the indexer runs expires the same way, and the lines say
what to do in its case: `… expires in N days, on DATE: before then, give
the indexer the bitcoind of a newer release with --bitcoind PATH, or
update the indexer, whose newer releases download a newer Bitcoin Cash
Node. …`. The indexer never starts its node with `expire=0`: a node
past its date may follow rules that the network has left. A first start
whose node is past its date cannot wait for the chain: the indexer
stops the node, and ends with the exit code 1 and `The node refuses
every call of the indexer: its release of Bitcoin Cash Node is past its
date of expiry, and the indexer cannot build its index without it. …`.

The indexer is checked against Bitcoin Cash Node 29.2, and warns of any
other release, as with Bitcoin Core ("The version").

### A first start on Bitcoin Cash

A first start on the regtest node above, whose best block is 102, with
an output of 1,000 tokens in that block:

```console
$ haskoin-indexer --net bchreg --node node --dir index
Building the index in index from the block files in node/regtest/blocks.
This takes a while. If the program stops, the next start goes on from the last step done.
Read the list of the node's blocks in 0.0 s: the index takes blocks 0 to 2.
The build may use 24 cores and 3.9 GiB of memory.
Step 1 of 4: reading the blocks.
Step 1 of 4 done in 0.1 s.
Step 2 of 4: finding the input that spends each output.
Step 2 of 4 done in 0.0 s.
Step 3 of 4: sorting the ids of the transactions.
Step 3 of 4 done in 0.0 s.
Step 4 of 4: sorting the addresses.
Step 4 of 4 done in 0.0 s.
The index is complete: blocks 0 to 2, in 0.2 s.
Opening the index and reading the node's newer blocks.
Serving blocks 0 to 102 on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:18443 and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:28343, and compares its whole mempool with the node's.
The indexer has the node's mempool: 0 transactions.
```

Then, from another terminal, the unspent output with the tokens, and the
balance of its address:

```console
$ curl 'http://127.0.0.1:3000/address/unspent?addresses=bchreg:qravj54fm0ea5ufsdd0lak2y5t6swr3w65xx0wjgma'
[{"address":"bchreg:qravj54fm0ea5ufsdd0lak2y5t6swr3w65xx0wjgma","block":{"height":102,"position":1},"txid":"80e6d84216b7fee03aee2c55b478366526d3036153196e0c80b79ca70fbff582","index":0,"pkscript":"efc5bf1e909b4a061adb21b0d7a0d06e57d3dc3f744efe633604690dafc3e8a21310fde80376a914fac952a9dbf3da71306b5ffed944a2f5070e2ed588ac","value":10000,"token":{"category":"13a2e8c3af0d69043663fe4e743fdcd3576ed0a0d7b021db1a064a9b901ebfc5","amount":"1000"}}]
$ curl 'http://127.0.0.1:3000/address/balances?addresses=bchreg:qravj54fm0ea5ufsdd0lak2y5t6swr3w65xx0wjgma'
[{"address":"bchreg:qravj54fm0ea5ufsdd0lak2y5t6swr3w65xx0wjgma","confirmed":10000,"unconfirmed":0,"utxo":1,"txs":1,"received":10000}]
```

## Build

```console
$ stack build
$ stack test
```

## Run

The program `haskoin-indexer` has one command. With no option, it runs a
node of mainnet of Bitcoin for itself, and the first start waits until that node has
downloaded the chain: "The node that the indexer runs". The first start
then builds the
index from the files of the node. For mainnet this took about 8
minutes on a machine of 24 cores with a drive of flash, and 12 minutes
inside 4 cores and 8 GB of the same machine. A drive of flash that
receives no TRIM, such as one under disk encryption without discards,
gets slower from one build to the next.
The index holds the blocks up to 100 below
the best block of the node. The program then opens the index, and reads
the blocks of the node's files above it into memory: on mainnet, 8 to 30
seconds, and up to 40 when it writes blocks into its files at the same
time. It keeps what it read in the folder `follower` of the index, 64 to
154 MB on mainnet, and keeps it up to date: a later start reads only
what the node wrote since, and takes 0.8 to 1.8 seconds on mainnet. Then
the program answers requests, and reads the node's whole
mempool: on mainnet, 32,000 transactions in 2 seconds. It follows the node
until it gets SIGINT (Ctrl-C) or SIGTERM. When the node cannot be reached,
the program says so, looks at the node's files every 5 seconds for new
blocks meanwhile, and connects again by itself.

On Bitcoin Cash, its node is one of Bitcoin Cash Node: "Bitcoin Cash"
gives an example.

A first start on regtest, where the indexer runs its node, on a machine
with a `bitcoind` on its `PATH`. The indexer asks first, and the answer
here is `y`:

```console
$ haskoin-indexer --net btcreg --dir index
This machine has Bitcoin Core: /usr/local/bin/bitcoind. If you run a node of btcreg with it, the indexer uses that node only when asked: --node DIR does that, with the data folder of the node.
Without it, the indexer runs a node of its own, with its files in /home/u/index/node, on a new chain.
Run a node of its own? [y/N] y
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Building the index in index from the block files in /home/u/index/node/regtest/blocks.
This takes a while. If the program stops, the next start goes on from the last step done.
Read the list of the node's blocks in 0.0 s: the index takes blocks 0 to 0.
The build may use 24 cores and 25.1 GiB of memory.
Step 1 of 4: reading the blocks.
Step 1 of 4 done in 0.0 s.
Step 2 of 4: finding the input that spends each output.
Step 2 of 4 done in 0.0 s.
Step 3 of 4: sorting the ids of the transactions.
Step 3 of 4 done in 0.0 s.
Step 4 of 4: sorting the addresses.
Step 4 of 4 done in 0.0 s.
The index is complete: blocks 0 to 0, in 0.1 s.
Opening the index and reading the node's newer blocks.
Serving blocks 0 to 0 on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:40797 and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:47611, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
```

A new regtest chain has one block. The indexer follows the blocks that
you mine on its node, with the port of the line above:

```console
$ bitcoin-cli -regtest -datadir=index/node -rpcport=40797 createwallet w
$ bitcoin-cli -regtest -datadir=index/node -rpcport=40797 -generate 101
```

Both print JSON, which is left out here. The indexer then writes `Block
101 joined the chain.` on its standard error.

A first start on a regtest node that you run, whose data folder is `node`,
with the line `zmqpubsequence=tcp://127.0.0.1:28332` in its
`bitcoin.conf`:

```console
$ haskoin-indexer --net btcreg --node node --dir index
Building the index in index from the block files in node/regtest/blocks.
This takes a while. If the program stops, the next start goes on from the last step done.
Read the list of the node's blocks in 0.0 s: the index takes blocks 0 to 140.
The build may use 24 cores and 24.9 GiB of memory.
Step 1 of 4: reading the blocks.
Step 1 of 4 done in 0.5 s.
Step 2 of 4: finding the input that spends each output.
Step 2 of 4 done in 0.1 s.
Step 3 of 4: sorting the ids of the transactions.
Step 3 of 4 done in 0.1 s.
Step 4 of 4: sorting the addresses.
Step 4 of 4 done in 0.1 s.
The index is complete: blocks 0 to 140, in 0.8 s.
Opening the index and reading the node's newer blocks.
Serving blocks 0 to 240 on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:18443 and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:28332, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
```

The times, the cores and the memory are those of the machine. A step of
more than a few seconds also says how far it is, at each tenth: `Step 1 of
4: 40%.` The index holds blocks 0 to 140, and the program serves the 100
blocks above them from memory.

Then, from another terminal:

```console
$ curl 'http://127.0.0.1:3000/address/balances?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx'
[{"address":"mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx","confirmed":5999989223,"unconfirmed":0,"utxo":4,"txs":260,"received":8549861723}]
$ curl 'http://127.0.0.1:3000/address/balances'
{"error":"user-error","message":"Missing parameter addresses"}
```

Ctrl-C stops the server:

```console
^CStopping.
Stopped.
```

When the indexer runs the node, it stops the node too, between these two
lines: "Its stop, and what happens when it ends".

A stop during the first build keeps what the build did. The next start goes
on from the last step that the build completed. A stop while the indexer
writes blocks into its files, which it does about once a day, leaves
files that the next start repairs.

While it serves, the indexer writes on its standard error a line for each
change of the chain, such as `Block 241 joined the chain.`: "Messages"
lists the lines. A line that nothing reads is lost, and the indexer goes
on: when the reader of its output or of its log has ended, as `| tee`
that a Ctrl-C stopped, or does not read, it still follows the node,
answers, and stops without an error.

On mainnet, the questions that haskoin-wallet asks at a sync of a wallet
of 5,000 addresses took about a second in all, inside 4 cores and 8 GB:
`architecture.md` gives each measure, in "Through HTTP". One full
transaction took 0.06 to 0.07 ms when the system had its files in
memory, and 1.5 to 1.7 ms when it read them from the drive.

### One indexer on a folder

A start locks the folder of its index, so that a second indexer of this
machine cannot use it at the same time. A second start on the folder is
refused, and changes nothing there:

```console
$ haskoin-indexer --net btcreg --node node --dir index
Another indexer runs on this folder.
```

The indexer also locks the data folder of the node that it runs, so that
two indexers never share one node, and a `--temp` folder that is not the
folder of the index, for the time of the first build: two builds in one
folder delete each other's files. It does not lock the folder of a node
that you run, in which it writes nothing, but for a node with `prune=1`
that a wallet index claims: the index locks that folder itself, with no
lock file in it ("The node of wallet mode").

Each folder has two lock files, and a start takes both: the file `lock`
in the folder, or `indexer-lock` in the folder of a node, and a file of
`~/.haskoin-indexer/locks`. The name of the second comes from the device
and the number of the folder on its filesystem, so that every path to
the folder gives the same lock, and the file holds the path of the
folder. When the filesystem of the folder cannot lock, such as a network
filesystem whose lock service does not answer, the start takes the
second file only, and says so on its standard error. When it can take
neither, it does not start.

The system releases the locks when the program ends, however it ends:
after a `kill -9`, the next start takes them, and the node that still
runs ("Its stop, and what happens when it ends"). The node holds no
lock. The indexer never deletes the lock file of a folder: a `--temp`
folder keeps its file `lock` after the build, and so stays. In
`~/.haskoin-indexer/locks`, each start deletes the files of the folders
that are gone, and of folders deleted and made again, which have new
files: only files that no indexer holds. A start makes the folder of
the index and its file `lock` before anything else, also when it then
stops for another reason.

The locks keep off a second indexer of this machine only. A folder of a
network filesystem that two machines use is not protected: give each
machine a folder of its own.

## Wallet mode

Wallet mode indexes the accounts of one wallet only, where the whole
index answers for every address of the chain. It keeps the whole history
of each account, and needs neither the room of the whole index nor a
node that keeps every block: the node that the indexer runs deletes each
block once the indexer has read it. haskoin-wallet syncs and publishes
with it as with the whole index, for the addresses of its accounts.

The mode is chosen at the first start of an index, with `--wallet`, and
kept in the folder of the index: a later start needs no option of wallet
mode. A folder holds one mode. To index another wallet, or to go back to
the whole index, give another folder with `--dir`.

### A first start in wallet mode

`--descriptors FILE` gives the accounts: a file of output descriptors,
one a line, or the file that `hw exportwallet` writes. Each account is
`pkh(KEY)`, `wpkh(KEY)` or `sh(wpkh(KEY))`, where KEY is an extended
public key with its origin and both its chains, `/<0;1>/*`, or with one
line for `/0/*` and one for `/1/*`. A line that starts with `#` is a
comment. The keys give every address of the wallet, and so its whole
history: the file must be readable by its owner only (`chmod 600`), and
`--descriptors -` reads it on the standard input instead. A key never
goes on the command line, where the history of the shell and `ps` show
it.

A first start on regtest, where the indexer runs its node, on a machine
with a `bitcoind` on its `PATH`. The indexer asks two questions, and the
answers here are `y`:

```console
$ cat accounts.txt
wpkh([0d434833/84h/1h/0h]tpubDD7F3M2NNQsKm86zYcfCD8QeTCkYdn92knMsh6AVmro1qkSxbUwrK2QU3p2yysteUPBvFFfxZQQ3zZ8QgkxNC5pntKHL88RW9T8PdVbz53E/<0;1>/*)
$ chmod 600 accounts.txt
$ haskoin-indexer --net btcreg --dir index --wallet --descriptors accounts.txt
Wallet mode follows only this account, and keeps the whole history of it:
  wpkh [0d434833/84h/1h/0h]
The node deletes each block once the indexer has read it.
An account with transactions that you add after this first sync needs the whole chain downloaded again: less than 1 MB, and as long as this first sync. An account never used can be added at any time.
Start the first sync with this account? [y/N] y
This machine has Bitcoin Core: /usr/local/bin/bitcoind. If you run a node of btcreg with it, the indexer uses that node only when asked: --node DIR does that, with the data folder of the node.
Without it, the indexer runs a node of its own, with its files in /home/u/index/node, on a new chain.
Run a node of its own? [y/N] y
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Opening the wallet index of 1 account in index.
Serving the wallet index on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:42489, its REST interface and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:37709, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
The wallet index has the node's chain: blocks 0 to 0. It follows the node.
```

The first question lists the accounts by their type and their origin. A
yes starts the first sync: the indexer reads each block of the node's
chain once, through the node's REST interface, and keeps what pays or
spends an address of the accounts. A no, or no answer, starts nothing
and writes nothing in the folder of the index, which can still take
either mode. `--yes` answers yes in advance, for a program with no
terminal: without it, such a program stops after the question, with a
line that names the option. `--yes` does not answer the question of a
node folder that holds the blocks of another ("The node of wallet
mode"). While the first sync runs, the indexer
writes how far it is every 30 seconds, and `/health` says it too, and
is not well (503) until the sync has ended. On
mainnet the node of the indexer has no block at a first start: it
downloads the chain, and the index reads each block as it comes. The
indexer says so (`The node downloads the chain: …`), then how far the
index has read every 30 seconds, and that the index has the node's
chain once the download is over. With `--node`, on a node of Bitcoin
mainnet that keeps its blocks, the first sync of three accounts read
980,000 blocks in 75 minutes, and the program held 745 MB of memory at
most (on 2026-12-11, on a machine of 24 cores; the index uses about one
of them for this work). On regtest, a node of a new chain has
no chain to download, and the index has its chain at once, as above.
haskoin-wallet does not sync with the indexer meanwhile: `hw sync` says
`The store at URL says it is not healthy: its index is N blocks behind
the chain it knows, …`, N being 0 at the very end, while the indexer
reads the node's mempool. Any question about addresses and transactions
is refused until the sync has ended ("What wallet mode answers"). At a
later start, once it has the node's chain, the indexer reads the node's
mempool, and `hw sync` says that the store `is still loading its
unconfirmed transactions` for that moment.

A new regtest chain has one block. A block mined to the first address of
the account shows in its balance, with the port of the RPC line above
(`bitcoin-cli` prints JSON, which is left out here):

```console
$ bitcoin-cli -regtest -datadir=index/node -rpcport=42489 createwallet w
$ bitcoin-cli -regtest -datadir=index/node -rpcport=42489 generatetoaddress 1 bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073
$ curl 'http://127.0.0.1:3000/address/balances?addresses=bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073'
[{"address":"bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073","confirmed":5000000000,"unconfirmed":0,"utxo":1,"txs":1,"received":5000000000}]
```

Ctrl-C stops the indexer, then its node:

```console
^CStopping.
Stopping the node, which writes its data to the drive first: this can take minutes.
The node has stopped.
Stopped.
```

A later start needs no option of wallet mode, and goes on from the last
block that the index read:

```console
$ haskoin-indexer --net btcreg --dir index
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Opening the wallet index of 1 account in index.
Serving the wallet index on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:42489, its REST interface and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:37709, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
The wallet index has the node's chain: blocks 0 to 1. It follows the node.
$ curl 'http://127.0.0.1:3000/address/balances?addresses=bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073'
[{"address":"bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073","confirmed":5000000000,"unconfirmed":0,"utxo":1,"txs":1,"received":5000000000}]
```

### Adding an account

A later start adds the accounts of `--descriptors` that the index does
not follow, after a question. The file may give the accounts of the
index again, in any form, beside the new ones. Here, on the index above,
`both.txt` gives its account and the first `pkh` account of the same
wallet, which no block paid:

```console
$ cat both.txt
wpkh([0d434833/84h/1h/0h]tpubDD7F3M2NNQsKm86zYcfCD8QeTCkYdn92knMsh6AVmro1qkSxbUwrK2QU3p2yysteUPBvFFfxZQQ3zZ8QgkxNC5pntKHL88RW9T8PdVbz53E/<0;1>/*)
pkh([0d434833/44h/1h/0h]tpubDCpmJuXSTGSqj7FF76maHntnD37P3yVbuePVvgRu6NhHZh4uk4LSDYDL4Fsrons99RwNeafoSCi28sa6C6MqVDVNr4X37Kh1A1bmZfm69gm/<0;1>/*)
$ haskoin-indexer --net btcreg --dir index --descriptors both.txt
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
The index follows this account:
  wpkh [0d434833/84h/1h/0h]
--descriptors adds this account:
  pkh [0d434833/44h/1h/0h]: the index lacks none of its history, and answers it whole at once.
Add this account? [y/N] y
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Opening the wallet index of 2 accounts in index.
Serving the wallet index on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:42489, its REST interface and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:37709, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
The wallet index has the node's chain: blocks 0 to 1. It follows the node.
```

A yes writes the accounts in the file `descriptors` of the index, after
the others: each later start follows them all, with or without
`--descriptors`. A no ends the program and changes nothing. Without a
terminal and without `--yes`, the indexer writes the question in its
log, with a line that says that it cannot ask, and goes on with the
accounts that it follows.

Before the question, the indexer looks for the addresses of each added
account among the fingerprints of the addresses that the blocks of the
index have paid. The newest blocks do not count: each start reads them
again, with every account. An account never used is answered whole at
once. An account that those blocks paid is answered too, but the index
lacks the payments of those blocks: it refuses each address that they
paid (`The address ADDRESS is refused: the index read a block that paid
it before it watched the address. …`), and the question says so, with
the command of a new first sync and what it costs on the node:

```
  pkh [0d434833/44h/1h/0h]: the index read blocks that paid this account before it followed it, and refuses the addresses that they paid until a new first sync.
Until a new first sync, hw cannot sync a portfolio that holds an account whose addresses are refused: it says that its network is not synced. The accounts that the index follows already are answered as before.
A new first sync makes them exact: start the indexer again with --new-sync. The node of the indexer deletes its blocks, and needs the whole chain downloaded again: less than 1 MB, and as long as the first sync.
```

`hw sync` then says `not synced` for the network of such a portfolio,
with the refusal, and ends with an error. A wallet of the accounts that
the index followed before syncs as before. A new first sync, at once or
later, reads the whole chain again with every account, and answers each
address ("A new first sync").

While a new first sync runs, an account with a past is not added in
place: the index cannot tell whether the sync has read the blocks that
paid it. The question offers to start the sync again from its first
block, with every account, and says what that costs on the node:

```
  pkh [0d434833/44h/1h/0h]: blocks that the index read paid this account, and the new first sync that runs cannot tell whether it has read them already.
To read their whole past, the new first sync starts again from its first block, with every account. The indexer reads the whole chain again from your node: less than 1 MB, a minute or less.
Until it ends, hw cannot sync this wallet: the indexer answers as during its first sync.
Add this account, and start the new first sync again? [y/N]
```

Only a yes at the terminal starts the sync again: `--yes` alone does
not, and `--yes` with `--new-sync` does. Without a terminal, the start
goes on with the accounts that the index follows. An account never used
is added in place during the sync, which reads its whole history.

An account cannot be removed from a wallet index. An account that stays
costs little: about 6 MB of memory, and a few MB on the drive. The node
learns nothing of the accounts, since the index reads whole blocks, and
the index answers an account only to a client that asks about its
addresses. For an account added by mistake, or an extended public key
that must leave the machine, start a new index of the other accounts in
another folder (`--dir`), which reads the whole chain, then delete the
folder of the old index, which holds the extended public key of each
account.

A later start whose `--descriptors` leaves out accounts that the index
follows goes on following them, and says so first. Here `accounts.txt`
gives the `wpkh` account alone, on the index of both accounts above:

```console
$ haskoin-indexer --net btcreg --dir index --descriptors accounts.txt
--descriptors leaves out this account, which the index follows:
  pkh [0d434833/44h/1h/0h]
The index goes on following it: an account cannot be removed from a wallet index. A new index of the other accounts, in another folder, leaves it out, and reads the whole chain.
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Opening the wallet index of 2 accounts in index.
Serving the wallet index on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:42489, its REST interface and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:37709, and reads its whole mempool.
The indexer has the node's mempool: 0 transactions.
The wallet index has the node's chain: blocks 0 to 1. It follows the node.
```

### What the folder of a wallet index holds

| File | What it holds |
|---|---|
| `wallet` | The mode of the folder: the network, the width of the fingerprints, the folder `wallet-N` in use, and whether its node still has to start with `-reindex` |
| `index-id` | The id of the index: 32 hex digits, chosen at random at the first start. The node file of its node names it |
| `wallet-N` | The wallet index: the accounts (its file `descriptors`, one descriptor a line with its checksum), the history of the accounts, the addresses that it watches, and the fingerprints of every address that the chain has paid. A new first sync writes `wallet-N+1`, then deletes `wallet-N` |
| `node` | The files of the node that the indexer runs, unless `--node-data` gives another folder |

The folder and its files are its owner's only (mode 700 and 600), as
`~/.hw`: they give every address of the wallet. On testnet4, at the end
of its first sync, the wallet index of two accounts with five
transactions took 71 MB, and one of 400 addresses with 103,451
transactions 127 MB. On Bitcoin mainnet, the wallet index of three
accounts took 7.42 GB at the end of its first sync. Most of it is the
set of fingerprints of the addresses that the chain has paid: 7.11 GB
on Bitcoin mainnet, where the chain has paid 1.58 billion addresses, so
about 36 bits for each fingerprint of the default width, 64 bits.

A copy of the folder, such as a backup that is restored or a move to
another drive, is the same index: its node, in the folder `node` or in
the folder of `--node-data`, notes the id of `index-id`, so the copy
runs that node with no question. Two copies cannot run one node at once:
the second is refused while the first runs. A copy without its folder
`node` runs a new node, which downloads the chain again.

### The node of wallet mode

The node that the indexer runs in wallet mode is the one of the whole
index ("The node that the indexer runs"), with three changes: it
deletes no block by itself (`prune=1`), and the indexer deletes the
blocks that it has read, behind its index; it serves the blocks through
its REST interface; and its cache of coins is 450 MiB. When the node
holds more than 8 GB of blocks that the index has not read yet, the
indexer turns the node's network off until it has read them, and on
again. It does the same with a node of `--node` that has `prune=1`. If
the indexer is killed (`kill -9`, or a crash) while it holds the
network of such a node of yours off, the node stays offline
until the indexer starts again, which turns the network on first, or
until the node restarts. A stop by Ctrl-C or `SIGTERM`, or on a failure,
turns it on before the program ends. Before the first start, the
indexer compares the free room with the peak that it expects of the
first sync:

| Network | The node | The wallet index |
|---|---|---|
| `btc` | 22 GB | 9 GB |
| `btctest4` | 2 GB | 1 GB |
| `bch` | 10 GB | 6 GB |
| `bchtest4` | 1 GB | 3 GB |

With `--node`, the drive of the index needs the room of the wallet index
only. The wallet index counts the outputs of its newest blocks, up to
243, in a file of its folder whose name is deleted at once, so that `ls`
does not show it: up to about 1.1 GB with blocks of 32 MB of Bitcoin
Cash, and 0.33 GB at most on Bitcoin. While the index is more than 4,032
blocks behind the node's best block, as in a first sync from a node that
has the chain, it keeps up to 531 of them, so that it writes its files
less often: up to about 2.4 GB on Bitcoin Cash, and 0.72 GB on Bitcoin,
which the table counts. A start deletes what a stop left of it.

The program maps that file into its memory. An error of the drive on
that file ends the program at once, with the signal `SIGBUS` and no
line of its own: a later start reads those blocks again from the node.

The folder of a node that holds the blocks of another, such as the node
of a whole index given with `--node-data`, can serve wallet mode: the
question before the first sync then says that the node will delete
them, and a later start asks a question of its own. Only an answer at a
terminal says yes to it, never `--yes`: on mainnet, those blocks took
days to download. Without a terminal, the start stops with the exit
code 1, after the question in its log, and deletes no block.

With `--node DIR`, wallet mode uses a node that you run. That node must
answer REST (`rest=1` in its `bitcoin.conf`), and either keep every
block or delete them only when asked (`prune=1`): a node with
`prune=550` or more deletes blocks that the indexer has not read yet,
and is refused. The indexer deletes the blocks of a node with `prune=1`
as it does with its own, and the first question says so. It never
deletes a block of a node that keeps them all. A node that Bitcoin Core
started from a snapshot of the unspent outputs (`loadtxoutset`) is
refused until it has validated the chain below the snapshot: it does
not hold those blocks before.

A node of `--node` with `prune=1` serves one wallet index. Each index
deletes the blocks that it has read, so a second index on the node would
lose the blocks that it has not read yet. Before the indexer deletes a
block of such a node, it writes the id of its index (the file `index-id`
of the folder of the index) in the file `indexer-wallet` of the node's
folder `DIR`, and it checks that file again before each deletion. A
start of another index on that node is refused with the exit code 1,
before its question. Of two first starts at the same moment, one claims
the node, and the other stops with the same sentence when its first sync
starts. A copy of the folder of the index has its id: while the index
runs on the node, a copy that starts there stops with the exit code 1,
before it changes the node, as two copies would each delete the blocks
that they have read. So does any other index while the index runs, also
after `indexer-wallet` was deleted: the running index locks the node's
folder. Only you free the node: delete `indexer-wallet` once
the index that it names is deleted, or follows another node. A node that
keeps its blocks serves any number of indexes, and the indexer writes
nothing in its folder.

The indexer deletes the blocks of a node with `prune=1` only when it can
write that file. The node's RPC must be on the loopback (`localhost`,
`127.0.0.1` or `::1`), the indexer must be able to write in `DIR`, and
`DIR` must be the node's data folder: the node must write its log there
(no `-debuglogfile` elsewhere). Otherwise the start is refused, with the
reason.

Each start, with either node, refuses a node of another network than
`--net`, by its block 0 and the name of its chain: with `--node`, before
any question and before any file of the index. This is not the refusal
of a folder of `--node-data` that holds the blocks of another network
("Its files"): that one reads the files of a folder before the indexer
starts its node there; this one asks a node that answers. The indexer
checks it again while it runs: when the node restarts, or another node
answers on its port, the indexer checks the node's network and its kind
as at a start, and stops on a node that a start refuses. It also stops
before it would prune, or turn off or on the network of, a node of
another network.

### What wallet mode answers

Wallet mode answers the routes of the whole index ("Routes"), with the
same JSON, for the addresses of its accounts: the balances, the
transactions and the unspent outputs, from the blocks and from the
mempool, and each transaction of the wallet. An address that no block
has paid is answered as never used, as the whole index answers it. Any
other address, transaction or block is refused, with the error of
haskoin-store for an error of the user and a sentence that says why: an
empty answer would tell haskoin-wallet that an address was never used,
and hide its coins. `POST /transactions` publishes through the node as
in the whole index. The id of a transaction that the node took is left
out of the answers, and not refused, until the indexer hears of the
transaction from the node, a moment later: haskoin-wallet asks for it
again until it is listed, as with haskoin-store.

Until its first sync has ended, and during a new first sync, the index
has not read every block of the node's chain, and an address whose
blocks it has not read would look never used. So wallet mode then
refuses every question about addresses and transactions, the
transactions of a block, and `POST /transactions`, from the first start
to the end of the sync, also after a stop and a later start:

```console
$ curl 'http://127.0.0.1:3000/address/balances?addresses=bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073'
{"error":"user-error","message":"The wallet index is in its first sync. The node downloads the chain: the wallet index reads each block that the node gets, and has the node's chain once the download ends. The wallet index has read blocks 0 to 1000 of 0 to 2000. It answers questions about addresses and transactions once it has the node's chain: /health says when."}
```

The sentence says how far the index has read of the node's best
header, and while the node downloads the chain, it says so (`The node
downloads the chain: …`). While a new first sync waits for a node of
yours, it says why, in the words of the log. The blocks that the index
has read are answered meanwhile. `/health` is not well (503) until the
sync has ended, whatever the height, and warns with the same sentence,
but for its last part: a client that waits until `/health` is well
never meets the refusal. haskoin-wallet asks `/health` before any other
question, so it does not sync until the sync has ended. A later start of an index whose sync has
ended answers at once, while it reads the blocks that came meanwhile, as
an index behind its node, which `/health` says.

Wallet mode listens on 127.0.0.1 only, and refuses `--host`: its
answers are those of one wallet, which no other machine may ask.

`--fingerprint-bits` sets the width of the fingerprints, at the first
start only. A fingerprint of an address that no block paid may be the
fingerprint of one that a block did: the indexer then refuses that
address, as one whose history it lacks. With 64 bits, this happens to
one address in 12 billion on mainnet of Bitcoin; each byte less makes it
256 times more likely, and takes 8 bits less a fingerprint.

### A new first sync

A new first sync reads the whole chain again, from its first block, in
the folder of the index. The index needs one when a line of the program
or a refusal of an address says so, as in these cases:

- The node's chain parted from the index's below the blocks that the
  index can undo: the 288 newest on a node that keeps its blocks, and
  those above the blocks that a pruned node has deleted. The program stops,
  with `The wallet index stopped. The node's chain parts from the
  index's above height HEIGHT, below the folds that the index can undo.
  …`. When the reorganisation replaced the block 100 below the last
  block that `hw` synced, `hw sync` refuses the indexer, as a server on
  another chain: after the new first sync, `hw sync --network NETWORK
  --new-chain` takes the new chain.
- A node of `--node` with `prune=1` deleted blocks that the index had
  not read: the program stops, with `The node has deleted its blocks
  below height HEIGHT, but the index has read the blocks up to height
  HEIGHT only: …`.
- An address is refused because `the index read a block that paid it
  before it watched the address`: the window of its chain had not
  reached it yet, or its account was added later ("Adding an
  account"). A warning of `/health` and a line of the log say how many
  addresses are refused.

Each of these lines ends with the command, and with what the sync costs
on the node: the node that the indexer runs downloads the whole chain
again; the index reads the whole chain again from a node of yours that
keeps its blocks; a node of yours with `prune=1` must be started again
with `-reindex`, which downloads the whole chain again, and the index
waits for it.

`--new-sync` starts one, at a later start, after a question.
On the node that the indexer runs, here on regtest:

```console
$ haskoin-indexer --net btcreg --dir index --new-sync
The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/local/bin/bitcoind.
A new first sync reads the whole chain again, from its first block, for this account:
  wpkh [0d434833/84h/1h/0h]
The node of the indexer deletes its blocks, and needs the whole chain downloaded again: less than 1 MB, and as long as the first sync.
Until it ends, hw cannot sync this wallet: the indexer answers as during its first sync.
Start a new first sync of this account? [y/N] y
Starting a new first sync of the wallet index in index/wallet-2.
The node of the indexer starts with -reindex: it deletes its blocks, and downloads the whole chain again.
Starting the node of the indexer, with its files in /home/u/index/node.
The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8).
Opening the wallet index of 1 account in index.
Serving the wallet index on 127.0.0.1:3000 with 4 cores.
It follows the node through its RPC at http://127.0.0.1:42489, its REST interface and its ZeroMQ notifications.
The indexer hears the node at tcp://127.0.0.1:37709, and reads its whole mempool.
The new first sync has read the node's whole chain, to height 1: it has ended.
The indexer has the node's mempool: 0 transactions.
The wallet index has the node's chain: blocks 0 to 1. It follows the node.
```

A yes writes a new wallet index, `wallet-2` here, beside the one in
use. It keeps the accounts, how far each chain of addresses is used,
the fingerprints of the addresses that the chain has paid, as links to
the same files, and the ids of the transactions that the index
answered; nothing else. A rewrite of the file `wallet` then
makes it the index in use, and the indexer deletes the one before. A
stop at any moment leaves one of the two whole: the next start deletes
the other.

The node that the indexer runs starts with `-reindex`, once: a stop of
the program or of the node during the download does not start it with
`-reindex` again. The indexer reads the blocks of a node of `--node`
that keeps them all again, and deletes none. A node of `--node` with
`prune=1` has deleted its old blocks, and the indexer never restarts
it: the indexer waits, and says `The node has deleted its blocks below
height HEIGHT, and the new first sync reads every block: start the node
again with -reindex, …` until you do.

While the sync runs, the routes refuse every question about addresses
and transactions, as during the first sync ("What wallet mode
answers"), and `hw sync` does not sync this wallet. The sync
ends once the index has the node's best block, the node has every block
of its headers, and the indexer has read the node's whole mempool. A
transaction that the index answered before, and that the sync found in
no block, is answered as gone from then on. If
the node's chain is shorter than the index's was, the sync waits for it,
says so in the log, and `/health` warns until it ends.

### Answers during a new first sync

hw cannot sync the wallet while its index runs a new first sync, which
takes as long as the first sync. To keep the answers meanwhile, a
second indexer does the sync in another folder while the first goes on
answering, then takes its place. That costs, for the time of the sync, a second index on
the drive, and a second node that downloads the whole chain, or a second
read of the blocks of a node of yours that keeps them. It works while
the first index answers: an account added with a past, or an address
refused for a payment far past the window. After a stop for a
reorganisation deeper than the index can undo, or for blocks that the
node deleted before the index read them, the first answers no more.

Here the index of the examples above is in `index` and answers on port
3000. The line `live` of the file `wallet` names the wallet index in
use, whose file `descriptors` holds every account. The second indexer
starts in a folder and on a port of its own, with those accounts and any
account to add, and asks the questions of a first start, whose lines
are left out here:

```console
$ grep live index/wallet
live wallet-1
$ haskoin-indexer --net btcreg --dir index-2 --port 3001 --wallet --descriptors index/wallet-1/descriptors
```

It runs a node of its own, beside the node of the first: the node that
the indexer runs keeps its files in the folder of its index, takes free
ports, and listens to no peer, so two of them run on one machine. hw
syncs through the first meanwhile, whose first sync has ended. The
second refuses every question about addresses and transactions until
its own has, and is ready when its `/health` answers 200, which hw
checks before each sync; then hw can sync through it:

```console
$ curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3001/health
200
$ hw setconfig --host btcreg=http://127.0.0.1:3001/
host-btcreg: http://127.0.0.1:3001/
Written to /home/u/.hw/config.toml
```

Then stop the first (Ctrl-C), and delete its folder, with its node:
`rm -r index`. Or, in place of `hw setconfig`, stop the first and start
the second on the port that hw names already: `haskoin-indexer --net
btcreg --dir index-2`.

A node of yours that keeps its blocks (no `prune` setting) serves both
indexers: give the second the `--node` and `--node-rpc` of the first. A node of yours
with `prune=1` has deleted the old blocks that the second reads, and
serves one wallet index only: the second is refused with `The node in
DIR deletes its blocks on request (prune=1), and serves the wallet index
ID: …`. Give the second a node of its own (no `--node`) or a node that
keeps its blocks. Once the first folder is deleted, delete the file
`indexer-wallet` in the folder of the pruned node, as that line says,
to free the node for another index.

## Options

| Option | Default | What it gives |
|---|---|---|
| `--net NAME` | `btc` | The network of the node, by the names of haskoin-store: `btc`, `btctest4` or `btcreg` for Bitcoin, `bch`, `bchtest4` or `bchreg` for Bitcoin Cash |
| `--node DIR` | the indexer runs a node of its own | The data folder, or the `-blocksdir`, of a node that you run: `--node ~/.bitcoin` for the default folder of Bitcoin Core and of Bitcoin Cash Node. The block files are in `DIR/blocks` for `btc` and `bch`, `DIR/testnet4/blocks` and `DIR/regtest/blocks` for the others. The indexer then starts and stops no node. Not with `--node-data` or `--bitcoind` |
| `--node-data DIR` | the folder `node` of the index | The data folder of the node that the indexer runs: 910 GB for mainnet of Bitcoin, and 254 GB for that of Bitcoin Cash, in December 2026 |
| `--bitcoind PATH` | the `bitcoind` of the `PATH`, or the one that the indexer downloads, after a question | The program of the node that the indexer runs: Bitcoin Core on Bitcoin, and Bitcoin Cash Node on Bitcoin Cash. The program of the other chain ends the indexer |
| `--dir DIR` | `~/.haskoin-indexer/NAME` | The folder of the index: 152 GB for mainnet in December 2026, and 68 GB more for a few minutes every 3 months, while the indexer joins its files. The node that the indexer runs keeps its files in its folder `node`, unless `--node-data` gives another. Its folder `follower` keeps what a start reads, for the next start: the program makes again what is missing in it. Each network has a folder of its own by default. A start refuses an index that was built from the files of another node or of another network, and leaves it as it is ("Messages") |
| `--temp DIR` | the folder of the index | The folder of the temporary files of the first build. A folder on another drive takes most of the writes away from the drive of the index. One build at a time uses a folder: "One indexer on a folder" |
| `--host ADDRESS` | `127.0.0.1` | The address to listen on: `*` for every address of the machine. Wallet mode refuses it |
| `--port PORT` | `3000` | The port to listen on, the one of haskoin-store |
| `--build-memory SIZE` | half of the memory available | The memory that the first build may use: bytes, or MiB and GiB with `M` and `G`, such as `8G` |
| `--build-cores N` | all the cores of the machine | The cores that the first build computes on, and the start of the server, which reads the node's newer blocks; at most those of the machine. Up to N more threads read the node's files ahead of the scan of the blocks: they wait for the drive, or copy from the cache of the system. The walk of the node's files at the start of the build and of the server reads 64 of them at once, whatever N, for the same reason. With 4, a build of the first 300 block files of mainnet used 4 cores at most, but 6.5 in the scan of the blocks |
| `--cores N` | `4` | The cores that answer requests and follow the node once the server listens, at most those of the machine |
| `--node-rpc URL` | `http://127.0.0.1:PORT`, with the cookie | With `--node` only: the RPC of the node that you run, `http://[USER:PASSWORD@]HOST[:PORT]`. PORT is 8332 for `btc` and `bch`, 48332 for `btctest4`, 28332 for `bchtest4`, and 18443 for `btcreg` and `bchreg`. Without a user, the indexer reads the cookie file of the node's data folder |
| `--block-timeout SECONDS` | `14400` | `/health` fails when the best block is older: 4 hours, as in haskoin-store |
| `--tx-timeout SECONDS` | `1800` | `/health` says that no transaction came for that long, but does not fail for it, as haskoin-store does |
| `--wallet` | the whole index | At the first start of an index, wallet mode: an index of the accounts of `--descriptors` only. A later start needs no option of wallet mode: "Wallet mode" |
| `--descriptors FILE` | | In wallet mode, the accounts: a file of output descriptors, one a line, or the file of `hw exportwallet`, that only its owner can read; `-` for the standard input. At the first start, and at a later one to add accounts: "Adding an account" |
| `--fingerprint-bits BITS` | `64` | At the first start of wallet mode, the width of the fingerprints of the addresses that the chain has paid: 48, 56, 64, 72, 80, 88 or 96 |
| `--yes` | | In wallet mode, answers yes to its questions, for a program with no terminal; not to the question of a node folder that holds the blocks of another, which only a terminal answers: "The node of wallet mode" |
| `--new-sync` | | In wallet mode, at a later start: a new first sync of the index in its folder, after a question: "A new first sync" |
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
with `+RTS -C0.02 -RTS` among its options, it runs with GHC's slice.

## Routes

The routes are those of haskoin-store that haskoin-wallet asks, with the
same parameters, the same JSON and the same errors. A route that takes a
list also takes it under `POST`, in a form
(`Content-Type: application/x-www-form-urlencoded`), as haskoin-store does.

| Route | Parameters |
|---|---|
| `GET /block/best` | `notx` |
| `GET /block/heights` | `heights`, `notx` |
| `GET /block/latest` | `notx` |
| `GET /transactions/block/HASH` | |
| `GET /transactions` | `txids` |
| `GET /transactions/raw` | `txids` |
| `GET /address/balances` | `addresses` |
| `GET /address/ADDRESS/transactions` | `limit`, `offset`, `height` |
| `GET /address/unspent` | `addresses`, `limit`, `offset`, `height` |
| `GET /health` | |
| `POST /transactions` | the transaction in hex, in the body |

Every answer joins the node's mempool to the chain, as haskoin-store
does: an unconfirmed transaction comes first in a list, the balance of an
address counts what the mempool pays it as unconfirmed, and an output that
the mempool spends is no longer unspent. A transaction that leaves the
mempool without a block, replaced or in conflict with a block, is gone
from the answers.

Two routes depend on the node:

- `POST /transactions` gives the transaction to the node
  (`sendrawtransaction`). It answers 202 with
  `{"txid":"…","message":"A full node took the transaction."}` when the
  node takes it, 400 with `A node refused the transaction: REASON` and the
  node's reason when it refuses it, and 500 when the node cannot be
  reached or is still loading at its start. A transaction that a block
  holds already gets 200 and its id,
  and does not go to the node.
- `GET /health` makes the checks of haskoin-store, and answers 503 when
  one fails: the best block at most 3 blocks below the node's best
  header; the best block at most `--block-timeout` old; at least one
  peer of the node. It also reports, as haskoin-store does, the age of
  the last transaction against `--tx-timeout` and the transactions still
  to read against 10,000, but these decide nothing. While the indexer
  cannot reach the node's RPC or hear its notifications, or reads its
  whole mempool, it counts no peer, and a warning in the answer says why.
  haskoin-wallet refuses a server whose health fails, so it does not
  sync with an indexer whose mempool may be stale. In wallet mode, the
  check of the blocks also fails, at any height, until the first sync
  of the index, or a new first sync, has ended, and a warning says how
  far the sync is ("What wallet mode answers").

The other routes of haskoin-store answer 404. The answers differ from those
of haskoin-store in a few cases, which `architecture.md` lists under
"Decisions for you", decision 4.

A client of another machine, which reaches the server when it listens with
`--host`, gets every answer of 1 KiB or more compressed with gzip when it
asks for gzip (`Accept-Encoding: gzip`), as haskoin-wallet does: the
answers of the sync of a wallet are 2.8 times smaller on average, and
arrive 2.3 to 2.6 times sooner through a link of 10 to 100 Mbit/s. A client
on this machine, through `127.0.0.1` or `::1`, gets every answer plain,
even when it asks for gzip: there the bytes cost nothing to send, and
compression would cost the server a fifth of the answers of the sync that
it gives a second. A proxy on this machine in front of the indexer, or a
tunnel to it, gets them plain too, and can compress them itself.
haskoin-store compresses every answer for every client that asks.

## Limits

| Limit | Value | Error |
|---|---|---|
| Items of a list when no `limit` is given | 100 | |
| Items of a list, also for `limit=0` | 200,000 | |
| `offset` | 50,000 at most | 400, `offset exceeded: 50001 > 50000` |
| Addresses of a request, and heights of `/block/heights?notx=true` | 200,000 | 400, `Too many values for parameter addresses: 200001 > 200000` |
| Ids of `/transactions` and of `/transactions/raw`, and heights of `/block/heights` with the ids of the transactions | 5,000 | 400, as above |
| Bytes of a form | 16 MB: 80 for each of 200,000 items | 413, `request-too-large` |
| Bytes of a transaction to publish | 8,004,096: twice the longest transaction in hex, and 4,096 | 413 |
| Requests answered at once | 100 | A request that waits more than a second for its turn: 429, `{"error":"server-busy"}`, `Retry-After: 1` |

The first four are the defaults of haskoin-store. haskoin-store does not
bound the items that a request names.

Of the 100 requests answered at once, a request about one item (one
transaction, one address, a page of at most 100 items) runs as soon as
it is in. The others run in turns, as many as the server has cores
(`--cores`, 4 by default): a request about many items takes one turn,
and a huge one, about more than 5,000 items, as a page of a limit of 0,
takes two. A request that finds too few turns free waits for them in
the order in which the requests came: that wait gives no 429. Many large
requests at once cost more each on few cores, and they would take the
cores of the small ones: this keeps the time of an answer short under
load.

## Messages

The program prints these lines on its standard output:

| Line | When |
|---|---|
| `A node of NET has its files in DIR. …`, `A node of NET or of NET has its files in DIR: the files of these networks look the same. …`, `This machine has PROGRAM: PATH. …`, each with `Run a node of its own? [y/N]` | The indexer is about to start its first node, and a node of the network has its files in `~/.bitcoin`, or the `PATH` has a `bitcoind` of the program of the network: "What a start does" |
| `The bitcoind of the PATH, PATH, is PROGRAM VERSION, and --net NET is CHAIN: the indexer does not run it.`, `The bitcoind that the indexer downloaded, PATH, is …` | The indexer runs its node, and passes over a `bitcoind` of the other chain: "What a start does" |
| `The machine has no bitcoind of Bitcoin Core. The indexer can download Bitcoin Core 32.1 for its node: N MB, from URL. …`, `… of Bitcoin Cash Node. The indexer can download Bitcoin Cash Node 29.2.0 …`, `Download it? [Y/n]` | The indexer runs its node, and finds no `bitcoind` of the program of the network: "The Bitcoin Core that the indexer downloads", "The Bitcoin Cash Node that the indexer downloads" |
| `Downloading Bitcoin Core 32.1.`, `Downloading Bitcoin Cash Node 29.2.0.` | The answer was a yes, or the Enter key alone |
| `Downloaded N MB.` | The archive is on the drive, not checked yet |
| `Its SHA-256 is the one that the indexer holds for this archive: HASH.` | The archive is the one expected, and its `bitcoind` is kept |
| `The node of the indexer is PROGRAM VERSION, the bitcoind of --bitcoind: PATH.`, `… the bitcoind of the PATH: PATH.`, `… the bitcoind that the indexer downloaded: PATH.` | Each start with a node of the indexer: the program that it runs, as its `--version` names it |
| `The node of the indexer is the bitcoind of --bitcoind: PATH. It does not name itself PROGRAM: its --version says "LINE".`, `… its --version says nothing.` | The same, for a `bitcoind` that names neither program: the indexer runs it |
| `Starting the node of the indexer, with its files in DIR.` | The indexer starts its node |
| `The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI N).` | The indexer starts its node, confined: "What the node may reach". On a processor for which the indexer has no filter of Unix sockets, `… and read only there and in the folders of the system (Landlock ABI N). On this processor, the indexer has no filter of Unix sockets: through them, the node can still reach the services of this user's session.` |
| `The node of the indexer runs already, with its files in DIR: the indexer uses it.` | The node outlived an indexer that was killed |
| `The node is starting: WHAT` | The node loads its files before its RPC answers; WHAT is what the node says, such as `Verifying blocks…` |
| `The node downloads and checks the chain before the indexer builds its index: hours on mainnet, and days on a slow machine or line. A stop keeps what the node has.` | No index yet, and the node of the indexer does not have the chain |
| `The node has checked P% of the chain: blocks 0 to HEIGHT, and the headers to HEIGHT.` | A hundredth more of the first download |
| `The node has the chain: blocks 0 to HEIGHT.` | The first download is over |
| `Building the index in DIR from the block files in BLOCKS.` | The first start |
| `This takes a while. If the program stops, the next start goes on from the last step done.` | The first start |
| `Read the list of the node's blocks in TIME: the index takes blocks 0 to HEIGHT.` | The build has read where each block is |
| `The build may use N cores and SIZE GiB of memory.` | The build has read the machine |
| `The build reads the blocks again: the node's files no longer hold the chain that it read.` | A build that goes on finds another chain |
| `The build reads the blocks again: the node's files hold the blocks at other places.` | The node has written its files again |
| `The build reads the blocks again: a temporary file that a step needs is gone.` | A temporary file was deleted |
| `Step N of 4: WHAT.` | A step starts: `reading the blocks`, `finding the input that spends each output`, `sorting the ids of the transactions`, `sorting the addresses` |
| `Step N of 4: P%.` | A tenth more of a step is done, when the last line is 5 seconds old |
| `Step N of 4 done in TIME.` | A step is done |
| `The index is complete: blocks 0 to HEIGHT, in TIME.` | The build is done |
| `Opening the index and reading the node's newer blocks.` | Each start, after the build |
| `Serving blocks 0 to HEIGHT on ADDRESS:PORT with N cores.` | The server listens; HEIGHT is the best block of the node's files |
| `It follows the node through its RPC at URL and its ZeroMQ notifications.` | The server listens |
| `Stopping.` | A signal stops the program |
| `Stopping the node, which writes its data to the drive first: this can take minutes.` | The indexer stops its node |
| `The node has stopped.` | The node of the indexer has ended |
| `Stopped.` | The program ends after a signal |

It prints these on its standard error, and ends with the exit code 1:

| Line | Why |
|---|---|
| `Another indexer runs on this folder.` | Another indexer of this machine runs on the folder of the index: "One indexer on a folder" |
| `Another indexer runs the node in DIR: two indexers cannot share one node. Give this one another folder for its node with --node-data, or stop the other.` | Another indexer runs its node in the data folder of the node of this one |
| `Another indexer uses the folder DIR, as its index or for the temporary files of its first build, and two first builds in one folder delete each other's files. Give this one another folder with --temp, or start it when the other build is done.` | The folder of `--temp` is in use |
| `The indexer cannot use PATH, which keeps a second indexer off the folder DIR: WHY.` | The lock file of a folder cannot be made or opened, such as a file `lock` of another user, or a folder that cannot be made |
| `The indexer cannot lock the folder DIR: WHY. Nor can it lock PATH in its place: WHY. It does not start without a lock, which keeps a second indexer of this machine off the folder.` | Neither the filesystem of the folder nor the home folder can lock |
| `No block files in BLOCKS: give the data folder of a Bitcoin Core node of NET with --node.`, `… of a Bitcoin Cash Node node of NET with --node.` | No `blk*.dat` in the folder of the block files |
| `The bitcoind of --bitcoind, PATH, is PROGRAM VERSION, and --net NET is CHAIN: give the bitcoind of PROGRAM, or leave the option out, and the indexer finds or downloads one.` | `--bitcoind` names the program of the other chain ("What a start does") |
| `The node at URL is Bitcoin Cash Node VERSION, and --net NET is Bitcoin: give the data folder and the RPC of a node that runs Bitcoin Core.` | The node names itself Bitcoin Cash Node ("The version") |
| `The node at URL is Bitcoin Core VERSION, and --net NET is Bitcoin Cash: give the data folder and the RPC of a node that runs Bitcoin Cash Node.` | The node names itself Bitcoin Core, and the network is of Bitcoin Cash |
| `The block files in BLOCKS hold the chain of Bitcoin Cash: their block 478,559 is HASH, the first block of Bitcoin Cash after its split from Bitcoin, and --net btc is Bitcoin. Give the data folder of a node that runs Bitcoin Core.` | The files of the node hold the chain of Bitcoin Cash, whatever the node says of itself: at the first build, after `The build stopped: `, or at a start ("The version") |
| `The block files in BLOCKS do not hold the chain of Bitcoin Cash, which --net bch names: their block 478,559 is HASH, and the one of Bitcoin Cash is HASH, its first block after its split from Bitcoin. Give the data folder of a node that runs Bitcoin Cash Node.` | The same for `--net bch` on the files of Bitcoin |
| `The option --node-rpc is wrong: WHY.` | The address of the RPC cannot be read |
| `The options --node and --node-data cannot be given together: …`, `The options --node and --bitcoind cannot be given together: …` | `--node` names a node that you run, and the other option is for the node that the indexer runs |
| `The option --node-rpc needs --node DIR: …` | The indexer reaches the node that it runs with no option |
| `Nothing was started. To use your node, start the indexer with --node DIR.`, with the folder of the node, or with `, the data folder of the node.` when the indexer does not know it | The answer to `Run a node of its own? [y/N]` was not a yes |
| `A node of NET has its files in DIR, and the indexer cannot ask whether to use it: its standard input is not a terminal. Give --node DIR to use that node, or --node-data DIR to have the indexer run a node of its own in DIR.`, `A node of NET or of NET has its files in DIR, and …` | The indexer would ask about the files in `~/.bitcoin`, and has no terminal |
| `This machine has PROGRAM, PATH, and the indexer cannot ask whether you run a node of NET with it: its standard input is not a terminal. Give --node DIR to use a node that you run, with its data folder, or --node-data DIR to have the indexer run a node of its own in DIR.` | The indexer would ask about the `bitcoind` of the `PATH`, and has no terminal |
| `The drive of DIR has N GB free. …`, `The drive of DIR has N GB free, and …` | The drive is too small for the node of the indexer, for the first build, or for both: "Room on the drive" |
| `The option --bitcoind names no program that this user can run: PATH.` | No such file, or a file that is no program |
| `Nothing was downloaded. Install Bitcoin Core 32.1 yourself, and give its program with --bitcoind PATH.`, `… Install Bitcoin Cash Node 29.2.0 yourself, …` | The answer to `Download it? [Y/n]` was not a yes |
| `The machine has no bitcoind of Bitcoin Core, and the indexer cannot ask whether to download Bitcoin Core 32.1: its standard input is not a terminal. Start the indexer once in a terminal to answer, or install Bitcoin Core 32.1 yourself and give its program with --bitcoind PATH.`, the same for Bitcoin Cash Node 29.2.0 | The indexer would ask before a download, and has no terminal |
| `The indexer knows no archive of Bitcoin Core 32.1 for this machine (ARCH). Install Bitcoin Core 32.1 yourself, and give its program with --bitcoind PATH.`, the same for Bitcoin Cash Node 29.2.0 | The machine has no `bitcoind` of the program, and is not x86-64, 64-bit ARM or 64-bit RISC-V for Bitcoin Core, or not x86-64 or 64-bit ARM for Bitcoin Cash Node |
| `The archive of Bitcoin Core cannot be downloaded from URL: WHY. Install Bitcoin Core yourself and give its program with --bitcoind PATH, or try again.`, the same for Bitcoin Cash Node | The download failed |
| `The archive from URL has the SHA-256 FOUND, and the indexer holds EXPECTED for it: it is not the release that the indexer knows. Nothing of it was kept.` | The archive is not the one that the indexer expects: "The Bitcoin Core that the indexer downloads", "The Bitcoin Cash Node that the indexer downloads" |
| `The archive from URL has the right SHA-256, but the indexer cannot take bitcoind out of it: WHY.` | The archive cannot be read |
| `The indexer cannot write PATH: WHY.` | The folder of the program that the indexer downloads cannot be written |
| `The indexer cannot run PATH: WHY.` | The program `bitcoind` cannot be started |
| `The indexer cannot run PATH: it cannot be confined: STEP failed (WHY). To run a node yourself instead, give its folder with --node.` | The system has Landlock, and refuses a step of the confinement of the node: "What the node may reach". STEP is a call of the system, such as `landlock_restrict_self`, or `the rule of PATH` |
| `The indexer cannot use the folder DIR for its node: WHY.` | The data folder of the node cannot be made |
| `The folder DIR holds the blocks of a node of another network, in BLOCKS, and none of NET. The indexer runs its node of NET in a folder of that network only: give it another folder with --node-data.` | The data folder of the node that the indexer runs, as `--node-data` gives it most often, is the folder of a node of another network: "Its files" |
| `The node refuses every call of the indexer: its release of Bitcoin Cash Node is past its date of expiry, and the indexer cannot build its index without it. Give the indexer the bitcoind of a newer release with --bitcoind PATH, or update the indexer, whose newer releases download a newer Bitcoin Cash Node.` | The node of the indexer is past its date of expiry at a first start, before it has the chain; the indexer stops it first |
| `The node ended as it started, and said: LINE` | The node of the indexer ended before its RPC answered; LINE is the last that it wrote, such as `Error: Cannot obtain a lock on directory DIR. Bitcoin Core is probably already running.` |
| `The build stopped: WHY.` | The first build failed; WHY says how |
| `Cannot open the index: WHY.` | A file of the index is missing or does not match the manifest |
| `Cannot open the index: The node's files do not hold the last settled block at its place, in file N at byte B: WHY. The index was built from the files of another node or of another network, or the node was reindexed after the build. Give the folder of this node's index with --dir, or a new folder, where the indexer builds one.` | `--dir` names the index of another node, or of another network, such as an index of `btcreg` given to a start with `--net bchreg`; or the node was reindexed ("A reindex of the node"). The indexer does not change the index |
| `The index in DIR is not one of the network NET: its first block is another.` | The index was built for another network |
| `Cannot follow the chain: WHY` | The follower cannot go on, at the start or while it serves; the server stops first |
| `Cannot serve on ADDRESS:PORT: WHY.` | The address or the port cannot be used |

It writes these lines on its standard error, at its start and while it
serves, but goes on:

| Line | When |
|---|---|
| `The node is not confined: this system does not give Landlock (WHY), and the node may read and write every file of this user.` | The indexer starts its node on a system without Landlock: "What the node may reach". WHY is the system's reason, or `a filter of system calls ends a process that asks for it` |
| `The filesystem of DIR cannot lock: WHY. The indexer locks PATH in its place, which keeps a second indexer of this machine off the folder, and not one of another machine.` | The folder is on a filesystem that cannot lock: the indexer locks a file of `~/.haskoin-indexer/locks` only ("One indexer on a folder") |
| `The indexer cannot lock PATH: WHY. It locks the folder DIR by its own lock file only, which keeps a second indexer of this machine off the folder while that filesystem can lock.` | The home folder cannot hold the lock files |
| `The node is Bitcoin Core VERSION, and the indexer is checked against Bitcoin Core 32.1 only. It goes on, but another version can change the formats of the block and undo files, which are internal to Bitcoin Core: the index could be wrong, or the indexer could stop on files that it cannot read.` | The node is another release than 32.1 ("The version"). Once for each version that the node gives |
| `The node names itself AGENT, which is not Bitcoin Core, and the indexer is checked against Bitcoin Core 32.1 only. It goes on, but another node can write its block and undo files in other formats: the index could be wrong, or the indexer could stop on files that it cannot read.` | The user agent of the node has another name than `Satoshi`, or a second part, such as `/Satoshi:32.1.0/Knots:20251110/`: Bitcoin Core gives one part, such as `/Satoshi:32.1.0/` |
| `The node is Bitcoin Cash Node VERSION, and the indexer is checked against Bitcoin Cash Node 29.2 only. …`, `The node names itself AGENT, which is not Bitcoin Cash Node, …` | The same on Bitcoin Cash: Bitcoin Cash Node gives `/Bitcoin Cash Node:29.2.0/`, and may add a comment in parentheses |

`Cannot follow the chain` ends the program for a reason that no later try
can mend. When WHY ends with `Build the index again.`, the node
reorganised deeper than the 100 blocks that the indexer keeps in memory,
or the node's files no longer hold the blocks of the index, as after a
reindex. `The build stopped: The manifest of the index is refused: the
index is in version N of the format of its files, and this indexer reads
version 1 only. Build the index again.` says that another version of the
indexer built the index, whose files this one cannot read. The indexer
does not delete its index by itself: to build it again, delete the
folder of the index, or give another with `--dir`, and start the
indexer. For other reasons, such as files of the node that were
replaced, a new start checks the files again.

While it serves, it writes these lines on its standard error:

| Line | When |
|---|---|
| `Block HEIGHT joined the chain.`, `Blocks FIRST to LAST joined the chain.` | The node's files hold new blocks of the best chain |
| `Blocks FIRST to LAST left the chain.` | The node reorganised: these blocks are no longer in the best chain |
| `The blocks up to HEIGHT are settled in the files of the index.` | The indexer wrote 144 blocks from memory into its files, about once a day |
| `The base and recent files of the index are joined into new base files, up to block HEIGHT.` | The files that the daily writes made grew to 2 GiB, and the indexer joined them into its large files, which it wrote again: see `--dir` for the room it takes |
| `The base and recent files of the index are not joined: the join needs N GB on the drive, and N GB are free. The index goes on with its recent files, and the join is tried again after the next fold.` | The drive has not the room for a second copy of the large files of the index and 1 GiB more. The indexer answers as before, and its daily writes take a little longer each day |
| `The indexer cannot join its base and recent files now, and tries again after the next fold: WHY` | The join failed, such as on a read that the system refused; it deleted what it wrote, and the indexer answers as before |
| `The indexer cannot follow the chain now, and tries again later: WHY` | A failure that may pass, such as a read that the system refused; the indexer tries again a minute later, and answers from the blocks it has meanwhile |
| `The node stopped by itself, and said: LINE. The indexer starts it again in N s.` | The node of the indexer ended while the indexer served; `, and said: LINE` is left out when the node wrote nothing |
| `The node did not start: WHY The indexer tries again in N s.` | The program of the node could not be started again |
| `The indexer has started the node again.` | The node of the indexer runs again |
| `The indexer hears the node at ADDRESS, and reads its whole mempool.`, on Bitcoin Cash `The indexer hears the node at ADDRESS, and compares its whole mempool with the node's.` | The indexer subscribed to the node's notifications: at the start, and when the connection comes back |
| `The indexer has the node's mempool: N transactions.` | The whole mempool is read, or compared on Bitcoin Cash. `1 transaction.` for one. `, and N that spend outputs that it does not have.` ends the line when some transactions spend an output that neither the index nor the mempool holds: they are left out |
| `The indexer reads the node's whole mempool again: WHY.` | On Bitcoin: a message of the node was lost, or cannot be read, or the RPC did not give what a message announced |
| `Messages of the node were lost, and the indexer compares its whole mempool with the node's. The node keeps 1,000 messages at most, so this is expected at each block of more than 1,000 transactions: the log does not say it again until the indexer connects to the node again.` | On Bitcoin Cash: the counter of a message shows that some were lost. Normal operation: `/health` does not fail for it ("The mempool of Bitcoin Cash") |
| `The indexer compares its whole mempool with the node's again: WHY.` | On Bitcoin Cash: the outputs that new transactions spend could not be read |
| `The transactions of the node's mempool could not be read, and are read again in 5 seconds: WHY` | The RPC failed while the indexer read the whole mempool |
| `The outputs that transactions of the mempool spend could not be read: WHY` | A file of the index failed while the indexer read the whole mempool: those transactions are left out |
| `The node publishes no ZeroMQ sequence notifications, …` | The node's `bitcoin.conf` lacks the line `zmqpubsequence=tcp://127.0.0.1:28332`, or has it and another program holds the port: Bitcoin Core then starts without the notifications, and its log has no error about it. The line says to add the line, or to give it another port or stop that program, and to start the node again; meanwhile the indexer looks at the node's files every 5 seconds and has no mempool |
| `The node does not publish the ZeroMQ notifications hashtx and hashblock on one address, which bring the indexer its new transactions and blocks: set the lines zmqpubhashtx=tcp://127.0.0.1:28342 and zmqpubhashblock=tcp://127.0.0.1:28342 in the node's bitcoin.conf, and start the node again. Until then the indexer follows the node's block files every 5 seconds, and compares its mempool with the node's every 30 seconds.` | On Bitcoin Cash: the node publishes neither. When it publishes one, or each on its own address, the line names the one to set: `set the line zmqpubhashblock=ADDRESS`, with the address of the other |
| `The hashtx and hashblock notifications of the node cannot be heard: WHY. …` | On Bitcoin Cash: the node closed the connection, as when it stops, or names an address that the indexer cannot reach; it tries again every 5 seconds |
| `The node refuses every call of the indexer: its release of Bitcoin Cash Node is past its date of expiry. Update the node. Until the node answers again, the indexer follows no new block or transaction, and answers from those that it saw last.` | The node's release expired ("The date of expiry of Bitcoin Cash Node"). With the node of the indexer, `Give the indexer the bitcoind of a newer release with --bitcoind PATH, or update the indexer, whose newer releases download a newer Bitcoin Cash Node.` replaces `Update the node.`, here and in the two lines below |
| `The node's release of Bitcoin Cash Node expires in N days, on DATE at HH:MM UTC: update the node before then. After that date the node refuses the calls of the indexer, which then answers from the last state that it saw, and /health fails.` | Once a day, from 30 days before the date; `in 1 day`, `in less than a day` at the end |
| `The node's release of Bitcoin Cash Node expired on DATE at HH:MM UTC, and may be out of consensus with the network: update the node.` | Once a day, when the node still answers after its date, as when it runs with `expire=0` |
| `The RPC of the node at URL cannot be reached: WHY. Until it answers, …` | The node is stopped, or its RPC is elsewhere: see `--node-rpc`. Another reason may replace the first sentence: the cookie file cannot be read, or the node refused the credentials |
| `The sequence notifications of the node cannot be heard: WHY. …` | The node names an address of its notifications that the indexer cannot reach; it tries again every 5 seconds |
| `METHOD TARGET: WHY` | A request failed on the side of the server |

A request fails on the side of the server when a file of the index holds
what cannot be right: the client gets a server error, which names no
file. A transaction to publish is another case: `POST /transactions:
cannot publish transaction TXID: The RPC of the node at URL cannot be
reached: Connection refused.`

The lines on the node are the warnings of `/health` too, without their
last period, while the trouble lasts. Each is written once when the trouble begins, and the
indexer mends it by itself: it connects again, reads the whole mempool,
and writes the line `The indexer hears the node at ADDRESS, and reads its
whole mempool.`, or on Bitcoin Cash `…, and compares its whole mempool
with the node's.`

In wallet mode ("Wallet mode"), the program prints these lines, beside
those of its node:

| Line | When |
|---|---|
| `Wallet mode follows only this account, and keeps the whole history of it: …`, with `Start the first sync with this account? [y/N]`, or `these N accounts` | The first start of wallet mode: the accounts, and what adding one later costs |
| `The folder DIR holds …. The node in DIR keeps SIZE of blocks. …`, with `Run the node of wallet mode in this folder? [y/N]` | A later start, on a folder of a node that holds the blocks of another, such as the node of a whole index. At the first start, the same two lines are part of the first question. Only an answer at the terminal says yes to either, not `--yes` |
| `--descriptors leaves out this account, which the index follows: …`, or `these N accounts` | A later start whose `--descriptors` leaves out accounts that the index follows: it goes on following them ("Adding an account") |
| `The index follows this account: …`, `--descriptors adds this account: …`, with `Add this account? [y/N]`, or `these N accounts` | A later start names accounts that the index does not follow: "Adding an account" |
| `The indexer cannot ask whether to add these accounts and start the new first sync again: its standard input is not a terminal. It goes on with the accounts that it follows. …` | While a new first sync runs, a start that adds an account with a past, with no terminal and without `--new-sync` |
| `The indexer cannot ask whether to add these accounts: its standard input is not a terminal. It goes on with the accounts that it follows. …` | After that question, with no terminal and no `--yes` |
| `The option --yes says yes: the first sync starts.`, `The option --yes says yes: the new first sync starts.`, `The option --yes says yes: the accounts are added.` | `--yes` answered a question |
| `A new first sync reads the whole chain again, from its first block, for …`, with `Start a new first sync of this account? [y/N]`, or `these N accounts` | `--new-sync`: the accounts, and what the sync costs on the node |
| `Starting a new first sync of the wallet index in DIR.` | After a yes to that question |
| `Cannot start a new first sync in DIR: its drive has N MB free, and the start of the sync writes N MB there. Nothing was changed: free some room, then start the indexer again.` | The drive of the index lacks the room that the start of the sync writes: its frozen lines, keys and ids. It is checked before the first write |
| `Cannot start a new first sync in DIR: the drive is full. Nothing was changed, and the next start deletes what was written: …` | A write of the start failed all the same, as when another program filled the drive. The index before stays live |
| `The node of the indexer starts with -reindex: it deletes its blocks, and downloads the whole chain again.` | A new first sync, on the node that the indexer runs, until the node answers |
| `Deleted DIR, a folder of the wallet index that it no longer uses.` | A start after a stop in the middle of the start of a new first sync |
| `Opening the wallet index of N accounts in DIR.` | Each start, once the node answers |
| `Serving the wallet index on ADDRESS:PORT with N cores.` | The server listens |
| `It follows the node through its RPC at URL, its REST interface and its ZeroMQ notifications.` | The server listens |
| `The wallet index reads the node's chain: blocks 0 to HEIGHT.`, `The wallet index has read blocks 0 to HEIGHT of 0 to HEIGHT.` | The first sync, or a later start that the node passed: when the node's height is known, then every 30 seconds at most. Also while the node downloads the chain, every 30 seconds at most |
| `The node downloads the chain: the wallet index reads each block that the node gets, and has the node's chain once the download ends.` | The index is at the node's best block, but the node is in its first download, or has headers more than 3 blocks above the index, as at a first start on the node of the indexer: until the download ends |
| `The wallet index has the node's chain: blocks 0 to HEIGHT. It follows the node.` | The index has read the node's best block, and the node does not download the chain; at a first start, once the first sync has ended and the routes answer |
| `The node is behind the index (its height HEIGHT, the index's HEIGHT). The index waits for it.` | Before the index has the node's chain: the node's chain has less work than the index's up to its last fold, as after a reindex (the same line below). The second height is that of the newest block of the index |
| `The node has deleted its blocks below height HEIGHT, and the new first sync reads every block: start the node again with -reindex, which downloads them again. The index waits for it.` | A new first sync, on a node of `--node` with `prune=1` |
| `The node's REST and its RPC disagree. … The index stays where it is, and asks the node again after a pause.` | The node's REST interface gives at a height another block than its RPC names there, or its chain ends or turns below the RPC's best block, under the same best block twice in a row: a broken node, or a proxy between the indexer and the node. The index connects only the blocks that the RPC names, answers as it stands, and asks again every minute; `/health` warns meanwhile |
| `The node's RPC contradicts itself. … The index stays where it is, and asks the node again after a pause.` | The node's RPC names at the height of its best block another block than its best block, or no block at a height at or below it, under the same best block twice in a row: a broken node, or a proxy between the indexer and the node. The index answers as it stands, and asks again every minute; `/health` warns meanwhile |

Wallet mode ends with the exit code 1 after a line on its standard
error that says why it does not start, and what to do. Among them:

| Line | Why |
|---|---|
| `Nothing was started. The indexer starts the first sync after a yes.` | The answer to the first question was not a yes |
| `The indexer cannot ask whether to start the first sync of wallet mode: its standard input is not a terminal. …` | No terminal, and no `--yes` |
| `The indexer cannot ask whether to run its node in DIR, which holds …: its standard input is not a terminal. …` | No terminal, with or without `--yes`, on a folder of a node that holds the blocks of another: "The node of wallet mode" |
| `Wallet mode needs the accounts of the wallet at its first start: …` | `--wallet` with no `--descriptors` |
| `FILE is open to other users (mode MODE), and it holds the keys of the wallet: …` | The file of `--descriptors` is not its owner's only |
| `The folder DIR holds a whole index: wallet mode needs a folder of its own. Give another folder with --dir.` | `--wallet` on the folder of a whole index |
| `The folder DIR holds a wallet index, which does not take …` | An option of the whole index, on the folder of a wallet index |
| `Nothing was changed. Start without --descriptors to go on with the accounts that the index follows.` | The answer to the question of added accounts was not a yes |
| `Nothing was changed. Start without --new-sync to go on with the index as it is.` | The answer to the question of a new first sync was not a yes |
| `The indexer cannot ask whether to start a new first sync: its standard input is not a terminal. …` | `--new-sync` with no terminal, and no `--yes` |
| `The first start of wallet mode reads the whole chain: --new-sync is for an index that has done so already. Start without it.` | `--new-sync` at the first start |
| `Wallet mode listens on 127.0.0.1 only, and --host is ADDRESS: …` | `--host` in wallet mode |
| `The drive of DIR has N GB free, and …` | The drive is too small for the first sync: "The node of wallet mode" |
| `The node started from a snapshot of the unspent outputs (loadtxoutset), and still validates the chain below the snapshot in the background: …` | A node of `--node` that has not validated its whole chain |
| `The node has deleted its blocks below height LOW, and the first sync of wallet mode reads every block: …` | The first start, on a node of `--node` with `prune=1` that has deleted blocks |
| `The node at URL follows the chain "NAME" (block 0: HASH), not the chain of --net NET, "NAME" (block 0: HASH). Give the indexer a node of NET (--node, --node-rpc), or give --net the network of that node.` | `--node-rpc` reaches a node of another network, such as a node of regtest for `--net btctest4` |

While it serves, wallet mode writes on its standard error the lines on
the node of the whole index, but for what it does about new blocks
meanwhile: it reads them through the node's RPC and REST interface, not
from the node's files. Where the whole index `follows the node's block
files every 5 seconds`, wallet mode `asks the node for its new blocks
every 5 seconds`, and while the RPC does not answer, it `follows no new
block`. It writes these lines too:

| Line | When |
|---|---|
| `The node is behind the index (its height HEIGHT, the index's HEIGHT). The index waits for it.` | The node's chain has less work than the index's up to its last fold. The index folds its blocks into its files 144 at a time, and keeps its newest 100 to 243 blocks apart (432 at a time and up to 531 while it is more than 4,032 blocks behind the node's best block): at the same difficulty, the node is then below the last folded block, 101 to 244 blocks or more below the newest block of the index, by the blocks that came since the last fold. This comes after a reindex, an `invalidateblock` of an older block, or a start of the node from an older copy of its folder. A node closer below is not waited for: the index undoes its blocks above the node's best block (the next line), and reads the node's blocks again as they come. While it waits, the routes answer from the index, without the mempool, and leave out a transaction of the node's mempool asked by its id, as one that they do not know. `hw sync` then shows the confirmed balance, and a pending transaction that spends an unconfirmed one as in conflict, until the node is level again. The second height is that of the newest block of the index |
| `N blocks left the index's chain, at heights FROM to TO: the node's best block is now HASH, at height HEIGHT.` | A step undid blocks of the index: at a reorganisation of the node, or when the node went below the newest block of the index, as after an `invalidateblock`. With one block: `1 block left the index's chain, at height TO: …`. The whole index writes `Blocks FIRST to LAST left the chain.` then |
| `The node of --node prunes on request (prune=1): the indexer deletes the node's blocks that the index has read and folded.` | Each start with a node of `--node` that has `prune=1`, and a restart of the node under a running program, with `prune=1`, after it kept its blocks |
| `The node holds more than 8000000000 bytes of blocks that the index has not read: the indexer turns the node's network off until it has read them.` | A node that the indexer prunes, its own or one of `--node` with `prune=1`, downloads blocks faster than the index reads them ("The node of wallet mode") |
| `The index has read every block that the node has: the indexer turns the node's network on again.` | The index has read the blocks that the node holds, after the line above |
| `The indexer turned the node's network on again: it had turned it off before it stopped.` | A start after the indexer was killed while it held the node's network off |
| `The block at height H could not be read. WHY` | A block that the node's REST interface gave is not the block asked, or does not match its header, or the scanner refuses it, or the connection failed: the indexer reads it again a minute later |
| `The wallet index follows the node.` | The node is level with the index again, or its REST and RPC agree again |
| `The address ADDRESS is refused: the index read a block that paid it before it watched the address. A new first sync makes the index exact again: start the indexer again with --new-sync. …`, `The addresses ADDRESS, ADDRESS are refused: …`, `N addresses are refused, among them ADDRESS, ADDRESS, ADDRESS: …` | Once the index has the node's chain, at each start, and each time that more addresses are refused: their account was added with a past, or a payment was far past the window of its chain. The line names the addresses refused since the last, three at most. Its end says what the sync costs on each kind of node, as the warning of `/health` does |
| `The node's REST and its RPC disagree. … The index stays where it is, and asks the node again after a pause.` | The node's REST interface gives at a height another block than its RPC names there, or its chain ends or turns below the RPC's best block, under the same best block twice in a row: a broken node, or a proxy between the indexer and the node. The index connects only the blocks that the RPC names, answers as it stands, and asks again every minute; `/health` warns meanwhile |
| `The node's RPC contradicts itself. … The index stays where it is, and asks the node again after a pause.` | The node's RPC names at the height of its best block another block than its best block, or no block at a height at or below it, under the same best block twice in a row: a broken node, or a proxy between the indexer and the node. The index answers as it stands, and asks again every minute; `/health` warns meanwhile |
| `The node restarted, or another node answers in its place: the indexer checks its network and its kind again, as at a start.` | The node's uptime grew otherwise than the time since the last look; also after the computer slept. A node that a start refuses then stops wallet mode, with the line of the start. Else the indexer looks at the node every 5 seconds, until two looks in a row find the same best block: the notifications may come from another node than the one that answers |
| `The wallet index stopped. WHY` | The follower cannot go on; the server stops first |
| `The wallet index stopped. The node's chain parts from the index's above height HEIGHT, below the folds that the index can undo. The index needs a new first sync: start the indexer again with --new-sync: …` | The node reorganised its chain deeper than the index can undo: "A new first sync". The end of the line says what the sync costs on this node. The program ends with the exit code 1, and each start after it stops with the same line until a new first sync |
| `The wallet index stopped. The node deleted the block at height H: WORDS. The index has not read it, and needs a new first sync: start the indexer again with --new-sync: …` | The node deleted a block that the index has not read yet, by a `pruneblockchain` of another program or by hand: the indexer deletes only blocks that the index has read. The program ends with the exit code 1 |
| `The wallet index stopped. The node has deleted its blocks below height LOW, but the index has read the blocks up to height HEIGHT only: …` | A later start, or a restart of the node under a running program, after the node deleted blocks that the index had not read. The program ends with the exit code 1 |
| `The wallet index stopped. A copy of this wallet index runs on the node in DIR: …` | A copy of the folder of the index started on a node of `--node` with `prune=1`, while the index runs on it: "The node of wallet mode". The program ends with the exit code 1 |
| `The wallet index stopped. Another wallet index runs on the node in DIR, or a copy of this one. …` | An index started on a node of `--node` with `prune=1` whose file `indexer-wallet` was deleted, while another index, or a copy, runs on it: "The node of wallet mode". The program ends with the exit code 1 |
| `The new first sync has read the node's whole chain, to height HEIGHT: it has ended.` | A new first sync has ended |
| `The new first sync has read the node's chain to height HEIGHT, below the height HEIGHT that the index before it had read: …` | A new first sync waits for the node's chain to reach the height of the index before it |
| `The new first sync has read the node's chain to height HEIGHT, and ends once it has read the node's best block, from a node that has every block of its headers, past its first download.` | A new first sync waits for the node's download |
| `The wallet index has read blocks 0 to HEIGHT of 0 to HEIGHT.` | A new first sync still waits for the reason that one of the two lines above said: every 30 seconds after it, as during the first sync, with the height of the node's best header |
