# The seen set

**The problem.** In wallet mode the index keeps the history of the
addresses that it watches, and no other. When it starts to watch a new
address, it must know whether a block that it already folded paid that
address: if one did, the history of the address lies in blocks that the
index no longer reads, and it must search the chain for it before it
answers. The seen set answers that question. It holds a fingerprint of the
address key of every output of every folded block. It never says "not
seen" for a key that a folded block paid: that would be a wrong answer. It
may say "seen" for a key that no block paid, a false alarm: the wallet
index then takes the key for one whose history it lacks, and its answers
refuse that address ("The wallet index").

**The fingerprints.** A fingerprint is the first 6 to 12 bytes of an
address key, 48 to 96 bits, most significant byte first. The width is
chosen when the set is made, in whole bytes, 64 bits by default, and the
set keeps it for its life, written in its manifest: fingerprints of
another width are other numbers, and a wider set needs the bytes that
the fingerprints dropped. With n distinct fingerprints of w bits, a key
that no block paid is seen with a chance of n / 2^w. On Bitcoin, n is 1.57 billion: the
chance is 5.6 × 10⁻⁶ at 48 bits, 2.2 × 10⁻⁸ at 56 bits, 8.5 × 10⁻¹¹ at 64
bits, and 0 at 96 bits, where a fingerprint is the whole key.

**A run.** The set is runs of fingerprints. A run is sorted, holds each
fingerprint once, and is coded as the gaps between its fingerprints with a
Golomb-Rice code, in blocks of 4,096 bytes. Coded this way a fingerprint
takes about log2(2^w / n) + 1.5 bits: 35.0 bits at 64 bits on Bitcoin,
where a plain array takes 64 and a Bloom filter of the same chance of a
false alarm takes 1.44 × 33.5 = 48.2.

A block, in bytes:

| Bytes | Field |
|---|---|
| 0 and 1 | the count c of its fingerprints, most significant byte first, 1 to 32,745 |
| 2 | the Rice parameter k of the block, below the width in bits |
| 3 to 4,095 | the codes of the c − 1 gaps after the first fingerprint, bit by bit, the most significant bit of each byte first, then bits of 0 to the end |

The first fingerprint of a block is not in the block. The gap of a
fingerprint f(i) is d = f(i) − f(i−1) − 1, as the fingerprints of a block
all differ. Its code is d >> k bits of 0, a bit of 1, then the k low bits
of d, the most significant first. A block holds 32,745 fingerprints at
most: the first, and a code of one bit for each of the 32,744 bits after
the header, gaps of 0 with k = 0.

A file of a run is its blocks, then the first fingerprint of each block,
w bytes each: blocks × (4,096 + w) bytes. The reader holds the table of
first fingerprints in memory. A search by halves in it gives the one block
that can hold a fingerprint, at the place 4,096 × its number: no offset is
needed, as all blocks have one size.

**The parameter.** For gaps that fall as those of random points, the best
Rice parameter for a mean gap m is the largest k with 2^k ≤ 2 ln(φ) m =
0.9624 m (φ is the golden ratio). The simpler rule k = floor(log2 m) gives
the same k, but for a mean from 2^j to 1.039 × 2^j, where it gives j for
j − 1 and costs up to 0.04 bits a fingerprint. Each block has its own
parameter, which the coder takes from the mean gap of the block before it, and the
first block of a file from the size of its range over a count that the
caller gives. So a merge, which does not know how many fingerprints it
writes before their duplicates go, writes each block with the best
parameter for that block, and a block keeps its own parameter where the
fingerprints are denser or sparser than elsewhere. A parameter one step
off costs 0.33 to 0.42 bits a fingerprint, which a parameter of the whole
run, from a count that a merge must guess, would risk.

The coder is in C (`cbits/haskoin_indexer_seen.c`), on numbers of 128
bits, so that one code serves every width: from 72 bits on, the remainder
of a gap passes 64 bits. A coder in Haskell would need two words with
carries between them, a second path that a test must catch at each width,
and it was slower even at 56 bits: its decoder took 16.0 ns a fingerprint
and wrote nothing, the C 13.1 ns with each fingerprint written
(2026-12-07, one core).

The C has one second path all the same, at 64 bits, the default width.
There a fingerprint is loaded, stored and compared as one word of 64
bits, and two arrays merge in a loop of their own, which the compiler
makes without a branch that the processor cannot predict. The loop over
each byte into 128 bits took 59 % of a merge step of a first sync of
wallet mode (2026-12-12). Only the load, the store and the comparison of a
fingerprint change: the range of a run, the mean gap, the parameter and
the gaps of the decoder stay numbers of 128 bits, since at 64 bits they
reach 2^64 and more. The files are the same bytes as before. The specs
guard the second path: each literal case has its like at 64 bits, with the
edges of a merge (a fingerprint of 0, the largest one, a repeat or a
descent at each place), and the property of the merge and the check of the
kernel run at each width.

**The tree of runs.** The set is a log-structured merge tree:

- Each fold writes runs of tier 0, of the fingerprints of the outputs of
  its blocks: one for each 2^20 keys that they pay, most often one, so
  that the memory of a fold does not grow with the size of its blocks.
  The largest fold of 144 blocks of Bitcoin pays 1.7 million keys, and
  of Bitcoin Cash 3.7 million. The runs of a fold are
  committed together. They are sorted, coded and written at the same
  time, each in a thread of its own: 4 at most, and one for each core
  that `--cores` gives. A fold of a block that later leaves the chain is
  never taken out: its keys stay "seen", which can refuse an address for
  nothing, where a key taken out that another block paid would be a
  wrong answer.
- Four runs of one tier or more merge into one of the next tier.
- The base is one large run, cut in parts by the first bits of the
  fingerprint, each a file of 64 MiB at most. When the fresh runs, those
  of the tiers, pass half of the base, they merge with it into a new
  base: a flush.
- A merge whose output is larger than a part is written one part at a
  time, a step, each committed alone. A file of an input is deleted as
  soon as the parts written cover its range. So the memory of a step, its
  time and the room that the drive needs beside the set are those of one
  part, whatever the size of the set: the drive holds at most the base,
  the fresh runs and one part. The fresh runs hold mostly keys that the
  base does not, so the peak is little above the set.
- When the caller has to wait for the steps (the follower that is over
  the bound of its pile, or level with its node), it writes the next
  parts of the merge at once, each in a thread of its own: 4 at most, and
  one for each core that `--cores` gives. The parts do not overlap and
  their inputs do not change, so the files are those that one step after
  the other writes, byte for byte. One rename commits them all
  (`planParts`, `settleParts`). The price is up to 30 MB of memory for
  each part more, and room on the drive for 3 parts more, 192 MiB, until
  the commit.
- At most one merge of several steps runs at a time. A merge into one
  file, such as that of four small runs of tier 0, is done in one step,
  and goes first: it can come between two steps of the merge that runs,
  and it leaves that merge as it is, at the same part and with the same
  inputs. Folds come between two steps of a merge of several steps in
  normal work: the follower of wallet mode writes the steps beside its
  other steps, one at a time, and folds between two ("The follower of
  wallet mode", "The merges of the seen set"). The merge still ends
  after its own steps, whatever folds and merges of one step come
  between them.
- Beside a merge of several steps, a merge of one step takes the oldest
  runs of its tier that fit in a part, not all or none. More may wait:
  the first step of a flush compares the whole set with its checksums, 5
  s or so on Bitcoin, and the folds go on. All of them together would be
  a second merge of several steps, which waits for the end of the flush.
  Before this rule, they then passed the bound of the follower, and its
  thread of the steps did the rest of the flush in line: 40 s with every
  reader of the node idle, at block 838,179 of a first sync of Bitcoin
  (2026-12-24).
- One step at a time, and each name given once. A step and a fold take
  the name of their file and the number of their run from the same
  counters of the state (`next-file`, `next-run`). So the plan of a step
  takes its numbers out of the counters at once (`reserve`), and the
  folds after it take later ones: folds may commit while the file of
  the step is written in another thread. Between the plan and the
  commit of a step only folds may commit, which add runs of tier 0 and
  change no other run, no file and not the merge of several steps that
  runs. The step then commits on the state of that moment (`settle`),
  which is the state that the step committed first, then the folds,
  would have made: `settle` reads only the input runs, the output run,
  the merge of several steps and the order of the numbers, which a fold
  does not change. Before it commits, the store checks that its manifest
  is the one on the drive, that only folds came since the plan
  (`onlyFoldsSince`), and that the file is on the drive with the size
  that the step says; every commit, of a fold, an undo or a step, also
  checks the new state as a start does (`checkState`). A check that
  fails is a defect, and commits nothing. The reservation lives in the
  writer of the store alone, not in its manifest: the counters reach the
  drive with the next commit, and a step that never commits leaves its
  numbers unused in that run of the program.

A check reads, in each file whose part holds the fingerprint, the one
block that the table names: no read when the fingerprint is the first of
a block or lies below the first of the file. A key that is not seen costs
one read for each run. A check of many keys at once, such as the 100,001
addresses of a new account, reads each block once for all the keys that
fall in it.

**Crash.** A change of the set writes new files under new names, and has
the system put them on the drive. The caller then commits the new state in
its manifest, by one rename, and only then are the files that the new
state no longer names deleted, with no wait for the drive. A crash before
the commit leaves files that no manifest names; a crash after it leaves
files that the new state dropped. The start deletes both: every file of the folder with the name of
a file of the set that the manifest does not name. A step whose file
another thread wrote, and that never commits (its range of blocks ends by
a failure or a stop first), leaves a file that no state names: the
follower deletes it once the worker has stopped, if its state does not
name it and is past its name, and the manifest on the drive does not
name it; else, or when the delete itself fails (a manifest that cannot
be read, an unlink that the drive refuses), it deletes nothing and stops
for good, but for a stop of the program, which ends it as it came, and
leaves the file to the next start. A step that the
follower took keeps its file, whatever comes after, since its manifest
may be on the drive. A file is never written
twice, so a reader that holds a file open reads it whole while merges go
on: a snapshot of the set is its files, open.

**A new first sync.** A new first sync links the files of the set of the
generation before into its own folder: it starts with every key of that
set, and no copy. The link raises a number of the names (the lineage),
so the new files of the new generation never take the name of a file
that both folders hold. The start deletes the folder before once the new
generation is live, and the new writer then merges the linked runs as
any other.

**The manifest** of the set is text, one fact a line. This one holds a
base in two halves, run 1, a fresh run of tier 0, run 2,
and a flush of both into run 3, which has written its first half:

```
haskoin-indexer-seen 1
width 64
lineage 0
next-run 4
next-file 5
run 1 base
file seen-0-1 1 0 100 2 1f6b0c5a9e2d4478
file seen-0-2 1 1 90 2 c08e71d25b3a964f
run 2 fresh 0
file seen-0-3 0 0 10 1 7d4490ab13fe6c25
run 3 base
file seen-0-4 1 0 105 2 a2963be7045cd81f
merge 3 1 1 1 2
end
```

A `run` line gives the number of a run and its tier; its `file` lines give
each file in the order of the ranges: the name, the part as its count of
first bits and their value, the count of fingerprints, the count of
blocks and the checksum of the file (XXH64). A `merge` line names a merge of several steps that has not ended:
the run that it writes, the bits of its parts, the part that it writes
next, and the runs that it reads. The numbers of the next run and the next
file make each name new, and the lineage is the first number of a name.

The first step of a merge compares every file that the whole merge reads
with its checksum, before it writes, and stops at one that differs, which
ends the program (`DamagedFile`, the exit code 78): the merge would write
the fingerprints of a damaged file under a good checksum, and no later
try can mend it. The later steps compare nothing: each writes one part, and
would read the whole set again for it. So a merge of one step reads its
inputs twice, and a flush of any number of steps too. A start and a
lookup compare nothing.

## Measured

`bench/SeenSet.hs` built the set of each whole chain from the index of the
first build and the node's files, built for release, in a scope of 512 MB
with 4 threads: Bitcoin to height 978,084 (6,793 folds, 3.74 billion keys
of outputs, 1,566,177,066 distinct fingerprints) and Bitcoin Cash to
980,550 (1.07 billion keys, 368,626,338 distinct fingerprints). Bytes and
memory do not depend on the load of the machine; a time is the work of one
builder on one core, and is exact only for a build that ran alone.

**The share of a flush.** The fresh runs flush at half of the base. An
eighth was the first choice. Builds at 56 bits of 2026-12-07:

| Measure | Bitcoin, 1/8 | Bitcoin, 1/2 | Bitcoin Cash, 1/8 | Bitcoin Cash, 1/2 |
|---|---|---|---|---|
| Bytes of the set at the end | 5.37 GB | 5.48 GB | 1.35 GB | 1.37 GB |
| Largest bytes of its folder | 5.45 GB | 5.49 GB | 1.43 GB | 1.45 GB |
| Runs at the end | 8 | 14 | 10 | 5 |
| Bytes written | 93.8 GB | 58.2 GB | 21.0 GB | 13.8 GB |
| Work of the folds and the merges | 1,955 s | 1,451 s | 640 s | 539 s |
| Slowest step of a merge | 1.4 s | 1.4 s | 1.1 s | 1.1 s |
| Slowest fold with the steps after it | 84 s | 87 s | 20 s | 22 s |
| Largest live data of the heap | 40 MB | 37 MB | 49 MB | 49 MB |
| Largest resident memory | 279 MB | 256 MB | 173 MB | 168 MB |

At half, then, the peak on the drive is 0.6% higher on Bitcoin and 1.5% on
Bitcoin Cash, and the set 1 to 2% larger at rest, while a first sync writes
34 to 38% fewer bytes, 36 GB fewer on Bitcoin, in 16 to 26% less work, with
the same memory; a check reads about as many runs. A larger share, or no
flush before the end of a first sync, would keep more copies of keys in the
fresh runs: the runs of the folds of Bitcoin alone are 11.7 GB, twice the
set. A first sync at 1/2 that went on at 1/8 would flush once more at its
end, for checks of one run, and peak 3% higher: 5.63 GB on Bitcoin. One
share serves both.

**Checks.** On the sets of Bitcoin, 200 keys one at a time and a batch of
100,001 random keys, cold (the pages of the set dropped from the cache of
the system before each check):

| Runs that a check reads | 1 | 8 | 14 |
|---|---|---|---|
| A key that no block paid, cold | 0.13 ms | 0.77 to 1.04 ms | 0.96 to 0.98 ms |
| A key that a block paid, cold | 0.08 ms | 0.21 to 0.28 ms | 0.17 to 0.25 ms |
| A batch of 100,001 keys, cold | 1.37 s | 2.36 to 2.91 s | 3.27 to 3.30 s |
| The same, warm | 0.85 s | 1.25 to 1.28 s | 1.75 to 1.80 s |

The set of 1 run is that of 1/2 after one flush of all its runs. On
Bitcoin Cash, with 5 to 10 runs, a batch took 1.50 to 1.67 s cold: the
batch reads mostly blocks of the base. The whole check found every key of
the address file of the index in the set: 1,566,177,080 keys on Bitcoin
(14 pairs share a 56-bit fingerprint) and 368,626,339 on Bitcoin Cash.

**Following the chain.** The last 365 folds of each chain, a year, were
given again to a copy of the whole set, as when the indexer follows the
chain. On Bitcoin, 387.5 million keys, 1.06 million a day: at 1/8 the set
wrote 8.14 GB in the year, 22 MB a day, of which 5.28 GB one flush; its
slowest step took 0.9 s, and its slowest fold with the steps after it 87 s,
the flush. At 1/4 it wrote 3.18 GB, 9 MB a day, with no flush. A flush
writes the base again: at 1/8 about 9 times the bytes that the fresh runs
grow by, and at 1/2 about 3 times, whatever the size of the set. So at 1/2
the set of Bitcoin flushes every few years, and writes about 14 MB a day
(computed from the year at 1/8, not run). On Bitcoin Cash, 17.8 million
keys in the year: 138 MB at 1/8 and 134 MB at 1/2, no flush at either; a
fold with its steps took 0.6 s at most.

**Memory.** The writer holds the tables of first fingerprints, the width for
each block of 4 kB of the set (9.3 MB on Bitcoin at 56 bits, 39 MB at 96),
and two things, which overlap since a fold commits beside a merge step: a
step of a merge, about 1 MB read for each input and 24 bytes for each
fingerprint of the range that it merges, and the runs of a fold that are
written at the same time, 4 at most. A run is held as its fingerprints, the
width for each of its keys, copied when the keys are given and sorted where
they lie, with the blocks of one call of the coder, about 0.4 MB. It holds
2^20 keys at most, 8 MB at 64 bits: 36 to 40 MB for a group of 4 (computed,
not measured). The runtime of Haskell holds 3 to 12 times the live data,
most of it lost to the fragmentation of its large buffers. The live data
and the resident memory at each width are in the table of "The width".
A fold cut in runs of 2^20 keys does not grow with its blocks: on the
largest blocks of Bitcoin Cash, 7 folds joined in one run took 189 MB of
live data, against 13 MB cut.

**The width.** The size of a fingerprint is log2(2^w / n) + 1.5 bits, which
the run of Bitcoin confirms at 56 bits (a set of one run was 26.99 bits a
fingerprint where the formula gives 26.95); at 48 bits it makes a set of
3.7 GB (computed, not built). A batch of 100,001 keys, the addresses of a
new account, then refuses one of them by accident with a chance of 43% at
48 bits, 0.22% at 56 (1 account in 460) and 0.00085% at 64 (1 in 118,000).
64 bits are the default: a false alarm 256 times rarer, for 31% more bytes
at rest, 15 to 19% more bytes written and, where a build ran alone, 3% more
work. 48 bits would refuse an address of nearly every other new account.

Builds of 2026-12-08, with the policy above (a flush at 1/2, a run of a
fold for each 2^20 keys). On Bitcoin the builds ran beside other work of
the machine, so their times differ by the load as much as by the width.

| Measure | Bitcoin, 56 | Bitcoin, 64 | Bitcoin Cash, 56 | Bitcoin Cash, 64 | Bitcoin Cash, 72 | Bitcoin Cash, 96 |
|---|---|---|---|---|---|---|
| Bytes of the set | 5.48 GB | 7.17 GB | 1.37 GB | 1.78 GB | 2.10 GB | 3.21 GB |
| Bits for each distinct key | 28.0 | 36.6 | 29.7 | 38.7 | 45.6 | 69.7 |
| Largest bytes of its folder | 5.59 GB | 7.33 GB | 1.45 GB | 1.90 GB | 2.24 GB | 3.25 GB |
| Bytes written | 58.7 GB | 69.7 GB | 13.8 GB | 15.8 GB | 20.2 GB | 29.7 GB |
| Work of the folds and the merges | 1,855 s | 1,706 s | 459 and 466 s | 475 and 476 s | 528 s | 687 s |
| Largest resident memory | 217 MB | 329 MB | 132 and 135 MB | 148 and 159 MB | 181 MB | 318 MB |
| Largest live data of the heap | 23 MB | 28 MB | 15 MB | 16 MB | 17 MB | 22 MB |
| Tables of first fingerprints | 9.3 MB | 14.0 MB | 2.3 MB | 3.5 MB | 4.6 MB | 9.4 MB |

The whole check found every key of the address file in each set of 64 bits
or more. A false alarm of 64 bits is too rare to count, so a walk of
the address files counted the pairs of keys that share their first w bits
instead: they follow n(n − 1) / 2^(w+1) from 32 to 64 bits on both chains
(1,115,704 against 1,115,455 at 40 bits and 14 against 17.0 at 56 on
Bitcoin). The first bits of the keys are uniform, so the chance n / 2^w holds.

**The time of a first sync.** The first build reads and scans the whole
chain of Bitcoin in 289 s on 24 cores and 476 s on 4 (step 2), and that of
Bitcoin Cash in 87 s. The set takes 1,706 s of one core for Bitcoin (beside
other work) and 476 s for Bitcoin Cash (alone) at 64 bits: when the node
holds the chain, the set is the slowest part of a first sync of wallet
mode, by 3 to 7 times on Bitcoin and 5 to 7 on Bitcoin Cash. When the node
downloads the chain at the same time, the set keeps up with 500 blocks or
more a second. On Bitcoin, a merge cost about 63 ns for each fingerprint
written, of which the coder alone takes 39 (decode 13, merge 10, encode
16). A larger bound on a run of a fold lifts the speed most, but buys it
with memory: with a run for 7 folds, Bitcoin Cash took 220 s at 1/2 for 132
MB of live data in place of 49. The steps of a flush write parts that do
not overlap, and could run on several cores.
