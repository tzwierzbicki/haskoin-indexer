# Packages in this folder

Each folder here is a package of Hackage that the build of `stack.yaml`
links in place of its release, because the release has a defect that
matters to the indexer and no release has its fix yet. A folder holds the
source of `stack unpack NAME-VERSION`, unchanged, plus the fix and nothing
else, with the license of the package. When a release has the fix, the
folder goes.

A build without the `stack.yaml` of this repository, such as one of the
package from Hackage with Cabal, links the releases instead. The code of
the indexer therefore keeps its own guard against each defect, and the
guard goes with the folder.

Leave the code of a folder as its authors wrote it, so that its diff
against the release stays the fix alone: a formatter run over the
repository must skip this folder.

## recv-0.1.3

recv is the package that Warp reads each connection with. Its source is
in `recv/` of <https://github.com/yesodweb/wai>, under the BSD 3-clause
license (`recv-0.1.3/LICENSE`). 0.1.3 is the version of the snapshot of
`stack.yaml`, and was the latest release on 2026-12-05.

**What differs.** One function, `mallocBS` of
`Network/Socket/BufferPool/Buffer.hs`, which takes the blocks of 16 KiB
that Warp receives the requests in. recv takes each block with `malloc`,
and a finalizer frees it once the garbage collector finds it dead. Here
it takes the block with `mallocPlainForeignPtrBytes`, pinned in GHC's
heap, with no finalizer. To see the difference:

```console
$ stack unpack recv-0.1.3 --to /tmp/pristine
$ diff -ru /tmp/pristine/recv-0.1.3 vendor/recv-0.1.3
```

**Why.** The collector does not count the bytes of a block from `malloc`.
A connection fills a block with about 200 small requests, in some 13 ms,
and minor collections come every millisecond: the block reaches the old
generation, and only a major collection frees it. A major collection
comes when the old generation has doubled, and each small request adds
about 2 bytes to it. On testnet4, inside 4 cores and 8 GiB, 16 clients
that asked `/health` without a pause for 5 minutes took the indexer from
150 to 2,899 MiB, and its answers a second fell to 223,000 in some 30 s,
from 287,000. In GHC's heap, the 16 KiB of each block count, the major
collections come as often as they should, and the same load left the
indexer at the memory of an idle one, 158 MiB, with 310,000 answers a
second (`architecture.md`, "The receive buffers in GHC's heap").

**Until then.** `freeReceiveBuffers` in `app/Main.hs` makes a major
collection every 10 seconds while the server runs. It bounds the blocks
of the recv of Hackage to those of 10 seconds, and has nothing to do with
this copy.

**When to delete it.** When a release of recv has the fix:

1. delete `vendor/recv-0.1.3` and its line in `extra-deps` of
   `stack.yaml`;
2. require that release in `package.yaml`, as `recv >= VERSION`, so that
   a build from Hackage gets it too;
3. remove `freeReceiveBuffers` from `app/Main.hs`, and say so in
   `architecture.md`.

If the snapshot moves to another version of recv before that, make the
change again on the source of that version, and check its diff as above.
