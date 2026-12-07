#!/bin/sh
# A program in the place of bitcoind, for the tests of what the indexer
# asks a program before it runs it. Asked --version, it does what Bitcoin
# Core 32.1 does: it makes its data folder, with a file settings.json in
# it, before it answers. Its data folder is the one of -datadir, or else
# the folder home/.bitcoin beside the program, which stands for the
# ~/.bitcoin of the user. It writes the folder of -datadir in the file
# datadir beside it, and answers with the line of the file version
# beside it.
here=$(dirname "$0")
data="$here/home/.bitcoin"
for argument in "$@"; do
  case "$argument" in
    -datadir=*)
      data=${argument#-datadir=}
      echo "$data" > "$here/datadir"
      ;;
  esac
done
mkdir -p "$data"
echo '{}' > "$data/settings.json"
cat "$here/version"
