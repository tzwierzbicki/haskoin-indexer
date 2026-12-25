# The first build

The first build has five steps. Steps 3 and 5 need only the files of step
2, so their order is free: the build runs step 3 first, so that the spend
records, 71.6 GB on mainnet, are deleted before step 5 writes its file.
Each step plans with the whole memory of the build, so the steps run one
after the other. "The build as one run" below says how they are joined.

**Step 1: map the chain (seconds).** Read the key of `blocks/xor.dat`, or
take a key of zeros, which masks nothing, when the node has none, as
Bitcoin Cash Node. Walk each `rev` file from record to record and read
only the count of entries of each undo record, 17 bytes. Then walk each `blk` file the same way and read
only the 80-byte header and the count of transactions of each block, 97
bytes. The undo files come first because the node can write during the
walk: every undo record that was seen then belongs to a block that is seen
after it. Link the headers by their previous hash, and give each block its
undo record (edge case 4). The node's best block, asked by RPC, names the
main chain. Without that answer, the main chain is the chain with the most
work among the chains whose every block but the first has an undo record:
on a node that is syncing, it ends at the last block that the node
connected. Check that the chain is the one of the network, at the heights
where the chains split (edge case 24): before any step reads a block. Number
the blocks, then number the transactions with the counts.

The map holds no value for a block. A block is a row of a few arrays, 260
bytes for each block, which the garbage collector does not copy. The
alternative, a value for each block in maps by hash, took 25 seconds and
3.5 GB on mainnet.

On a mainnet node at height 978,160, with 5,894 block files in the page
cache of the system, the map takes 1.9 seconds and 0.63 GB with 24 cores.
When the files are not in the cache, the drive decides the time: each read
waits for the drive, so the time depends on the files walked at once, and
not on the cores. With none of the files in the cache (height 978,278), the
map took 28 seconds with 4 files at once, 6 with 24, 3.8 to 3.9 with 64,
on 24 cores and inside 4 cores alike. So the map walks 64 files at once on
every machine (`BlocksFolder.walksAtOnce`), and so does the start of the
follower.

**Step 2: scan (the long step).** One task for each file number N reads
`blk N` and `rev N` whole, on all cores. For each block of the main chain in
the file, the scanner finds the limits of each transaction without building
a value for it, and computes its id. It writes:

- the two fields of each transaction, at their final place in `txs.dat`;
- the whole id of each transaction, at its final place in `ids.dat`;
- the first 8 bytes of each transaction id, in a temporary flat file by
  transaction number, `txids.dat`. Steps 3 and 5 read these 12 GB, and
  not the 48 GB of the table of ids: step 5 reads them two to six
  times;
- for each input, a spend record of 22 bytes: the height of the block that
  made the output it spends, the first 8 bytes of the id of the transaction
  that made it, the output index, the number of the spending transaction
  and the index of the input in it. Spend records go to bucket files by
  range of height;
- for each output with an address, a funding record of 28 bytes: address
  key, transaction number, position of the output among the outputs of its
  block, amount. Bits 51 to 61 of the amount hold the index of the output
  in its transaction plus one, for the first 2,047 outputs. On Bitcoin Cash,
  the amount of an output that holds tokens has bit 62 set (edge case 11). For each input that spends an
  output with an address, a history record of 16 bytes: address key and
  transaction number, but for a repeat ("Repeated history records" below).
  Both go to bucket files by the first bits of the address key;
- the totals of each block, for `blocks.dat`, in a temporary flat file by
  height: 56 bytes, with the sum of the outputs of its coinbase, which the
  scanner kernel takes as it reads the first transaction;
- for each group of 16 undo entries of a block, where it starts and the
  CRC-32C of its bytes, at its final place in `undo-groups.dat`. The
  scanner computes the CRC as it steps over the entries, and a block whose
  undo record has a wrong checksum leaves no record, so the CRC covers
  bytes that the node's checksum proved.

The script and the amount of a spent output come from the undo record, in
the order of the inputs. No lookup is needed, so each file is independent of
the others.

A funding record holds the position of its output in the block and not its
index in the transaction. With the first output number of the block, which
the table of blocks holds, the position gives the output number. So step 4
finds the bit of an output with no read of `txs.dat`, which is 12 GB and
does not fit in the memory of a small machine. The numbers of a record have
their most significant byte first in memory, so that the first bytes of a
record are a sort key as they are.

The scanner fills arrays, and a fourth small kernel in C, the router,
copies each record of an array to the buffer of its bucket. The records of a
full buffer are made smaller ("Smaller bucket files" below) and appended to
the file of their bucket with one write. Each bucket has one
file, which every task appends to. Readers load block files ahead of the
scans, so that no core waits for the drive. This matters on a small
machine: a task that reads, then scans, leaves its core idle while it
reads, and 8 tasks on 4 cores were 42% faster than 4.

The step writes a marker last, after its files are on the drive: the tip of
the chain, the counts, the ranges of height, and the count of records and
the bytes of each bucket file. A run that finds the marker of the same tip
does nothing.
Any other run deletes the files of step 2 and starts the step again.

Step 2 on the whole chain (height 978,170, machine idle, files written to
the drive that holds the node, before the reads past the cache below) read
787 GB of blocks and 110 GB of undo data and wrote 233.5 GB of bucket files
and 23.9 GB of flat files. On 24 cores it took 289 seconds (3.1 GB a
second) with 15.9 GB at most; on 4 cores with 8 GB allowed, 476 seconds
(1.9 GB a second) with 4.3 GB at most. With 24 cores the drive limits the
step: the threads spent 78% of their time in the reads, 13% in the
scanner, 1% in the router and 5% in the writes. With 4 cores the reads took
57% and the scanner 31%. The plan counts 256 MiB for the garbage
collector, which held 0.65 GB at most in a whole build on the small
machine, the map included.

**Reads past the cache of the system.** Step 2 reads each file of the node
with `O_DIRECT`, in calls of 8 MiB into memory aligned to 4 kB
(`Sediment.Drive.readFileStart`, `cbits/sediment_read.h` of sediment). It reads
each file once, so the cache gains nothing, and the system no longer copies
each byte into it and out of it. A file system that refuses these reads is
read through the cache, with the same bytes. Measured on the blocks and
undo data of block files 5,000 to 5,499 (77 GB) with their records
(`scan-chain --records`, which writes nothing), the pages of these files
dropped before each run and the nodes stopped (2026-12-02, runs in turn A
B B A), the scan took 36.5 seconds through the cache and 25 past it inside
4 cores and 8 GB, and 17.9 and 13.5 on 24 cores. The system time of the
processors fell from 34 to 106 seconds to 17 to 22. A whole build on 24
cores with the change, at height 978,084, wrote the same bytes as before:
step 2 took 265 seconds, and the whole build 402
seconds, against 279 and 426 for the fastest build before ("The drive
decides step 2" below).

The chain gave 3.58 billion spend records, 3.74 billion funding records
(92.5% of the outputs have an address) and 3.58 billion history records.
Over the whole chain the buckets of address keys are fairly even: the
largest file of funding records has 448 MB and the smallest 216 MB.

**Repeated history records.** A transaction often spends several outputs of
one address. Their history records are the same 16 bytes, and the history
of an address holds each transaction once: step 4 drops the repeats. So the
scanner writes no record that is one of the last 8 of its transaction
(2026-12-25), and there is less to route, to write, to read back and to
sort. The history records that are left, of three groups of 50 block files
of mainnet, by the count of records that an input is compared with:

| Block files | None | 1 | 8 | All |
|---|---|---|---|---|
| 5,000 to 5,049 | 31.70 million | 23.85 | 23.44 | 23.04 |
| 2,500 to 2,549 | 31.15 million | 28.86 | 28.29 | 27.32 |
| 800 to 849 | 30.71 million | 27.06 | 26.25 | 25.72 |

The time of the scanner did not change with 8 (7.8, 7.9 and 8.7 seconds of
the threads, against 7.8, 7.6 and 8.6). A comparison with all of them would
cost a transaction of thousands of inputs the square of their count. The
counts of history records of the whole chain above and below are from
before.

**Smaller bucket files.** The bucket files are the most that a first build
writes, and the drive limits the step. So the records of a full buffer are
written as one chunk (2026-12-25), in which a record has fewer bytes:

- the first number of a record, the height of a spend record or the first 4
  bytes of an address key, is less the smallest one of the chunk, in the
  bytes that the largest one needs: a bucket is a range of these numbers;
- a transaction number is less the one of the record before, in 2 bytes: a
  buffer has the records of one task in the order of its scan;
- the index of the output and of the input of a spend record take 1 byte
  each, and the position of a funding record 2;
- the amount of a funding record has no byte for its leading zeros;
- a number that does not fit follows in full, after a mark.

The rest of a record is a hash, and stays as it is. A chunk has the size,
the count and the kind of its records before them and a CRC-32C after them,
and is decoded alone. `cbits/haskoin_indexer_chunk.h` has the layout byte by
byte. On the records of 120 files of mainnet from 5,000 and from 2,500, on
one core:

| Record | In memory | In its file | Encode | Decode |
|---|---|---|---|---|
| Spend | 22 bytes | 14.1 and 14.6 | 4.1 ns | 3.5 ns |
| Funding | 28 bytes | 18.7 and 19.4 | 7.1 ns | 5.2 ns |
| History | 16 bytes | 13.0 and 13.0 | 2.7 ns | 2.6 ns |

The records are the ones of before in memory, so the join, the marks and the
sorts do not change. A reader takes a part of 1.4 MB of a file at a time and
decodes it: step 4 to the array that it sorts, step 3 to 65,536 records that
it joins at once, in the memory that a piece of its file took before. A
buffer larger than 16,384 records is written as several chunks, so that a
reader needs no more memory for the files of a machine with large buffers.

The size of a file no longer says how many records it holds, so the marker
has both. A step refuses, before it writes, a file that has not its size.
While it reads, it refuses a chunk that is cut or whose checksum is wrong,
and a file with another count of records. A changed byte in a bucket file
now stops the build, where a changed key gave a wrong index before. The
marker of a scan that wrote its records in full does not decode, so the
build starts the scan again.

Rejected without a measure: numbers of 7 bits a byte, whose lengths vary
from one record to the next, so that the processor guesses them wrong; the
records of a chunk in the order of their keys, for a shorter key and a sort
in the scan; and a general compressor, which finds little in hashes.

The plan of the step is computed from the processors, the memory budget and
the open files that the system allows. A later task gets an equal share of
the memory that is left after the bits of the outputs and the table of
blocks. A bucket is planned at half of that share, so that the true counts
can be twice the estimate without harm. The bucket files of all kinds are
never more than the process may open, nor more than those whose smallest
buffers, of 16 kB, fill half of the memory budget: a budget below what a
later step holds once (0.8 GB on mainnet) would else ask for buckets without
end, and their buffers for more memory than the machine has. The estimate
comes from the bytes of the block files: 4,600 inputs and 5,200 outputs for
each million bytes, where mainnet has 4,550 and 5,130. A scan with records
holds 170 MB: its block file, its undo file and 16 MB of arrays, and 32
bytes more for each transaction for the table of ids, 2.1 MB.

**Step 3: spenders.** An input names the transaction it spends by id, and
`spenders.dat` needs its number. A lookup for each of 3.58 billion inputs is
the usual bottleneck of an indexer. The undo data removes this lookup, as it
removed the lookup of the spent outputs in step 2: the undo record of an
input gives the height of the block that made the spent output. So the spend
records are grouped by range of height, and the step has one task for each
range. The outputs of a range are one part of `spenders.dat`. In a build
of mainnet on 24 cores in 192 ranges, the largest task held 386 MB.

A task loads the starts of the ids of the transactions of its range, and
puts them in an index in memory. Then it reads its spend records in pieces.
For each record, it finds the transaction with that start of id in the
block of that height, computes the place of the output, and writes the
number of the spender and the index of its input there. It builds its
part of `spenders.dat` in memory and writes it in one piece. The index
and this join are a kernel in C. The index holds every transaction of
the range, whatever its place in its block, so the order of a block
needs no rule: a block of Bitcoin Cash, whose transactions are in the
order of their ids since November 2018, can spend an output of a
transaction that comes after the spender (edge case 8).

The step also sets one bit for each unspent output. The bits are in memory
during the step (0.5 GB for mainnet), and the step saves them to a temporary
file for step 4. Tasks of two ranges can share a byte of the bits at their
border: a task writes the bytes that are all its own with no lock, and the
few bits at its borders under a lock.

Every spend record is checked, because a wrong undo record that the scanner
could not detect shows here. The step stops the build, with a message that
names the spend, on a record whose block holds no transaction with that
start of id, whose transaction has no such output, or whose output has a
spender already. On mainnet it left 457,169,008 outputs with no spender:
the 4,039,245,749 outputs less the 3,582,076,741 spend records. So every
spend found its output, and no output has two spenders.

The step writes `blocks.dat` too, from the map of the chain and the totals
of step 2. The first transaction number and the first output number of a
block are the sums of the counts of the blocks before it, and they are
known only when step 2 is complete.

Steps 3 to 5 continue the build of the tip that the marker of step 2 names.
The node gets a new block about every ten minutes, and a build takes
minutes: a later step that took the best chain of the moment would not fit
the files of step 2. The blocks above that tip are not read. The indexer
follows them when the build is complete.

**Step 4: addresses.** The step has one task for each bucket of address
keys of step 2. A task loads the funding records and the history records
of its bucket, a part of a file at a time, marks the funding records whose
output is unspent, sorts
both kinds with the sort kernel, and writes one record for each address.
The buckets are in key order, so the file is the records of the buckets
one after the other.

A third of the tasks read at once, and three at least; the others wait at a
gate until one of them has its records. Without the gate, all the tasks
read together and then sort together, in waves, and the drive and the
processors take turns to wait for each other. A task holds its place at the
gate for its reads only, and waits for no other task there, so the gate
cannot lock the step up. It changes neither the memory that a task takes
nor the bytes of the files. In whole builds of mainnet with 24 tasks the
step took 58 to 64 s with a gate of 6 or 8 (five builds), and 66 to 69 s
without it (three builds, 2026-12-25). With 4 tasks it gains nothing, as the
processors are the limit there.

The mark comes before the sort. A funding record names its output by
transaction number and position in its block, and the bit of step 3 is by
output number. Before the sort, the records are in the order of the scan,
so the block of a record is the block of the record before it or one near
it, and the bits are near each other. A small kernel in C sets the top bit
of the amount of each record whose output is unspent, in 8 ns a record.

The records are encoded in Haskell, in a buffer, with no value for each
record: 16 ns for a record of step 2. The size of the records of a bucket
is known only when they are encoded. So the tasks pass a turn in bucket
order: in its turn a task learns its place in the file and adds its
entries to the table of first keys, then it passes the turn and writes its
records itself. No thread writes for the others. The file and its table
are the same bytes on every machine.

A task takes the memory of the records of its two files, half as much for
its address records, and 1.4 MB for the parts of the files, from the memory
of the step. Over the whole chain the buckets are
fairly even, and the largest needs 1.0 GB. A bucket that needs more than
the memory of the step is refused before any file is written: with a
budget of 5 GB, that is a bucket of 2.9 GB of records, 4 times the largest
of mainnet. On 300 block files of 2026 alone, one address had 6.0 of the
192.5 million funding records, so a part of the chain can be less even
than the whole. The largest address of mainnet has 7.9 million funding
records, and the largest record has 28 MB.

Step 4 runs after steps 3 and 5: it needs the bits of step 3, and from
step 5 the transactions that share the first 8 bytes of their id (edge
case 6).

The address file of the whole chain has 48.8 GB, for 1,566,380,781 address
keys, and its table of first keys has 213 MB. The addresses hold
159,803,548 unspent outputs and 18,401,897.14383717 BTC together. A
program in C that shares no code with the indexer
(`bench/check/addresses_check.c`) compared every record of the file with
the records of step 2 and the bits of step 3: the counts, the sums, the
unspent outputs and the whole history of each address.

**Step 5: transaction ids.** The step reads `txids.dat` of step 2, which
holds the first 8 bytes of the id of each transaction, and writes the
`txids` file and its table of first keys. The records go to buckets by the
first bits of the id, and a bucket holds about 64 MB: 267 buckets for
mainnet. The ids are hashes, so the buckets are equal within 0.3%.

The step writes no temporary file. A first pass over `txids.dat` counts the
records of each bucket, so the place of every bucket in the file is known
before it is sorted. Then, for each group of buckets that fits in the
memory of the step, a pass reads `txids.dat` again and writes each record
of the group at its place in one array. The threads sort the buckets of
the group and write each at its place in the file. A machine with much
memory has one group and reads `txids.dat` twice (24 GB). A machine with 8
GB has three groups and reads it four times (48 GB). Bucket files would
cost 18 GB of writes and as many reads, and writes are the slower of the
two. Two small loops in C count the records and make them.

The file is the same bytes on every machine, whatever its processors and
its memory. Each bucket starts a block of the file, so the table of first
keys depends on the count of buckets, and that count depends on the count
of transactions only. A group holds two buckets at least, 128 MB, even
when the memory of the step is smaller: the step is then above its budget
by the difference. The alternative, smaller buckets for a smaller budget,
gave a file that differs from one machine to another, and millions of
buckets for a budget near zero.

This is a bucket sort on disk. The usual way to build such an index is to
write sorted runs and merge them. Here the keys are hashes, so buckets of
equal width hold equal amounts, and no merge is needed.

**The checksum beside the writes.** The manifest holds the XXH64 of the
file of ids and of the address file. XXH64 takes the bytes in the order of
the file, so it cannot be put together from the checksums of the buckets.
Steps 4 and 5 make it while they write (`Build.PartsFile`). One thread
takes the buckets from the memory of the tasks, in the order of the file,
and a task keeps its bytes until they are written and in the checksum.
Before, the step read the whole file back from the drive at its end, with
one thread: 44.8 of the 114 seconds of step 4 on mainnet, and 11.8 of the
28.5 seconds of step 5. The alternative, a thread that reads the file
behind the tasks through the cache of the system, copies every byte once
more, and reads the drive again on a machine whose cache is small.

Each task also has the system start at once on the writes to the drive.
Without this, the last sync took much of the time saved: at the end of
step 4 it left 2.6 seconds in place of 0.04.

Steps 5 and 4 alone, on mainnet to block 600,000 (files of 5.6 GB and 17.6
GB), with the files dropped from the cache before each run, in the order
before, after, after, before (2026-12-25). The files and the markers have
the same bytes:

| Seconds | 24 cores, before | 24 cores, after | 4 cores and 8 GB, before | 4 cores and 8 GB, after |
|---|---|---|---|---|
| Step 5 | 5.0 and 7.1 | 4.9 and 4.2 | 8.7 and 9.1 | 7.2 and 7.2 |
| Its end | 1.3 and 4.0 | 1.5 and 0.9 | 1.5 and 1.4 | 0.1 and 0.1 |
| Step 4 | 26.2 and 26.2 | 17.6 and 18.2 | 68.3 and 61.2 | 51.3 and 52.8 |
| Its end | 6.5 and 6.8 | 0.04 and 0.04 | 14.9 and 10.8 | 0.05 and 0.05 |

The most memory of each step did not change beyond the spread of the runs.
On 24 cores, step 5 still waits for the drive at its end: it sorts and
hands over its 5.6 GB in 1.6 seconds, faster than the drive takes them.

**What the build takes from the machine.** The sizes above (about 500 ranges
of height, buckets of about 170 MB) are examples for a machine with much
memory. The build computes them: it runs as many tasks at once as the system
has processors, unless an option says otherwise, and it chooses the count of
ranges and of buckets so that the tasks that run at once fit in the memory
it may use. More buckets make each of them smaller, at no other cost than
more open files. A task of step 2 needs one block file and its undo file
(about 150 MB together) and its buffers, which hold the records that it
writes. The parts that do not shrink are
small: the table of blocks (0.2 GB) and one bit for each output (0.5 GB).
The smallest machine the indexer supports has 4 cores and 8 GB of memory:
the build must complete there, only slower.

`--build-cores N` gives the build N processors: the runtime gets N cores,
and each step plans N tasks. Step 5 sorts on twice as many threads as its
tasks, so that a thread that writes leaves its core to another sort, but
only as many sorts as its tasks run at once: the sort kernel runs outside
the cores of the runtime. Step 2 reads up to as many files ahead of its
scans as it scans at once, and these reads are not bounded: they wait for
the drive, which they read past the cache of the system. A task of step 2
holds its block file, its undo file and its arrays: 170 MB with records.

**Steps 3, 4 and 5 past the cache.** Steps 3, 4 and 5 read the large files
that step 2 wrote past the cache of the system too, by parts
(`Sediment.Drive.withPartReader` and `readPart`): step 3 the spend records of
a range, in parts of 1.4 MB (2.9 MB in the measures below, of files with
the records in full), and the starts of its ids; step 5 the parts
of 32 MiB of `txids.dat`, in each pass; step 4 the two files of a bucket,
in parts of 1.4 MB too (whole in these measures), and the bits of the unspent outputs. A read starts at the place
asked rounded down to 4 kB and ends at a multiple of 4 kB, so a reader
holds 4 kB more than its largest part, and the plans count it. The reads of
`txs.dat` and `blocks.dat`, files of the index, go through the cache. The
steps were timed alone on the files of a build to height 978,084, with the
pages of every file dropped before each step and the nodes stopped
(2026-12-02, in turn A B B A). Past the cache, on 24 cores, step 3 took
39 to 41 seconds in place of 44 to 47, and steps 4 and 5 stayed within
the spread of the runs (step 4 65 seconds, step 5 12 to 17), as the drive
limits them there. Inside 4 cores and 8 GB, step 3 took 50.6 seconds in
place of 62 to 65, step 5 28 in place of 38 to 40, and step 4 161 in place
of 175 to 179. There the threads spent less than half as long in the
reads, and the system time of the processors fell by 22% to 39%. The most
memory of each step stayed within 0.5 GB of what it was. The change helps
most on a small machine because a file that a step reads several times,
the 12 GB of `txids.dat` in step 5, does not stay in the cache of a
machine of 8 GB from one pass to the next.

A whole build with the change, on 24 cores to height 978,084, took 425.9
seconds, against 428.4 without it: steps 3, 5 and 4 took 119.3 seconds in
place of 132.8. A whole build inside 4 cores and 8 GB, with a budget of 5
GB and the node's files dropped from the cache first, took 654.0 seconds,
against 782 and 864 seconds for the builds of 2026-11-30 and 2026-12-01,
which read every file through the cache on a drive that received no TRIM.

With the index of the input in the spend records and in `spenders.dat`
(2026-12-05), step 3 reads 102.6 GB and writes 24.9 GB in place of 95.4
and 16.8, and took 54.9 seconds against 43.4 in one build of mainnet on
24 cores; on testnet4 it grew from 1.1 to 1.2 seconds, and the whole build
did not change beyond the spread of the runs. The files other than
`spenders.dat` have the same bytes.

Measured alone on mainnet on the files that step 2 left (past the cache),
with the memory and the bytes read and written:

| | 24 cores | 4 cores, 8 GB allowed |
|---|---|---|
| Step 3, most memory | 5.8 GB | 1.9 GB |
| Step 3, read and written | 95.5 GB and 16.8 GB | the same |
| Step 5, most memory | 17.4 GB | 4.6 GB |
| Step 5, read and written | 35.7 GB and 17.9 GB | 71.5 GB and 17.9 GB |
| Step 4, most memory | 11.3 GB | 3.3 GB |
| Step 4, read and written | 161.9 GB and 49.0 GB | the same |

The threads of step 3 spent 38% of their time in the reads and 60% in the
kernel; those of step 4 spent 40 to 49% in the sort, 21 to 25% in the reads
and 13 to 18% in the encoding. The small machine was given a budget of 5 GB
for each step: step 5 then makes 5 groups of buckets and reads `txids.dat`
6 times.

## The build as one run

`Build.FirstBuild.firstBuild` runs the first build from start to end: the
map, steps 2, 3, 5 and 4, the manifest, and the removal of the temporary
files. It reads the machine once, at the start, and every step plans with
the same two numbers: the processors of the runtime, and a budget of half
the memory that the system has available. Under a memory limit of the
control group of the process (cgroup v2), the room under the limit counts
when it is smaller. The pages of files that the group holds are part of that
room, since the system takes them back when a program needs the memory. The
map of mainnet reads enough of them to fill a limit of 8 GB. When they
counted as used, a build in a container of 8 GB with no `--build-memory` had
a budget of 2 MB after its map, planned 524,177 bucket files, and was killed
in step 2 for lack of memory. A setting replaces either number. A setting of
memory is for the whole build, its map included: the steps get it less what
the process grew by during the map, and a setting that the map takes whole
stops the build before any step. What the process held before the build is
not counted: a test process holds what the specs before it left, and when
the setting was for the whole process, specs that built an index after specs
that left 2 GB had a budget of nothing. The build reports through a function
that it is given, with typed events: a step started, a part of a step is
done, a step is complete with its cost, a part of the files of step 2 is
deleted, the manifest is written. It writes no text: the program that calls
it decides what its user reads.

**What a start does.** A build can stop at any point: a crash, a loss of
power, a stop by the user. Each start looks at the folders and continues:

| The folders hold | A start |
|---|---|
| The manifest | does nothing, but deletes the temporary files that a build kept, when it is told to |
| A manifest that does not read, as one from before the checksums | as with no manifest: the first step that runs deletes it (rule 2) |
| Nothing | maps the chain, takes the best chain of the node's files less its last 100 blocks, writes the hash of its tip to `BUILD/tip`, and runs every step |
| `BUILD/tip` and no marker: a stop inside step 2 | takes the chain that ends with that block, and runs every step |
| The markers of the steps that were complete | takes the chain of the marker of step 2, and runs the steps without a marker. A step that stopped inside starts again from nothing |
| The four markers, and no manifest | checks the size of each file of the index against the markers, writes the manifest, and deletes the temporary files |
| A marker of step 2 whose chain the node's files do not hold any more | takes the chain of now, and runs every step again |
| A marker of step 2 whose blocks are at other places in the node's files | the node was reindexed: scans the same chain again, and runs every step again |
| A step to run that needs a part of the files of step 2 that the build deleted | scans the same chain again, once: this happens when a new version of the indexer changed the marker of step 3 or 5 |

So a build that starts again continues on the chain of its first start,
and never on the best chain of the moment: the node gets new blocks while
the build runs, and the indexer follows them when the build is complete.

Four rules make every state of the folders one of these:

1. A step checks its inputs before it deletes anything: their markers, the
   parts of the files of step 2 that are still there, and the size of each
   file. A step that cannot run leaves the folders as they are.
2. A step that runs deletes first the manifest and the markers of the
   steps after it, then its own marker and its files, those that the later
   steps wrote to the index, and the base files, the recent files and the
   fold journal of the follower (`Build.Step.startOver`). So the scan of a
   new build never has the old index beside it on the drive, and the first
   open of the new index does not undo a fold of the old one. It deletes no other file of the folder of
   the index, which can hold the node. A marker is written last, under
   another name, then renamed, and the folder is synced: it is there whole
   or not at all.
3. The build deletes a part of the files of step 2 when no step that is
   left needs it: the spend records after step 3, `txids.dat` after step 5.
   It writes the deletion into the marker of step 2 first, then deletes the
   files, so the marker never promises a file that is gone.
4. The manifest is written after the four markers, and the funding
   records, the history records, the bits of step 3 and the folders of the
   steps are deleted after it. The manifest is the point after which the
   index is complete.

A marker starts with a line that names its step and the version of its
layout (`Build.Marker`). A marker of another version counts as no
marker, so the step runs again, and rule 2 deletes the markers of the
steps after it. Until the first release, a change of layout keeps the
version (edge case 21). The alternative, code that reads older markers,
would keep every older layout alive for files that a build deletes when
it is complete.

The markers of steps 4 and 5 also hold the checksums of the file that the
step wrote and of its table of first keys, and the build copies them into
the manifest. The table is read back once for its checksum. The checksum
of the file is made while the step writes it, from the memory of the
tasks: "The checksum beside the writes", above.

**The reindex check.** A reindex writes the blocks again, in an order that
the node chooses, so a block can be at another place with the same hash.
The marker of step 2 holds the SHA-256 of the places of every block and
undo record of its chain: the number of the file, the offset and the size,
4 bytes each. A start compares it with the places that the map gives the
same chain, and step 3 compares it again before it reads any block. The
digest of mainnet is a hash of 23.5 MB, which took 91 milliseconds. The
place of the tip alone would be cheaper, but a reindex can leave the last
block where it was and move the others.

**Room on the drive.** The build deletes each temporary file as soon as no
step needs it. A setting keeps them all, for measures. The room that the
build of mainnet to height 980,205 takes above what the drive held before,
with the files of the build and of the index on one drive (2026-12-25,
from the sizes of the files, and the free room of the drive agrees):

| After | Room | What changed |
|---|---|---|
| Step 2 | 235.1 GB | the bucket files, 162.4 GB; `ids.dat`, 47.9 GB; `txs.dat` and `txids.dat`, 12.0 GB each; `undo-groups.dat`, 0.8 GB |
| Step 3 | 260.6 GB | `blocks.dat`, `spenders.dat` and the bits |
| Step 5 | 227.6 GB | the spend records deleted, 51.1 GB; the file of ids written, 18.0 GB |
| Deletion of `txids.dat` | 215.6 GB | |
| Step 4 | 264.7 GB, the peak | the address file and its table, 49.2 GB |
| The manifest | 152.9 GB | the build folder deleted: the index alone |

Before the chunks of "Smaller bucket files", the bucket files had 241.8 GB,
and the peak was 338 GB, at the end of step 3. The peak is now at the end
of step 4: the funding and the history records, 111.3 GB, are there until
the manifest is on the drive, since a build that stops inside step 4 starts
the step again. On testnet4 at 167,856 the build peaks at 2.8 GB, and the
index has 1.6 GB. With the 901 GB of the node's block and undo files, the
build needs 1.17 TB.

**Measures of the whole build.** Measured on mainnet to height 978,084:
978,085 blocks, 1,488,907,589 transactions and 4,038,492,113 outputs, each
run from an empty folder. The small machine is simulated with
`systemd-run --user --scope -p MemoryMax=8G -p MemorySwapMax=0 taskset -c
0-3`, a budget of 5 GB, and the node's files dropped from the page cache
first. On 24 cores with a budget of 30 GB (2026-12-05), the whole build
took 573.1 seconds: map 3.8, step 2 396.8, step 3 54.9, step 5 23.4,
step 4 91.1; the first of the builds of 2026-12-06 took 475 seconds
("Why the runtime keeps its default options, all but three" has the
eight builds). Inside 4 cores and 8 GB (2026-12-04) it took 710 seconds,
of which step 2 464, with 4.6 GB at most, in step 5. Every run wrote the
same bytes, and so did a build that was stopped with SIGINT inside step 2
and started again.

The steps of the whole build hold what the steps before them left in the
process: 0.83 GB after step 2 on the small machine, which is not memory of
the collector. So each step gets the budget less what the process holds
beyond what it held when the build read the machine. Without this, step 5
held 5.5 GB on the small machine.

**The build of 2026-12-25.** Four whole builds of mainnet to height 980,205
on 24 cores, one after the other, each right after a trim. The program of
before is the one of 5a2f893, and the ten files of the index have the same
bytes in all four:

| | Before | With the checksums beside the writes and two hashes at once | With the block totals and the smaller bucket files | The same, with the budget of the first |
|---|---|---|---|---|
| Whole build | 501.0 s | 446.3 | 400.1 | 385.0 |
| Step 2 | 310.5 s | 319.3 | 269.1 | 253.1 |
| Step 3 | 47.0 s | 42.6 | 44.4 | 44.0 |
| Step 5 | 28.4 s | 16.9 | 17.4 | 17.4 |
| Step 4 | 109.7 s | 61.9 | 64.7 | 64.9 |
| Processor time | 2,927 s | 2,681 | 2,840 | 2,869 |
| Budget of a step | 16.6 GB | 16.2 | 18.6 | 16.0 |
| Most memory | 14.5 GB | 14.3 | 16.2 | 14.0 |
| Written | 407 GB | 407 | 328 | 328 |

A build with no `--build-memory` takes half of what is free, so its memory
follows the machine: the last column is the fair comparison. The build of
Bitcoin Cash, to height 981,658, took 102 seconds.

The same program inside 4 cores and 8 GB, with no `--build-memory`, took 631
seconds: step 2 377.0, step 3 57.6, step 5 29.2 and step 4 164.0. Its budget
was 4.0 GB, and it held 3.9 GB at most, in step 5.

**The drive decides step 2.** The same build on 24 cores took 279 to 535
seconds in step 2, the 897 GB of the node's files read at 1.7 to 3.2 GB a
second, while steps 3 and 4 stayed within 43 to 47 and 96 to 123 seconds.
Neither the code (an old commit and a new one took the same time), nor the
load of the machine, nor the heat of the drive explained it. The drive of
the development machine is encrypted with LUKS without the option
`discard`, so no TRIM reached it, and each build writes and deletes about
350 GB on it. After the volume was given discards (`cryptsetup refresh
--allow-discards --persistent`) and `fstrim /` freed 755.6 GiB, the next
build went faster than any before, with the same bytes: step 2 279
seconds at 3.22 GB a second, the whole build 426 seconds, though the drive
was as hot as in the slow runs. This is one run; a drive that slowed with
each build points to the missing TRIM. A drive of flash under disk
encryption should receive TRIM, at least once a week (`fstrim.timer`), for
the build to keep its speed. A series of runs on one drive also slows as it
goes, so compare two builds in the order A B B A.

**The file of undo groups in the build.** Step 2 computes the CRC-32C of
each group of undo entries and writes `undo-groups.dat`. The build with it
took the same time as the build without it, within the spread of the runs
(2026-12-02, in turn A B B A, right after a trim): step 2 287 to 296
seconds against 287 to 291 on 24 cores, and the time of the threads in the
scanner grew by 1% at most. The files were the same bytes, and
`undo-groups.dat` the same on 24 cores and on 4.

**The table of ids in the build.** The scanner gives the whole id of each
transaction, which it computes anyway, in an array of its own, and step 2
writes it at its place in `ids.dat`, as it writes `txs.dat`: on mainnet at
978,084, 72.3 GB of flat files in place of 24.6, and 305.8 GB of writes in
all in place of 258.1. The step allocates the file whole at its start. A
scan holds 32 bytes more for each transaction of its arrays, 2.1 MB, which
the plan counts. In turn A B B A (2026-12-04), the table cost step 2 35
seconds on average on 24 cores, 12%, and the whole build 8% (411 and 436
seconds before, 454 and 461 with it); inside 4 cores and 8 GB, step 2 took
50 seconds more (464 against 415) and the whole build 52 seconds more (710
against 659), 8%. Steps 3, 5 and 4 took the same time. The threads of
step 2 spent as long in the scanner and 1,700 to 2,500 seconds more in the
writes: the step writes 48 GB more on the drive that it reads 897 GB from,
and the drive limits it. The most memory of each step stayed within 0.4 GB.

**What the steps leave in memory.** What the steps leave is mostly memory
that the C library keeps free in its arenas after the threads of a step
freed it, and the next step reuses it in part. With glibc 2.43, a program
of 16 threads that took and freed 1 to 24 MB at a time held 860 MB after
it freed everything, and `malloc_trim` gave none of it back. So the
memory that is taken out can leave a step less than it needs on a smaller
budget: inside 4 cores and 8 GB, the process held 0.84 to 1.05 GB more at
the start of steps 3, 5 and 4, and step 4 needs its largest bucket, 1.0
GB, and the bits, 0.5 GB. With a budget of 2 GB, step 4 would refuse a
bucket that fits the budget. A step is therefore given no less than it
needs at least, when the budget holds that: step 4 gets its largest
bucket, which then runs alone, and the process can be above the budget by
what it grew by, at most. A bucket that does not fit the budget itself is
refused, against the whole budget. Rejected: buffers given back to the
system as soon as they are freed (`mallopt` with a fixed threshold for
`mmap`). It left the program of 16 threads at 6 MB, but it made 25 MB
buffers that 4 threads took, filled and freed 6 to 12 times slower.

**One arena, given back at the end.** `malloc_trim` gives back the free
blocks inside every arena, but it shrinks the end of the main arena
only, and what the threads of a step free stays at the end of their own
arenas. The program serves after the build, so it kept that memory as
long as it ran: on testnet4, 1,414 MiB after a build on 24 cores and 721
MiB inside 4 cores and 8 GB, where a start on the built index holds 329
MiB. So every program that links the library has one arena, which every
thread shares: a constructor of `cbits/haskoin_indexer_memory.c` sets
it when the program loads, before the runtime starts its threads, since
a thread keeps the arena of its first `malloc`. Set at the start of the
build instead, it left 1,266 MiB. The build gives back what `malloc`
holds free at its end (`Build.Machine.giveBackFreeMemory`). The program
then held 375 and 241 MiB after the build, which took as long as before
and wrote the same bytes. In the program of 16 threads, one arena left 2
MiB after `malloc_trim` where the default left 386 MiB, and ran 0 to 20%
slower, where the fixed threshold ran 3 times slower. Between the steps,
a step still takes again what the steps before it freed, so the budget of
a step is as above. The measures of mainnet were made with an arena for
each thread, and are not measured again with one.

## Expected cost of the first build

| | Amount |
|---|---|
| Read from the node's files | 897 GB |
| Temporary files, written then read | 174.4 GB from step 2 and 0.5 GB from step 3, measured |
| Final files written | 152.9 GB, measured |
| Processor time | about 1 to 2 hours of one core, so a few minutes on 24 cores |

The disk decides the time: about 1.4 TB of sequential reads and writes. At
2 to 3 GB per second this is 10 to 15 minutes, when every step keeps the
disk busy. No build does that all the time, hence my estimate of 15 to 30
minutes for the whole build. The measure on the development machine (24
cores, an encrypted drive that receives TRIM) is 385 seconds, 6.4 minutes
("The build of 2026-12-25"); the same drive after a night of builds
without TRIM took up to 12 minutes with the build of 2026-12-06. Inside 4
cores and 8 GB the build takes 10.5 minutes. A slower drive or fewer cores
make the build longer in proportion, and an encrypted drive can lower the
rate. The rate of the reads is measured: on the development
machine, whose drive is encrypted, the scan of ids read the 787 GB of the
block files at 4.0 GB a second, with 24 tasks. The rate
of the writes is not measured yet. The folder of the temporary files is an
option: on a machine with a second drive, they can go there, which removes
most of the writes from the drive that holds the blocks.
