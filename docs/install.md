# Install

`haskoin-indexer` is built from its source, with [Stack]. The commands of
this page are for Debian and Ubuntu. Another system has the same things
under other names.

## What the build needs

```console
sudo apt install git g++ gcc libc6-dev libffi-dev libgmp-dev make xz-utils \
  gnupg netbase zlib1g-dev pkg-config libsecp256k1-dev
```

| Package | What it is for |
|---|---|
| `git` | Downloads the source of the indexer, and the packages that `stack.yaml` takes from GitHub |
| `g++` `gcc` `libc6-dev` `libffi-dev` `libgmp-dev` `make` `xz-utils` `gnupg` `netbase` | What Stack and the Haskell compiler need, as the [Stack site][Stack install] lists them. `gcc` also compiles the kernels in C of the indexer |
| `zlib1g-dev` | The zlib library, which reads the archive of a node that the indexer downloads |
| `libsecp256k1-dev` | The secp256k1 library of haskoin-core. The indexer needs its version 0.4.0 or later, with its modules `ellswift` and `recovery` |
| `pkg-config` | Tells the build where these libraries are |

`pkg-config --modversion libsecp256k1` prints the version of the secp256k1
library. Ubuntu 24.04 ships 0.2.0, which is too old; Ubuntu 26.04 ships
one that does. On a system that has an older one, build the library from
[its source][libsecp256k1], with these two modules:

```console
git clone https://github.com/bitcoin-core/secp256k1.git
cd secp256k1
./autogen.sh
./configure --enable-module-ellswift --enable-module-recovery
make
sudo make install
sudo ldconfig
```

`./autogen.sh` needs the packages `autoconf`, `automake` and `libtool`.
The library goes into `/usr/local/lib`, where `pkg-config` and the
system find it.

## Stack

Stack builds the indexer: it gets the Haskell compiler and every Haskell
package that the indexer uses. Install it one of three ways.

**With GHCup.** [GHCup] is the main installer of the Haskell tools, and it
installs Stack with them. It needs a few more packages:

```console
sudo apt install build-essential curl libncurses-dev
curl --proto '=https' --tlsv1.2 -sSf https://get-ghcup.haskell.org | sh
```

Run the second command as yourself, without `sudo`: GHCup installs
everything in your home directory. Its installer asks a few questions, and
the answer it proposes for each one is right for the indexer. With these
answers, it adds its directory `~/.ghcup/bin` to the `PATH` of your shell,
and it installs Stack so that Stack takes its compiler from GHCup. Then
open a new terminal, and check that `stack --version` prints a version.

**With the installer of Stack.** The [Stack site][Stack install] has this
installer for most Linux systems:

```console
curl -sSL https://get.haskellstack.org/ | sh
```

The installer runs `sudo`: it installs the packages Stack needs, and puts
`stack` in `/usr/local/bin`. This Stack downloads the compiler itself.

**With the package of your system.** Debian and Ubuntu have a package of
Stack, which can be an old Stack:

```console
sudo apt install haskell-stack
```

## Build and install

```console
git clone https://github.com/tzwierzbicki/haskoin-indexer.git
cd haskoin-indexer
stack build
stack test
stack install
```

The first `stack build` downloads the compiler and compiles every package
that the indexer uses, so it takes much longer than the next ones. The
build optimises every package (`-O2` in `stack.yaml`): time the indexer
with this build only.

`stack test` needs nothing more. Some tests run the indexer beside a
regtest node of Bitcoin Core, with the `bitcoind` of the `PATH`. Without
one, the tests download the release of Bitcoin Core that the indexer
downloads, once, into `~/.cache/haskoin-indexer-tests` (or
`$XDG_CACHE_HOME/haskoin-indexer-tests`), and use it at each later run.
When they cannot download it, such as with no network, `stack test`
skips them and reports them as pending, with the reason; with `CI=true`
in the environment, as on GitHub, they fail instead. The tests that need
the command `flock` are pending without it, and so are those of a kernel
in C that needs an instruction which the processor does not have.

## Put `haskoin-indexer` on your `PATH`

`stack install` copies `haskoin-indexer` to `~/.local/bin`. Open a new
terminal, and ask the indexer for its version:

```console
$ haskoin-indexer --version
haskoin-indexer 0.1.0
```

A shell that does not find `haskoin-indexer` has no `~/.local/bin` on its
`PATH`. On Debian and Ubuntu, a login adds that directory to the `PATH`
when the directory exists. So if `stack install` created it, log out and
log in again. On another system, or if the indexer is still not found,
add the directory for your shell, then open a new terminal.

**bash.**

```console
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
```

**zsh.**

```console
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

**fish.**

```console
fish_add_path ~/.local/bin
```

## What the indexer uses when it runs

| What | Package | What it is for |
|---|---|---|
| The secp256k1, zlib and GMP libraries | Installed with the packages of the build | The indexer loads them when it starts. A copy of the program does not start on a machine that lacks one of them |
| The certificates of the system | `ca-certificates` | The indexer checks with them the server from which it downloads Bitcoin Core or Bitcoin Cash Node: [The nodes that the indexer downloads](node-downloads.md) |
| Landlock, in Linux 5.13 or later | | The indexer confines the node that it runs. Without Landlock, the node runs unconfined, and the indexer says so: [What the node may reach](managed-node.md#what-the-node-may-reach) |
| A `bitcoind` | | None to install: the indexer downloads its node when the machine has none. To run your own node: [Configure a node that you run](own-node.md) |

A desktop system has the certificates already. A container or a minimal
system may not:

```console
sudo apt install ca-certificates
```

[Stack]: https://docs.haskellstack.org
[GHCup]: https://www.haskell.org/ghcup/
[Stack install]: https://docs.haskellstack.org/en/stable/install_and_upgrade/
[libsecp256k1]: https://github.com/bitcoin-core/secp256k1
