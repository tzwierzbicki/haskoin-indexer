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
-- The release of Bitcoin Core that the indexer downloads for the node
-- that it runs, and the SHA-256 of each of its archives.
--
-- == The problem
--
-- The indexer runs a node of its own by default
-- ("Haskoin.Indexer.Managed.Node"), and a machine may have no @bitcoind@.
-- The repository holds none: a program of 18 MB for each kind of
-- machine and each release would stay in its history for ever, and no
-- reader of a change could check it. The indexer downloads the archive
-- that Bitcoin Core publishes instead, and must know that it got the
-- right bytes.
--
-- == The design
--
-- This module holds, for each kind of machine, the name of the archive
-- of the checked release ('Haskoin.Indexer.Networks.bitcoinCore')
-- and its SHA-256, copied from the file @SHA256SUMS@ of that release,
-- which the builders of Bitcoin Core sign. The indexer keeps a download
-- only when its SHA-256 is the one written here
-- ("Haskoin.Indexer.Managed.Fetch"). So the source of the indexer decides
-- which program runs, as it would with the program in the repository,
-- and anyone can compare the hashes here with the signed list: the
-- README says how, in "The Bitcoin Core that the indexer downloads".
--
-- A new release of Bitcoin Core changes 'archives' and the checked
-- release of 'Haskoin.Indexer.Networks.bitcoinCore' together, after the
-- checks of @test\/data\/regtest\/README.md@ on a node of that release.
module Haskoin.Indexer.Managed.Release
  ( Archive (..),
    archives,
    archiveFor,
    megabytes,
    releaseName,
    releaseFolder,
  )
where

import Haskoin.Indexer.Networks (Client (..), bitcoinCore)
import Haskoin.Indexer.Node.Version (describeRelease)

-- | An archive of a release of Bitcoin Core for one kind of machine.
data Archive = Archive
  { -- | the release, such as @32.1@
    release :: !String,
    -- | the name of its file, as the list of hashes of the release gives it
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

-- | The release that the indexer downloads, as Bitcoin Core writes it:
-- the one that the indexer is checked against.
releaseName :: String
releaseName = describeRelease bitcoinCore.checked

-- | The name of the folder that keeps the @bitcoind@ of the release.
releaseFolder :: String
releaseFolder = "bitcoin-core-" <> releaseName

-- | The archives of the release, each with the name of the architecture
-- that GHC gives the machine ('System.Info.arch'). The hashes are those
-- of @SHA256SUMS@ of Bitcoin Core 32.1, and the sizes those of the files
-- that have these hashes. Only the machines of 64 bits
-- whose least significant byte comes first: the indexer runs on no
-- other.
archives :: [(String, Archive)]
archives =
  [ ("x86_64", archive "x86_64-linux-gnu" "61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963" 93921790),
    ("aarch64", archive "aarch64-linux-gnu" "7ed37c7373eb6aa3e3f72842596a1afeba1b223717033cade9842b25773e1922" 89188396),
    ("riscv64", archive "riscv64-linux-gnu" "bb2baffb815972e4ec8f188fa32bd76aec19a3b2c798c1f4093ad619de2d1388" 91705950)
  ]
  where
    archive machine sha256 size =
      let name = "bitcoin-" <> releaseName <> "-" <> machine <> ".tar.gz"
       in Archive
            { release = releaseName,
              name,
              url = "https://bitcoincore.org/bin/bitcoin-core-" <> releaseName <> "/" <> name,
              sha256,
              size,
              bitcoind = "bitcoin-" <> releaseName <> "/bin/bitcoind"
            }

-- | A count of bytes in MB of a million bytes, to the nearest.
megabytes :: Int -> Int
megabytes bytes = (bytes + 500000) `div` 1000000

-- | The archive for an architecture, as 'System.Info.arch' names it, or
-- 'Nothing' when the indexer knows none.
archiveFor :: String -> Maybe Archive
archiveFor machine = lookup machine archives
