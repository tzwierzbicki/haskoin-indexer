{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Release
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The releases of Bitcoin Core and of Bitcoin Cash Node that the indexer
-- downloads for the node that it runs, and the SHA-256 of each of their
-- archives.
--
-- == The problem
--
-- The indexer runs a node of its own by default
-- ("Haskoin.Indexer.Managed.Node"), and a machine may have no @bitcoind@.
-- The repository holds none: a program of 14 to 18 MB for each kind of
-- machine, each program and each release would stay in its history for
-- ever, and no reader of a change could check it. The indexer downloads
-- the archive that the program publishes instead, and must know that it
-- got the right bytes.
--
-- == The design
--
-- This module holds, for the program of each chain
-- ('Haskoin.Indexer.Networks.Client'), the release that the indexer
-- downloads, and for each kind of machine the name of its archive and its
-- SHA-256, copied from the lists of hashes that the release signs: the
-- file @SHA256SUMS@ of Bitcoin Core 32.1, which its builders sign, and
-- the lists @SHA256SUMS.29.2.0.asc.NAME@ of Bitcoin Cash Node 29.2.0,
-- which two of its maintainers each sign. The indexer keeps a download
-- only when its SHA-256 is the one written here
-- ("Haskoin.Indexer.Managed.Fetch"). So the source of the indexer decides
-- which program runs, as it would with the program in the repository,
-- and anyone can compare the hashes here with the signed lists: the
-- README says how, in "The Bitcoin Core that the indexer downloads" and
-- "The Bitcoin Cash Node that the indexer downloads".
--
-- Each program has a folder of its own in the folder of the indexer,
-- named after the program and the release, as its t'Download' says: a
-- @bitcoind@ of one chain is never taken for one of the other.
--
-- A new release changes its t'Download' and the checked release of its
-- program in "Haskoin.Indexer.Networks" together, after the checks of
-- @test\/data\/regtest\/README.md@ or @test\/data\/bch-regtest\/README.md@
-- on a node of that release.
module Haskoin.Indexer.Managed.Release
  ( Download (..),
    Archive (..),
    downloadOf,
    archiveFor,
    megabytes,
  )
where

import Haskoin.Indexer.Networks (Client (..), bitcoinCashNode, bitcoinCore)
import Haskoin.Indexer.Node.Version (describeRelease)

-- | The release of a program that the indexer downloads, with its
-- archives.
data Download = Download
  { -- | the program, for the user, such as @Bitcoin Core@
    program :: !String,
    -- | the release, as the names of its archives write it: @32.1@ for
    -- Bitcoin Core, @29.2.0@ for Bitcoin Cash Node
    release :: !String,
    -- | the folder that keeps its @bitcoind@, in the folder of the indexer
    folder :: !String,
    -- | its archives, each with the name of the architecture that GHC
    -- gives the machine ('System.Info.arch')
    archives :: ![(String, Archive)]
  }
  deriving (Eq, Show)

-- | An archive of a release for one kind of machine.
data Archive = Archive
  { -- | the name of its file, as the list of hashes of the release gives it
    name :: !String,
    -- | where it is downloaded from
    url :: !String,
    -- | its SHA-256, in hex
    sha256 :: !String,
    -- | Its size in bytes: what the indexer tells the user before a
    -- download. The hash is the check, not the size.
    size :: !Int,
    -- | the path of @bitcoind@ in it
    bitcoind :: !FilePath
  }
  deriving (Eq, Show)

-- | The release that the indexer downloads for the node of a program.
-- There are two programs, one for each chain: any other than Bitcoin Cash
-- Node gets Bitcoin Core.
downloadOf :: Client -> Download
downloadOf client
  | client == bitcoinCashNode = cashNode
  | otherwise = core

-- | The archive of a release for an architecture, as 'System.Info.arch'
-- names it, or 'Nothing' when the program publishes none.
archiveFor :: Download -> String -> Maybe Archive
archiveFor download machine = lookup machine download.archives

-- | Bitcoin Core 32.1, the checked release of 'bitcoinCore', from
-- @bitcoincore.org@. The hashes are those of @SHA256SUMS@ of the release,
-- and the sizes those of the files that have these hashes. Only the
-- machines of 64 bits whose least significant byte comes first: the
-- indexer runs on no other.
core :: Download
core =
  Download
    { program = bitcoinCore.name,
      release,
      folder = "bitcoin-core-" <> release,
      archives =
        [ ("x86_64", archive "x86_64-linux-gnu" "61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963" 93921790),
          ("aarch64", archive "aarch64-linux-gnu" "7ed37c7373eb6aa3e3f72842596a1afeba1b223717033cade9842b25773e1922" 89188396),
          ("riscv64", archive "riscv64-linux-gnu" "bb2baffb815972e4ec8f188fa32bd76aec19a3b2c798c1f4093ad619de2d1388" 91705950)
        ]
    }
  where
    release = describeRelease bitcoinCore.checked
    archive machine sha256 size =
      let name = "bitcoin-" <> release <> "-" <> machine <> ".tar.gz"
       in Archive
            { name,
              url = "https://bitcoincore.org/bin/bitcoin-core-" <> release <> "/" <> name,
              sha256,
              size,
              bitcoind = "bitcoin-" <> release <> "/bin/bitcoind"
            }

-- | Bitcoin Cash Node 29.2.0, of the checked release of 'bitcoinCashNode',
-- from the address that the download page of @bitcoincashnode.org@
-- gives: the release of the project on GitHub. The hashes are those of
-- the two signed lists of the release, and the sizes those of the files
-- that have these hashes. The project publishes no archive for Linux on
-- 64-bit RISC-V. Its names write the third number of the version, which
-- the checked release leaves out.
cashNode :: Download
cashNode =
  Download
    { program = bitcoinCashNode.name,
      release,
      folder = "bitcoin-cash-node-" <> release,
      archives =
        [ ("x86_64", archive "x86_64-linux-gnu" "23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc" 33409630),
          ("aarch64", archive "aarch64-linux-gnu" "27e177e5a07dc78c2c0d18798ea2e3925111955509ecdc476e828e7ce8f46383" 30660792)
        ]
    }
  where
    release = describeRelease bitcoinCashNode.checked <> ".0"
    archive machine sha256 size =
      let name = "bitcoin-cash-node-" <> release <> "-" <> machine <> ".tar.gz"
       in Archive
            { name,
              url = "https://github.com/bitcoin-cash-node/bitcoin-cash-node/releases/download/v" <> release <> "/" <> name,
              sha256,
              size,
              bitcoind = "bitcoin-cash-node-" <> release <> "/bin/bitcoind"
            }

-- | A count of bytes in MB of a million bytes, to the nearest.
megabytes :: Int -> Int
megabytes bytes = (bytes + 500000) `div` 1000000
