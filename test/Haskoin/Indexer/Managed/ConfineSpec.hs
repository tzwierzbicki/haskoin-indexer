{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The confinement of the node, with no child: what the probe of the
-- system means, the lines that say it, the rule of a node, and the
-- loader and libraries of a program. "Haskoin.Indexer.Managed.SpawnSpec"
-- confines real children.
module Haskoin.Indexer.Managed.ConfineSpec (spec) where

import Control.Exception (displayException)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Managed.Confine
import Haskoin.Indexer.Managed.Spawn (Call (..), ConfineFailure (..), Grant (..), How (..), Probe (..), Reach (..))
import System.Posix.Signals (sigSYS)
import Test.Hspec

spec :: Spec
spec = do
  systemSpec
  linesSpec
  ruleSpec
  programSpec

systemSpec :: Spec
systemSpec = describe "what the system gives to confine a node" $ do
  it "is Landlock with the filter when every call of the probe worked" $
    systemOf Probe {abi = 8, filterBuilt = True, stopped = Nothing} `shouldBe` Confines 8 True
  it "is Landlock alone on a processor for which the build has no filter" $
    systemOf Probe {abi = 8, filterBuilt = False, stopped = Nothing} `shouldBe` Confines 8 False
  it "is no Landlock when the kernel refuses the question of its ABI" $
    systemOf Probe {abi = 0, filterBuilt = True, stopped = Just (Query, Refused "Function not implemented")}
      `shouldBe` NoLandlock (Refused "Function not implemented")
  it "is no Landlock when a filter of system calls ends the process that asks the question" $
    systemOf Probe {abi = 0, filterBuilt = True, stopped = Just (Query, Ended sigSYS)} `shouldBe` NoLandlock (Ended sigSYS)
  it "is a failure when a call after the question fails" $
    systemOf Probe {abi = 8, filterBuilt = True, stopped = Just (Restrict, Refused "Argument list too long")}
      `shouldBe` CannotConfine Restrict (Refused "Argument list too long")
  it "is a failure when the filter cannot be set" $
    systemOf Probe {abi = 8, filterBuilt = True, stopped = Just (Filter, Refused "Operation not permitted")}
      `shouldBe` CannotConfine Filter (Refused "Operation not permitted")

linesSpec :: Spec
linesSpec = describe "what the indexer says of the confinement of its node" $ do
  it "names the folder, the folders of the system, the Unix sockets and the ABI of a confined node" $
    describeSystem (Confines 8 True)
      `shouldBe` "The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI 8)."
  it "says that Unix sockets stay open on a processor without the filter" $
    describeSystem (Confines 8 False)
      `shouldBe` "The node is confined: it may write only in its folder, and read only there and in the folders of the system (Landlock ABI 8). On this processor, the indexer has no filter of Unix sockets: through them, the node can still reach the services of this user's session."
  it "gives the reason of the system for a node that is not confined" $
    describeSystem (NoLandlock (Refused "Function not implemented"))
      `shouldBe` "The node is not confined: this system does not give Landlock (Function not implemented), and the node may read and write every file of this user."
  it "names a filter of system calls that ends the question" $
    describeSystem (NoLandlock (Ended sigSYS))
      `shouldBe` "The node is not confined: this system does not give Landlock (a filter of system calls ends a process that asks for it), and the node may read and write every file of this user."
  it "names the call that failed and the option of a node of one's own, for a node that does not start" $
    displayException (ConfineFailure Restrict (Refused "Argument list too long"))
      `shouldBe` "it cannot be confined: landlock_restrict_self failed (Argument list too long). To run a node yourself instead, give its folder with --node"
  it "names the path of a rule that failed" $
    displayException (ConfineFailure (Rule "/srv/node") (Refused "Permission denied"))
      `shouldBe` "it cannot be confined: the rule of /srv/node failed (Permission denied). To run a node yourself instead, give its folder with --node"

ruleSpec :: Spec
ruleSpec = describe "the rule of a node" $ do
  it "gives its folder to write, the program to run, the system to read and run, and the resolver of names to read" $
    nodeRule downloaded
      `shouldBe` [ Grant "/home/u/.haskoin-indexer/btc/node" ReadWrite,
                   Grant "/home/u/.haskoin-indexer/bitcoin-core-32.1/bitcoind" ReadRun,
                   Grant "/usr" ReadRun,
                   Grant "/lib" ReadRun,
                   Grant "/lib32" ReadRun,
                   Grant "/lib64" ReadRun,
                   Grant "/libx32" ReadRun,
                   Grant "/bin" ReadRun,
                   Grant "/sbin" ReadRun,
                   Grant "/nix/store" ReadRun,
                   Grant "/gnu/store" ReadRun,
                   Grant "/etc" ReadOnly,
                   Grant "/run/systemd/resolve/stub-resolv.conf" ReadOnly,
                   Grant "/dev/null" ReadWrite,
                   Grant "/dev/urandom" ReadOnly,
                   Grant "/dev/random" ReadOnly
                 ]
  it "gives a library outside the folders of the system to read, the file alone" $
    -- After the 16 rules of the case above
    drop 16 (nodeRule downloaded {libraries = ["/usr/lib/x86_64-linux-gnu/libc.so.6", "/home/u/bitcoin/lib/libsecp256k1.so.2"]})
      `shouldBe` [Grant "/home/u/bitcoin/lib/libsecp256k1.so.2" ReadOnly]
  it "gives a loader outside the folders of the system to read and run, once though the loader lists itself" $
    drop 16 (nodeRule downloaded {loader = Just "/home/u/glibc/lib/ld-linux-x86-64.so.2", libraries = ["/home/u/glibc/lib/libc.so.6", "/home/u/glibc/lib/ld-linux-x86-64.so.2"]})
      `shouldBe` [Grant "/home/u/glibc/lib/ld-linux-x86-64.so.2" ReadRun, Grant "/home/u/glibc/lib/libc.so.6" ReadOnly]
  it "gives no rule of its own to a loader or a library in the store of Nix" $
    drop 16 (nodeRule downloaded {loader = Just "/nix/store/x-glibc/lib/ld-linux-x86-64.so.2", libraries = ["/nix/store/x-glibc/lib/libc.so.6"]})
      `shouldBe` []
  it "gives no rule of its own to a resolver of names in /etc" $
    -- After the folder, the program, the 9 folders of the system and /etc
    drop 12 (nodeRule downloaded {resolver = Just "/etc/resolv.conf"})
      `shouldBe` [Grant "/dev/null" ReadWrite, Grant "/dev/urandom" ReadOnly, Grant "/dev/random" ReadOnly]
  it "does not take a folder whose name begins with that of a folder of the system for it" $
    drop 16 (nodeRule downloaded {libraries = ["/usr2/lib/libc.so.6"]}) `shouldBe` [Grant "/usr2/lib/libc.so.6" ReadOnly]
  where
    -- The program that the indexer downloads, on a system of the usual
    -- layout whose resolver of names is a file of systemd
    downloaded =
      NodePaths
        { folder = "/home/u/.haskoin-indexer/btc/node",
          program = "/home/u/.haskoin-indexer/bitcoin-core-32.1/bitcoind",
          loader = Just "/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2",
          libraries = ["/usr/lib/x86_64-linux-gnu/libc.so.6", "/usr/lib/x86_64-linux-gnu/libm.so.6", "/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"],
          resolver = Just "/run/systemd/resolve/stub-resolv.conf"
        }

programSpec :: Spec
programSpec = describe "the loader and the libraries of a program" $ do
  it "reads the loader that a 64-bit program names" $
    elfInterpreter (hex (elf64 "03000000")) `shouldBe` Just "/lib/ld-test.so.1"
  it "finds no loader in a program linked statically, whose only segment is loaded" $
    elfInterpreter (hex (elf64 "01000000")) `shouldBe` Nothing
  it "reads the loader that a 32-bit program of the other order of bytes names" $
    elfInterpreter (hex elf32) `shouldBe` Just "/lib/ld.so.1"
  it "finds no loader in a script" $
    elfInterpreter "#!/bin/sh\nexec bitcoind \"$@\"\n" `shouldBe` Nothing
  it "takes the paths that the loader found, its own included, and not the code of the kernel nor a library not found" $
    listedLibraries
      ( unlines
          [ "\tlinux-vdso.so.1 (0x00007ffd5a1f2000)",
            "\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x000075bd1c600000)",
            "\tlibsecp256k1.so.2 => not found",
            "\t/lib64/ld-linux-x86-64.so.2 (0x000075bd1ca2e000)"
          ]
      )
      `shouldBe` ["/lib/x86_64-linux-gnu/libc.so.6", "/lib64/ld-linux-x86-64.so.2"]
  it "keeps the spaces of a path" $
    listedLibraries "\tlibx.so.1 => /home/u/my libs/libx.so.1 (0x000075bd1c600000)\n" `shouldBe` ["/home/u/my libs/libx.so.1"]
  where
    -- The head of a 64-bit little-endian ELF file with one program
    -- header of a type, and the name of a loader after it
    elf64 kind =
      mconcat
        [ -- magic, 64 bits, little-endian, version 1, then padding
          "7f454c46020101000000000000000000",
          -- a shared object for x86-64, version 1, no entry
          "03003e00010000000000000000000000",
          -- the program headers at 64, no section header, no flags
          "4000000000000000000000000000000000000000",
          -- 64 bytes of header, 1 program header of 56 bytes, no section
          "400038000100400000000000",
          -- the program header: its type, flags 4, at 120 (0x78) in the
          -- file and in memory
          kind,
          "04000000",
          "7800000000000000",
          "7800000000000000",
          "7800000000000000",
          -- 18 bytes in the file and in memory, aligned on 1
          "120000000000000012000000000000000100000000000000",
          -- at 120: "/lib/ld-test.so.1" and its zero
          "2f6c69622f6c642d746573742e736f2e3100"
        ]
    -- The head of a 32-bit big-endian ELF file (PowerPC) that names its
    -- loader
    elf32 =
      mconcat
        [ -- magic, 32 bits, big-endian, version 1, then padding
          "7f454c46010201000000000000000000",
          -- an executable for PowerPC, version 1, no entry
          "000200140000000100000000",
          -- the program headers at 52 (0x34), no section header, no flags
          "000000340000000000000000",
          -- 52 bytes of header, 1 program header of 32 bytes, no section
          "003400200001002800000000",
          -- the program header: PT_INTERP, at 84 (0x54), 13 bytes, flags 4
          "00000003000000540000005400000054",
          "0000000d0000000d0000000400000001",
          -- at 84: "/lib/ld.so.1" and its zero
          "2f6c69622f6c642e736f2e3100"
        ]
