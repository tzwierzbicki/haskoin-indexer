#!/bin/sh
# A program in the place of bitcoind, for the tests of the start and the
# stop of the node of the indexer: it runs until SIGTERM, as a node does,
# and keeps its arguments, by which the indexer knows its node. Asked
# what it is, it names a program that the indexer does not know.
for argument in "$@"; do
  if [ "$argument" = "--version" ]; then
    echo "Fake node daemon version v0.0.0"
    exit 0
  fi
done
trap 'exit 0' TERM
while :; do sleep 0.1; done
