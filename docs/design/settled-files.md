# The settled files

| File | One record for each | Record | Size |
|---|---|---|---|
| `blocks.dat` | block of the main chain | header, place of the block and of its undo data in the node's files, first transaction number, first output number, counts of transactions, inputs and outputs, totals (weight, fees, output value), chain work, sum of the outputs of the coinbase (180 bytes) | 0.2 GB, held in memory |
| `txs.dat` | transaction, by transaction number | offset of the transaction in its block (4 bytes), position of its first output in the block (4 bytes) | 11.9 GB |
| `ids.dat`, the table of ids | transaction, by transaction number | its whole id (32 bytes) | 47.7 GB |
| `spenders.dat` | output, by output number | transaction number of the spender (4 bytes) and the index of its input that spends the output (2 bytes), or "none" | 24.2 GB |
| `undo-groups.dat` | group of 16 undo entries of a block, in the order of the blocks | offset of its first entry in the undo data of its block (4 bytes), CRC-32C of its bytes (4 bytes) | 0.75 GB |
| `txids` (base and recent) | transaction, sorted by id | first 8 bytes of the id, transaction number (12 bytes) | 17.9 GB |
| `addresses` (base and recent) | address, sorted by address key | see below | about 50 GB |
| `manifest` | | names of the current files, checksums of the sorted ones, last settled block, counts, as lines of text | 1 kB |

The first five files are flat arrays: the place of a record is its number
times its size. A lookup is arithmetic, with no search. Their numbers have
the least significant byte first.

The `txids` and `addresses` files are sorted by a hash, so their keys are
evenly spread. Their numbers have the most significant byte first, so that
the order of the bytes is the order of the keys. Such a file is a sequence
of blocks of whole records, of 4 kB at most, and a record that is larger is
a block alone. A small table holds the first key of each block and its
offset. It is a file of its own, held in memory: about 0.3 GB for both
files. A search in that table gives the place to read, so a lookup is one
disk read, in one call of a kernel when the page is in memory ("The
kernels in C"). No format depends on the machine.

**The record of a block** ends with the chain work in 24 bytes and what the
coinbase pays in 8. The answer of a block needs that sum, because
haskoin-store leaves the coinbase out of the outputs of a block; without it
each answer read the coinbase from the node's file. The work had 32 bytes
before 2026-12-24, and the high 8 were always zero: the work of the main chain is
near 2^97, and a build refuses 2^192. The record so keeps its 180 bytes. The line
of the file in the manifest ends with the word `minted`. An index of before
has no such word, so it does not open, and the program builds it again.

**Checksums.** A sorted file and its table never change once written, and
the manifest holds the XXH64 of each. The build, the fold or the join that
wrote a file reads it back once for it, before the manifest names the file.
A fold compares the recent files that it reads with their checksums, and a
join the base and recent files; a file that differs ends the program, with
the exit code 78, as no start can mend it. `--check-database` compares them
all. A start and a question compare nothing. The flat files have no checksum: each
fold adds records to them, and writes in place in `spenders.dat`.

**The record of an address** starts with what `/address/balances` asks:

- its address key;
- the count of its transactions and the count of its unspent outputs;
- the total amount it received, and its balance.

Then come its lists:

- its unspent outputs, newest first: transaction number, position of the
  output among the outputs of its block, and amount of each, 16 bytes;
- its history: the transaction number of every transaction that pays it or
  spends from it, once each, newest first, each stored as the difference
  from the one before.

So one read answers `/address/balances`, without the lists. The history is
newest first because the routes list the newest transactions first. A long
history is stored in blocks of 1,024 numbers, each readable alone, with a
table of the blocks for a listing that starts deep in the history. The
newest transactions of a busy address are then read without the rest. An
address that was paid once and spent once takes about 26 bytes.

An unspent output is named by its position in its block, as in the funding
record of step 2 of the first build. Its index in its transaction is that
position less the position of the first output of the transaction, which
`txs.dat` holds. So that a listing does not read `txs.dat` for that alone,
bits 51 to 61 of the amount hold the index plus one since 2026-12-24
(`Haskoin.Indexer.Scan.OutputIndex`). An output past the first 2,047 of its
transaction has 0 there, and its listing reads `txs.dat`. No amount reaches
bit 51: 21 million coins are less than 2^51 satoshis.

On Bitcoin Cash, the amount of an unspent output that holds tokens has
bit 62 set, the mark of the tokens. The mark and the index leave the
amount whole, and the record keeps its size. Every sum of the
record (received, balance, the sum of the spent outputs of the base) and
every answer leaves both out. The mark tells a listing which outputs
need their whole script field, token prefix and locking script, which
only the node's block holds (edge case 11). A Bitcoin index has no mark.

**Base and recent.** Each sorted file exists twice: a large base, and a small
recent file that holds what changed since the base was written. A record of
the recent address file adds history and unspent outputs, and lists the
outputs of the base that are now spent, with their count and their sum, so
that the two starts give the balance. A lookup reads both and joins them.
The indexer writes the recent files again at each fold, under names that
hold the height of the fold (`txids-recent-978084`), beside those before
them: the manifest says which are current. When the recent files hold
2 GiB, after about 14 weeks on mainnet, the indexer joins base and recent
into a new base, the same bytes as those of a first build at that height
(see "Following the chain", "A join of base and recent"). Readers use the
old files until the new ones are complete.

`spenders.dat` is the one file that is updated in place: a fold writes the
spender of each old output that the folded blocks spend. A fold that stops
before its manifest undoes this write at the next start, from a journal
(see "A crash").

**The groups of undo entries.** A full transaction gives the script and
the amount of the output that each of its inputs spends, which are in its
entry of the undo data of its block, one entry for each transaction but
the coinbase. `undo-groups.dat` cuts the entries of each block into groups
of K entries from the first, K = 16, and holds for each group where it
starts in the undo data and the CRC-32C of its bytes. A full transaction
reads two records, its group's and the next, which says where the group
ends; it reads the bytes of the group from the `rev` file, 1.2 kB on
average on mainnet (an entry has 74 bytes on average), checks their CRC,
and steps over the entries before its own.
Without the file, it read the whole undo data of its block, 248 kB on
average in the last weeks, checked its double SHA-256 and stepped over
the entries before its own. The record of a group is found with no
search: the groups of the blocks below a block are a sum over the table
of blocks, which the index computes when it opens (4 bytes a block, 3.9
MB), and the group of a transaction is its position less 1, divided by
K. The end of the last group of a block is the end of its undo data,
whose size the table of blocks holds. The manifest holds K and the count
of groups: an index keeps the K that it was built with. "Why these
choices" says why the CRC, why K = 16 and why a file of its own.

**The table of ids.** `ids.dat` holds the whole id of each settled
transaction at 32 times its number: the double SHA-256 of the
transaction without its witness, its 32 bytes in the order of the hash,
which is the reverse of the order in which the node prints an id. The
`txids` file goes from an id to a number; the table of ids goes back,
from a number to an id. The history of an address, the ids of a block
and the spenders of the outputs of a transaction take their ids from it,
with one read for numbers near each other ("The cost of each
question"); before it, they read each transaction from the node's block
file and hashed it ("Against haskoin-store"). The two pairs of coinbases
with the same id (edge case 6) have the same 32 bytes at their two
numbers, so the answers that list them do not change.
Step 2 of the first build writes each id that the scanner computes at
its place, and a fold appends the ids of its blocks, which the tip layer
keeps for it. The index refuses a table with fewer than 32 bytes for
each settled transaction of the manifest. The table has no checksum:
"Why these choices" says why it exists and why it has no checksum.

**The folder `follower`** beside these files holds what the follower
remembers from one start to the next (see "Following the chain", "A
start"): `walk`, its walk of the node's files, and one file for each
block above the settled ones, named after its hash, with the summary of
the block (`.summary`). They are not part of the index, and the manifest
does not name them: a start makes again what is missing or wrong in them,
and the folder can be deleted, at the cost of one slow start. Each file
ends with its SHA-256, and each is written into a new file that is then
renamed.

**The file `lock`** of the folder is not part of the index either: no
manifest names it, and no step lists or deletes it. The program holds a
lock on it while it runs, so that a second indexer does not use the
folder ("One indexer on a folder").
