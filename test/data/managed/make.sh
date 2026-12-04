#!/bin/sh
# Makes the archives of this folder again: README.md says what they are.
# The same bytes at each run, with GNU tar and gzip.
set -eu
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bitcoin-32.1/bin"
printf 'A release that is not one, for the tests of haskoin-indexer.\n' > "$work/bitcoin-32.1/README.md"
printf '#!/bin/sh\necho not bitcoin-cli\n' > "$work/bitcoin-32.1/bin/bitcoin-cli"
printf '#!/bin/sh\necho not a node\n' > "$work/bitcoin-32.1/bin/bitcoind"
chmod 755 "$work"/bitcoin-32.1/bin/*
same="--sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner"
tar -C "$work" $same --format=gnu -cf release.tar bitcoin-32.1
gzip -n -9 -c release.tar > release.tar.gz
# An archive of the layout of POSIX, with a path of more than 100 bytes,
# which that layout cuts in a prefix and a name
long=$(printf 'a-folder-with-a-name-of-fifty-bytes-0123456789abcd/%.0s' 1 2)
mkdir -p "$work/$long"
printf 'deep\n' > "$work/${long}the-file"
tar -C "$work" $same --format=ustar -cf ustar.tar "${long}the-file" bitcoin-32.1/bin/bitcoind
sha256sum release.tar.gz
