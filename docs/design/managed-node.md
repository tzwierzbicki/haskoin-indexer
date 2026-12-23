# The node that the indexer runs

By default the indexer runs its own node: of Bitcoin Core on the networks
of Bitcoin, and of Bitcoin Cash Node on those of Bitcoin Cash. `--node
DIR` names a node that the user runs instead. One design serves both
programs: what differs between them is data, in `Networks` (the arguments
of the chain, the room) and in `Release` (the archives). This section says
why, how, and what was rejected. The user documentation says what the user
sees: `docs/managed-node.md` and `docs/node-downloads.md`.

## The problem

The indexer needs a node on its machine, not pruned, with one line in its
`bitcoin.conf`, run by the same user. A user who only wants a wallet had
to install Bitcoin Core, configure it, wait for it, and keep it running
beside the indexer. The indexer can do all of that: it then is one
program to start and to stop.

Three things must not go wrong:

- **The node's files.** A node holds the chain in 900 GB of files that a
  hard stop can damage, and that take days to download again. The
  indexer must never kill its node, and never start two on one folder.
- **A node that the user has already.** A user with a node must not get a
  second one, and a second download of the chain, by leaving out an
  option.
- **The program that runs.** A `bitcoind` that the indexer downloads must
  be the one that the project published and signed. And it must be the
  program of the chain: Bitcoin Core and Bitcoin Cash Node are both
  `bitcoind`, keep their files in `~/.bitcoin`, and take most of the same
  options.

## The design

The code is in `Haskoin.Indexer.Managed`, and the program wires it
(`prepareNode` of `Haskoin.Indexer.Run.Node`, then each mode starts the node). Each module is pure where it can be:

| Module | What it does |
|---|---|
| `Choice` | pure: which node the options ask for, and whether to ask before the first start |
| `Room` | pure: the room that a network needs, and the sentence that refuses a drive |
| `Program` | pure: which program a `bitcoind` is, from its `--version`, and which one to run |
| `Release` | pure: the archives of Bitcoin Core 32.1 and of Bitcoin Cash Node 29.2.0, with their SHA-256 |
| `Archive` | pure: one file out of a tar archive |
| `Fetch` | input/output: the program found, or downloaded and checked |
| `Command` | pure: the arguments of the node |
| `Spawn` | input/output: the start of the node's process, in C, confined, and the wait for its end |
| `Confine` | pure, with its input/output apart: what the system gives to confine the node, the paths of its rule, and the line that says it |
| `Node` | input/output: the start, the watch and the stop of the node |
| `Sync` | input/output: the wait for the RPC and for the first download |

**The settings are arguments.** `nodeArguments` gives `bitcoind` every
setting that the indexer needs on its command line. Bitcoin Core takes an
argument before the same setting of `bitcoin.conf`, so the indexer writes
no file, and the user keeps a `bitcoin.conf` in the folder of the node for
the rest: the cache, a proxy. A `bitcoin.conf` with a password of the RPC,
another port, `prune=550`, `listen=1` or another place for the cookie
changes nothing of what the indexer set (tried on regtest); its `dbcache`
is used. `-rpcpassword=` is among the arguments because a node with a
password writes no cookie file, which is how the indexer reaches the RPC
(`InitRPCAuthentication` of `src/httprpc.cpp` in Bitcoin Core 32.1).

Three arguments differ on Bitcoin Cash Node 29.2.0, which takes every
other one of Bitcoin Core (tried on regtest). It has no `-chain`: it
reads `-regtest`, `-testnet`, `-testnet4`, `-scalenet` and `-chipnet`,
refuses two of them at once, and takes the command line before the
file for each (`GetChainName` of `src/util/system.cpp`). The indexer
gives all five, with `=1` for the network only, so that a line of the
user's `bitcoin.conf` can neither move the node to another chain nor
stop it with two chains. Without `-nowallet` it makes and loads a
wallet, which Bitcoin Core 32.1 does not, and which the indexer does not
use. It has no channel `sequence`: the indexer gives `-zmqpubhashtx` and
`-zmqpubhashblock` one port ("Following a node of Bitcoin Cash"), which
`indexer-node` keeps under the name `sequence`, so that the file has one
format for both programs.

**Free ports, kept.** The RPC and the notifications listen on two
ports that the indexer finds free, on `127.0.0.1`, so that the node runs
beside another node of the machine. The file `indexer-node` of the data
folder keeps them, and the next start takes the same ones while no
program listens on them: a user's `bitcoin-cli` keeps its port. The node
accepts no connection from outside (`-listen=0`), and so needs no port of
the network. The ZeroMQ channel could be a Unix socket, but the RPC of
Bitcoin Core has none: both are TCP.

**A child in its own session.** The node is a child process of the
indexer, started in a new session: a Ctrl-C in the terminal reaches the
indexer alone, which then stops the node in its turn, after the server
and the follower. `-daemon=1` would hide the process from the indexer,
which could then neither wait for it nor see it end.

**The start, in C.** One function in C, `haskoin_indexer_spawn` of
`cbits/haskoin_indexer_spawn.c`, starts the node of both modes (`Spawn`).
It forks, and the child sets every signal to its default action, empties
its mask of signals, opens a new session, takes `/dev/null` as its
standard input and `indexer-bitcoind.err` as its standard output and
error, closes every other descriptor (the lock of the folder of the index
too), and runs the program with `execv`. `execv` does not search the
`PATH`: the program that runs is the file that the indexer checked and
asked for its version. A failure before the program runs comes back
through a pipe, with its step and its error, in the message that the
`process` package gave before. The pipe ends when the exec closes the
descriptors, a moment before the kernel sets up the arguments of the
program, and `/proc/PID/cmdline` is empty until then, as for a zombie. The
indexer knows its node by these arguments, so the start answers only once
`/proc` gives them, or the program has ended: under load, a stop or a
check right after a start would take a node that runs for one that has
ended, and a stop would leave it running (at a load of 25 on 24 cores, 2
starts in 2000 read an empty `/proc/PID/cmdline`, which held the arguments
20 ms later).

The start is in C because wallet mode sets the death signal of Linux in
the child ("Driving the node"), which must happen between the fork and
the exec: the
`process` package has no hook there, and a fork in Haskell under the
threaded runtime may call there only what is safe after a fork in a
program with threads. One function for both modes keeps one start to
check.

The whole index starts its node with no death signal, and keeps its
takeover (below). The start in C differs from the `process` package in one
way: the node's standard input is `/dev/null`, where the package closed
it, so that the first file that the node opened took descriptor 0 (a pipe
of Bitcoin Core, `/dev/urandom` of Bitcoin Cash Node). Everything else is
the same (compared on regtest with both programs): the command line, the
output, the exit codes, the files, the stop and the takeover.

**The confinement.** The node talks to strangers on the network all day,
and runs as the user. A peer that finds a flaw of the node would get
every file of the user. So each start of the node, the first and those of
the watch, in both modes, confines it with two means of Linux that need
no privilege (`Confine`, and the steps in `haskoin_indexer_spawn`):

- **Landlock** gives the node a rule of paths: write in its folder, which
  holds its blocks too (`-datadir` and `-blocksdir`); read and run the
  folders of the system (`/usr`, `/lib`, `/lib32`, `/lib64`, `/libx32`,
  `/bin`, `/sbin`, and the stores `/nix/store` and `/gnu/store`, which
  hold the programs of NixOS and Guix System, `/bin/sh` among them, and
  no secret by design); read `/etc` and the file that `/etc/resolv.conf`
  leads to; write `/dev/null` and read `/dev/urandom` and `/dev/random`;
  run the program, and its loader, and read its libraries, wherever they
  are. The paths come from the running machine: the program as the system
  finds it, its loader from the segment `PT_INTERP` of its ELF header, its
  libraries from `LOADER --list PROGRAM`, which runs no code of the
  program, and a library outside the folders of the system gets a rule
  on the file alone. Only the names of the folders of the system are
  fixed, those of the Filesystem Hierarchy Standard and the two stores;
  one that a system lacks is left out. On ABI 6 (Linux 6.12) and later, Landlock also keeps
  the node from signalling a process outside its confinement, and from
  connecting to an abstract Unix socket outside it.
- **A filter of system calls** (seccomp) refuses `socket(AF_UNIX, …)` with
  `EACCES`. Up to ABI 8, Landlock does not restrict a connection to a
  Unix socket that has a path, and the bus of the user's session is one:
  through it, the user's service manager starts any command, outside the
  confinement (`systemd-run --user`). The filter closes that door on every
  kernel; on ABI 9 and later, Landlock closes it too
  (`LANDLOCK_ACCESS_FS_RESOLVE_UNIX`), and a kernel before ABI 9 gets a
  rule without that right. The filter checks the architecture of each
  call before its number, refuses the calls of x32 and of the 32-bit
  table, whose numbers differ, and `io_uring_setup`, since a ring makes
  sockets without the call `socket`. It allows `socketpair`, whose two
  ends reach nothing outside. It answers with an error, not a kill: the
  nodes make such a socket for the cache of names of the C library only,
  which answers the same without it. The build has a filter for x86-64,
  AArch64 and 64-bit RISC-V; on another processor, Landlock alone
  confines the node, and the line of the start says that the Unix
  sockets stay open.

Not confined: the network, which the node needs, to any port of its
peers; the memory and the processors; the run of `bitcoind --version`
that tells which program a file is, in a temporary folder, which talks to
no one. `/proc` and `/sys` are not in the rule: the nodes read there
extra seeds of their random numbers and the count of the processors, and
take the count from the process's own set of processors when the read is
refused. A node given with `--node` is the user's to start.

The child takes its steps in this order: the death signal, the standard
streams, then `PR_SET_NO_NEW_PRIVS`, `landlock_restrict_self` and the
filter, then it closes every other descriptor, the ruleset too, and runs
the program. Landlock and the filter need `PR_SET_NO_NEW_PRIVS` before
them, and keep it across the `execv`. The ruleset is made before the
fork, so a path that cannot be opened is reported with its index, and a
path that is not there is left out. The death signal comes from the
kernel, not from the parent, so the scope of signals does not stop it,
and the indexer may still send SIGTERM into the confinement.

Before each start, a probe asks the system, in a child whose signals are
blocked, so that a filter around the indexer that ends a process ends
the child, not the indexer. The probe makes the five calls of the
confinement: the question of the ABI, a ruleset, `PR_SET_NO_NEW_PRIVS`,
`landlock_restrict_self` and the filter. Then:

- **No Landlock** (the question fails, or ends the child): a kernel
  before 5.13 or built without it (`ENOSYS`), Landlock not turned on at
  boot (`EOPNOTSUPP`), or a filter around the indexer, as in a container,
  that refuses the question (`ENOSYS` from podman, `EPERM` from Docker)
  or ends the process that asks (`SIGSYS`). The node starts as before the
  confinement, and a warning says why: the user loses nothing that they
  had, and learns what they do not have.
- **Landlock, and a later call fails**, in the probe or at the start: the
  node does not start, and the line names the call, the reason and
  `--node`. A confinement that falls away on an error would be none, and
  such an error is a defect of the rule, or a filter that allows the
  question and refuses the rest, which the user should see.

**The stop.** The indexer sends SIGTERM, on which both programs stop as on
their command `stop`, also while it loads its files, and waits with no
limit. It never sends SIGKILL, and a second signal to the indexer does not
end the wait: only the first signal counts. A node that has ended already
is not stopped again. The thread that waits for the node's process learns
of its end later than `/proc` does: until that thread runs, the process is
a zombie, whose `/proc/PID/cmdline` is empty. So the stop looks at
`/proc/PID/cmdline` too: else it could send SIGTERM to a number of process
that the system has given to another program.

**Lines that nobody reads.** No line of the program ever stops what the
program does (`written` in `app/Lines.hs`): a line is for a reader, and a reader
that has left or sleeps must not stop the indexer, nor leave half of it
running. A line that its output refuses is lost, and one that its output
does not take within one second is given up. Only the failures of the
write are caught: any other failure is seen as before.

So the stop never depends on its lines. On a standard output whose reader
has ended, as `| tee` that the same Ctrl-C stopped, each line fails with a
broken pipe (GHC ignores SIGPIPE, so the write throws), and the failure is
lost: the server closes, the node gets SIGTERM with its wait, the stop
prints no error, and GHC ends the program with the code 0, as it ends a
program whose standard output has no reader. On an output that nothing
reads, as a full pipe whose reader sleeps, a line of the stop is given up:
the node stops, and only the end of the process waits for the reader, to
write the lines that wait in the buffer.

While the indexer serves, its log goes to the standard error. On a broken
standard error, each line of the log is lost: the follower follows the
node, the watch of the node starts a node that ended again, and a request
whose answer writes a line is answered. A failure of the follower still
closes the server, whatever its line does, and the program ends with the
code 1, or 78 for a damaged file of the index: an indexer that no longer
follows its node must not serve. On a
full standard error, the log gives a line up after one second, then gives
its lines up at once for 10 seconds before it tries again. Else a burst of
lines, as the blocks of a reorganisation, would hold the follower one
second for each line. A reader that sleeps so costs the follower one
second in eleven at most, and the lines of those seconds are lost. The
standard error writes a line in one write, so that a pipe takes it whole.
An indexer that stops when its log cannot be written was rejected: its
clients would lose their server because nobody reads a log, which is not a
failure of what they ask.

**One node, and the order of the stop.** The indexer runs one node at
most, in both modes (`Haskoin.Indexer.Managed.Nodes`). The node has an
RPC of its own, on its port and with the cookie of its folder
(`withLinkedNode`). It stops at the end of the scope of its start. One
signal so stops everything from the inside out, in the order of the
code: the server, with its five seconds; the follower, which closes the
index; the node of the index, with its wait. The end of a scope runs
whatever its inside threw, so a stop that throws does not skip the
stops outside it. A list of stops that the signal runs was rejected:
its thread would stop the node that the bracket of its start stops too,
the program could end before that thread had waited, and an end that is
not a signal would stop nothing. A node that never ends holds the
program until `kill -9`, which stops a node started with the death
signal; the next start takes the node of the whole index again. A
second node, for a new first sync beside the index that answers, is not
built: "A new first sync" says why.

**A node that outlived the indexer.** An indexer of the whole index that
is killed leaves its node running, which is the safe outcome for the
node's files. (A node of wallet mode ends with its indexer instead:
"Driving the node".) The
next start reads `indexer-node`, and takes the process as its node when
`/proc/PID/cmdline` still holds `-datadir=` with this folder: the system
gives a number of process again to another program. The path of the
folder is made canonical first, so that two spellings of one folder are
one node. When the test fails for a node that does run, the second
`bitcoind` finds the lock of the folder and ends, and the indexer ends
with its line.

**One indexer for a node.** The indexer locks the data folder of its node
with the file `indexer-lock` before it looks for a node that runs there
("One indexer on a folder"). Without it, two indexes whose nodes are in
one folder took the same node, and the first indexer that stopped
stopped the node of the other. A folder that is there is locked before
any question or download: a second indexer is refused before it
downloads a `bitcoind`. A folder that is not there is locked after the
questions of a first start, which ask whether it exists, so that a
start that ends at a question leaves no folder behind.

**One network in a node folder.** Bitcoin Core and Bitcoin Cash Node
keep the blocks of mainnet in `blocks` of the data folder, and those of
a test network in a subfolder of its name. `--net btctest4 --node-data`
on the folder of a node of mainnet would start a node of testnet4 there,
which reads the `bitcoin.conf` of that node, and write the node file of
the indexer, which notes one node only, at the root. A start of either
mode refuses a data folder that holds the blocks of another network and
none of its own (`otherNetworkBlocks`), whoever made it, before it
locks it or writes in it. A refusal rather than a question: such a
folder is a mistake of the option most often, and another folder costs
nothing.

**A node that ends.** At the start of the indexer, a node that ends
before its RPC answers ends the indexer, with the last line of the node's
standard error. Later, the indexer starts the node again after 5 seconds,
and after twice as long, up to a minute, for a node that ends within a
minute of its start. The follower needs nothing new: it already connects
again to a node that comes back ("The mempool and the node").

**The first download.** A first build takes the chain as the node's
files hold it, so the indexer waits until the node says that its first
download is over (`initialblockdownload` of `getblockchaininfo`), and
prints the node's own measure of its progress at each hundredth. A
regtest node says for ever that its first download goes on while its best
block is old, and has nothing to download: the wait is over at once for
it. Only a first build waits. With an index, the indexer serves while the
node catches up, and `/health` says how old its best block is.

**The question.** `firstStart` decides whether the indexer starts its
first node without a word. It asks when the folder of its node is not
there, no option asks for its node (`--node-data`, `--bitcoind`), and
the machine shows one of two signs of a node of the user: a node of the
network has block files in `~/.bitcoin`, or the `PATH` has a `bitcoind`
that is not the program of the other chain.
The second sign is the wider one. It holds for a node whose files the
indexer cannot find, such as one installed from a package, with its
files in `/var/lib/bitcoind` and another user, or one with a `-datadir`,
and for a node that is stopped. Its price is one question to a user who
installed Bitcoin Core for the indexer alone, and a stop at the first
start of a service on such a machine, until an option answers. A look at
the processes that run was the alternative: it misses a node that is
stopped, and adds only a node started by a path that is not on the
`PATH`. The first sign is kept because the indexer can then name the
folder to give. The indexer asks `Run a node of its own? [y/N]`, and
takes anything but a yes for a no. With no terminal it cannot ask, and
stops with the two options. The rule is the same on every network: a
second regtest node costs nothing, but a rule with an exception is
harder to tell.

The two chains share `~/.bitcoin`, so the first sign reads the magic
bytes of the first block file (`firstFileNetworks`). On testnet4 they
differ, and the files of the other chain are no sign. On mainnet and on
regtest, Bitcoin Cash Node writes the bytes of Bitcoin Core, and the
sign holds for both chains: the question then names both networks, and
`--node` with the wrong folder is refused later, by the check of the
block of the split ("The version" of `docs/own-node.md`). Telling them apart at
the question would read the files up to block 478,559, most of the
chain of mainnet, for one sentence.

**The room.** Before the first start of its node, the indexer refuses a
drive with less room than the network took when it was measured (`needOf`):
910 GB for the node of mainnet and 338 GB for the first build, and on
Bitcoin Cash 254 GB and 113 GB ("Room on the drive"). These are lower
bounds, which the chain outgrows: they refuse for
certain, and accept without a promise.

**The program.** The indexer takes `--bitcoind`, then the `bitcoind` of
the `PATH`, then the one that it downloaded before. It asks each one
`--version`, whose first line names the program and its release
(`identityOf` of `Program`), and runs no program of the other chain:
`--bitcoind` of the other chain ends the indexer, as the user's mistake,
and one of the `PATH` is passed over with a line, since a machine with a
node of each chain has one of them first on its `PATH`. A program that
names neither, such as a build of another project, runs with a line, as
before: the check of the node's version warns of it at its start. The
indexer asks in a temporary data folder of its folder of programs
(`~/.haskoin-indexer` for the program), which it deletes after, and not
in the folder of temporary files of the system, since a program that
embeds the indexer gives it every folder that it writes in:
Bitcoin Core 32.1 makes its data folder, `~/.bitcoin` by default, and
writes `settings.json` in it before it answers `--version`. Otherwise it asks
`Download it? [Y/n]`, with the address, the size, the place of the
program and the hash that it holds: a program that downloads another
program and runs it says so first. The Enter key alone is a yes, since a
user with no `bitcoind` who starts the indexer wants its node. An answer
that the indexer does not understand is a no, and a program with no
terminal downloads nothing: it ends with what to do. After a yes it
downloads the archive for the machine, of Bitcoin Core 32.1 from
`bitcoincore.org`, or of Bitcoin Cash Node 29.2.0 from the release of
the project on GitHub, where its download page links. It computes the
SHA-256 with its own kernel, and keeps `bitcoind` out of the archive only
when the hash is the one in `Release`. It keeps the program in
`~/.haskoin-indexer/bitcoin-core-32.1` or
`~/.haskoin-indexer/bitcoin-cash-node-29.2.0`, for every network of the
chain: a machine with indexers of both chains keeps both. Bitcoin Cash
Node publishes no archive for 64-bit RISC-V, and the indexer says so.

**The date of expiry.** A release of Bitcoin Cash Node refuses the calls
of its RPC after the date of the next upgrade ("Following a node of
Bitcoin Cash"). The indexer never starts its node with `-expire=0`: a
node past its date may follow rules that the network has left, and the
choice to run one belongs to the user, in the `bitcoin.conf` of the
folder. The lines of the expiry then say what to do with a node of the
indexer, a newer `bitcoind` or a newer indexer, in place of "update the
node" (`RunBy` of `Follow.Node`). A first start whose node is past its
date cannot wait for the chain: the indexer stops the node and ends.
It reads the tar archive itself (`Archive`, 40 lines of code): the layout is 512
bytes of header before each file, and the alternative was one more
package for one file of one archive.

## What was rejected

- **`bitcoind` in the repository.** 18 MB for each of three machines in
  every clone, for ever in the history, and again at each release of
  Bitcoin Core. A hash in the source proves as much: the hash is what
  review reads.
- **A check of the signatures in the indexer.** It needs OpenPGP and a
  choice of trusted keys inside the indexer. `docs/node-downloads.md` gives the steps
  to check the hashes against the signed lists of each release, once.
- **A program told by its path or its name.** Both programs are
  `bitcoind`; only `--version` says which one runs.
- **A `bitcoin.conf` written by the indexer.** The file belongs to the
  user, and a merge of two authors' settings in one file is where
  mistakes come from.
- **A stop through the RPC.** SIGTERM does the same and needs no RPC that
  answers, as while the node loads its files.
- **An option to forbid the download, or to allow it in advance.** The
  indexer asks before each download, and `--bitcoind PATH` means none. A
  service with no terminal and no `bitcoind` cannot download: the
  indexer is started once in a terminal, or Bitcoin Core is installed.
  An option that says yes in advance would bring the download back to
  where no one reads the question.
- **A container for the node.** It confines more, the network too, but
  needs a runtime that the indexer cannot assume on most machines.
- **A program between the indexer and the node** that confines and then
  runs the node. The death signal of wallet mode would follow that
  program, and the start would have one more file to find and check.
- **The network rules of Landlock** (ABI 4). The node connects to any
  port of its peers, and listens on two of the loopback: a rule of
  ports would allow all that the node does.
- **A filter on `connect`.** A filter of system calls cannot read the
  path of a socket, which is in the memory of the process: it can only
  refuse to make the socket.
- **An option to turn the confinement off.** A system that cannot
  confine is seen at the start, and the node then starts as before; a
  user who wants a node that the indexer does not confine runs it and
  gives `--node`.

## Tried

All runs below were with the release program on Linux, in December 2026.

- **Regtest, both programs.** A start with no option builds an index of
  block 0, follows 101 blocks mined through the node's RPC, and stops its
  node. A node killed with SIGKILL is started again 5 seconds later, and
  the follower connects again. An indexer killed with SIGKILL leaves its
  node, which the next start takes. A second `bitcoind` on the folder
  ends the indexer with Bitcoin Core's line on the lock. A payment is
  unconfirmed, then confirmed, then kept after a stop and a start that
  asks nothing.
- **testnet4 of Bitcoin Core, from an empty folder.** The node of the
  indexer downloaded 164,707 blocks in 2 minutes 23 seconds from a node
  of the same machine (`connect=` in its `bitcoin.conf`). The build then
  took 1 minute 14 seconds, and the indexer served the best block of the
  other node. The folder of the node had 15.0 GB, the index 1.0 GB, and
  the index folder 3.0 GB at the peak of the build. A stop during the
  first download, at 16%, stopped the node, and the next start went on
  from 17% to the end. Three signals in a row gave one stop.
- **testnet4 of Bitcoin Cash, from an empty folder.** The node downloaded
  335,523 blocks in 5 minutes, and the build took 12 seconds. The index
  then followed the chain for 30 minutes with `/health` well, and held
  its 475,105 unspent outputs and their total amount
  (`bench/check/totals_check.c --cash`). The folder of the node had
  0.41 GB, the index 0.13 GB, and the index folder 0.21 GB at the peak.
- **The question and the download.** A no, an answer that is neither
  yes nor no, and a start with no terminal start nothing and leave no
  file (the last ends with what to do); the Enter key alone downloads;
  the next start asks nothing. `--node-data`, `--bitcoind`, and a `PATH`
  with no `bitcoind` ask nothing. The archive of Bitcoin Core for x86-64
  (93.9 MB) and the one of Bitcoin Cash Node (33 MB) gave a `bitcoind`
  with the bytes of the one that `tar` takes out of the same archive; an
  archive with one byte changed was refused, and nothing of it was kept.
  The archives for 64-bit ARM and 64-bit RISC-V have the hashes of
  `Release` too; no such machine ran the indexer. A `bitcoind` of the
  other chain on the `PATH` was passed over with its line, and
  `--bitcoind` of the other chain ended the indexer, on each chain.
  Bitcoin Core 32.1 asked `--version` with the `HOME` of the trial made
  `~/.bitcoin` there, before the temporary data folder; with it, nothing.
- **The date of expiry**, moved by `upgrade2027activationtime` in the
  `bitcoin.conf` of the folder: past it, the node refused the indexer's
  calls one second after its start, `/health` failed with the line of a
  node of the indexer, and a first start on testnet4 stopped the node
  and ended with 1; 10 days before it, the line came at the start.
- **The confinement**, on Linux 7.0 (Landlock ABI 8) on x86-64, with
  Bitcoin Core 32.1 and Bitcoin Cash Node 29.2.0 on regtest. Through its
  RPC, a confined node cannot read or write a file outside its folder
  (`loadtxoutset`, `dumptxoutset`, `loadblock`, `blocknotify`), and does
  both inside it; a `debuglogfile` outside ends Bitcoin Core at its
  start with its line. With a proxy on a Unix socket outside its folder
  (`proxy=unix:`), Bitcoin Core connects with Landlock alone, and with
  the filter too logs "Cannot create a socket" and runs on. Each program,
  in both modes, went through 5 starts with the rule and the filter (RPC,
  ZeroMQ, REST, `pruneblockchain`, SIGHUP, a large `debug.log`,
  `-reindex`, SIGTERM, a start after SIGKILL) with no refusal in its log.
  On testnet4, with the arguments of wallet mode and real peers, a
  confined Bitcoin Core found 5 addresses from its DNS seeds and took
  165,554 headers and 70,768 blocks in 4 minutes; Bitcoin Cash Node
  found 7, and took 335,800 headers and 172,318 blocks. Under `strace`,
  the system refused each node only the two Unix sockets of the cache of
  names of the C library, which then asks the resolver of the system, and
  its reads in `/proc` and `/sys`. The indexer itself went through the
  same 15 starts and stops on regtest of each program, before and after
  the confinement: the transcripts differ by the line of the
  confinement, the node's `NoNewPrivs` and `Seccomp` in `/proc`, and a
  SIGINT while the indexer prepares the confinement, which now stops it
  before the node starts.

Not tried: a node of mainnet that the indexer runs, of either chain. The
machine of the trials has not the room for a second chain. The parts
that differ from testnet4 are the sizes and the hours.

The tests run the start, the watch and the stop with a shell script in
the place of `bitcoind`, which runs until SIGTERM
(`test/data/managed/fake-node.sh`), and the download against a server of
the test with a small archive that GNU tar wrote. Another script answers
`--version` as Bitcoin Core does, with a write in its data folder
(`fake-version.sh`): the tests show that the indexer asks in a folder of
its own, for the line of each program, and deletes that folder. One case runs a
real `bitcoind` on regtest, which the specs get as "Tests" says.

The start in C is checked on real children, in C under the sanitizers
(`cbits/check/spawn_check.c`) and from Haskell (`Managed.SpawnSpec`):
every signal at its default and an empty mask, no descriptor above 2, a
failed exec with its error, and the death signal (a child with it ends
when its parent is killed with SIGKILL; a child without it outlives its
parent). Confined, on the ABI of the kernel and on ABI 1, a child
writes, reads and renames in its folder, and is refused a read and a
write outside, a signal to its parent, a Unix socket, `io_uring` and a
call of the 32-bit table, but makes a socket of the network and a pair
of Unix sockets; no descriptor of the ruleset leaks. A rule made for ABI
9 loads on a kernel before it. The probe runs in a helper under a filter
of its own that stands for a container: a refusal of the question with
`ENOSYS` or `EPERM`, and a kill of the asking process, give no Landlock,
and the helper lives on; a refusal of `landlock_restrict_self` or of
`seccomp` names that step. A kernel without Landlock passes these checks
with a line that says that they did not run, and one before ABI 9 the
check of its right of Unix sockets. `Managed.ConfineSpec` checks the
rule, the loader that an ELF header names, the libraries that a loader
lists, and the lines. `Managed.WalletNodeSpec` runs the node of wallet
mode with the fake node: the node of an earlier start stopped and
started again, the node of a whole index left alone, and the node ended
by a kill of its indexer, where the node of a whole index outlives it
and is taken over. With the `bitcoind` of the `PATH` on regtest, it
reads a node pruned by hand, gets "not yet" for a prune of a short
chain, and turns the network off.
