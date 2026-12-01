{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Node.Version
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The version of the node, and the warning that the indexer gives when it
-- is not the one that the indexer is checked against.
--
-- == The problem
--
-- The indexer reads the block files, the undo files and @xor.dat@ of the
-- node. Their formats are internal to Bitcoin Core: a release may change
-- them without notice. The readers are checked against one release,
-- 'checkedRelease'. With another one, the index could be wrong, or the
-- indexer could stop on a file that it cannot read.
--
-- == The design
--
-- The indexer asks the node its version (@getnetworkinfo@) and warns
-- with one line when it is not the checked release, but goes on: another
-- release may well keep the formats, and the checksum of each undo
-- record and the checks of the readers would stop the indexer on most
-- changes. A refusal would stop a user who upgrades the node before the
-- indexer is checked against the new release.
--
-- Two versions are the same release when their major and minor numbers
-- are the same: 32.1.0 and 32.1.1 are both 32.1. Bitcoin Core numbers
-- its releases with the first two (its third number is 0 in 32.1), and
-- the README guarantees the indexer for 32.1. A node is Bitcoin Core
-- when its user agent has one part, named @Satoshi@, such as
-- @\/Satoshi:32.1.0\/@, with the comments of @-uacomment@ in parentheses
-- after the version or without them. A node whose user agent has a part
-- of its own after that one, such as @\/Satoshi:32.1.0\/Knots:20251110\/@,
-- is another client, whatever its version number: it gets the warning.
--
-- The indexer asks at its start, before the first build, and every 10
-- seconds while it serves ("Haskoin.Indexer.Follow.Node"). It warns when
-- a version comes that differs from the last one that the node gave
-- ('versionNews'): a node that starts again with the same version gives
-- no second line, and a node upgraded while the indexer runs gives one.
module Haskoin.Indexer.Node.Version
  ( NodeVersion (..),
    Release (..),
    checkedRelease,
    describeRelease,
    releaseOf,
    isBitcoinCore,
    versionWarning,
    versionNews,
  )
where

import Data.Text (Text)
import Data.Text qualified as T

-- | What the node says of its version (@getnetworkinfo@).
data NodeVersion = NodeVersion
  { -- | its version as a number: 10,000 times the major number, plus 100
    -- times the minor number, plus the third number, such as 320100 for
    -- 32.1.0
    number :: !Int,
    -- | its user agent, such as @\/Satoshi:32.1.0\/@
    agent :: !Text
  }
  deriving (Eq, Show)

-- | A release of Bitcoin Core: its major and minor numbers.
data Release = Release
  { major :: !Int,
    minor :: !Int
  }
  deriving (Eq, Show)

-- | The release of Bitcoin Core that the indexer is checked against:
-- 32.1. The README names it too, at its head, in its requirements and in
-- its section on the configuration of Bitcoin Core. Change both
-- together, after the checks of @test\/data\/regtest\/README.md@ on a
-- node of the new release.
checkedRelease :: Release
checkedRelease = Release {major = 32, minor = 1}

-- | A release as Bitcoin Core writes it, such as @32.1@.
describeRelease :: Release -> String
describeRelease release = show release.major <> "." <> show release.minor

-- | The release of a version number.
releaseOf :: Int -> Release
releaseOf number = Release {major = number `div` 10000, minor = number `div` 100 `mod` 100}

-- | Whether a user agent is the one of Bitcoin Core: a single part, named
-- @Satoshi@. The comments of @-uacomment@ cannot hold a slash.
isBitcoinCore :: Text -> Bool
isBitcoinCore agent = case T.splitOn "/" agent of
  ["", part, ""] -> "Satoshi:" `T.isPrefixOf` part
  _ -> False

-- | The line that warns of a node that is not the checked release of
-- Bitcoin Core, or 'Nothing' for a node of that release.
versionWarning :: NodeVersion -> Maybe String
versionWarning version
  | not (isBitcoinCore version.agent) =
      Just ("The node names itself " <> T.unpack version.agent <> ", which is not Bitcoin Core, and the indexer is checked against Bitcoin Core " <> checked <> " only. It goes on, but another node can write its block and undo files in other formats: the index could be wrong, or the indexer could stop on files that it cannot read.")
  | releaseOf version.number /= checkedRelease =
      Just ("The node is Bitcoin Core " <> full version.number <> ", and the indexer is checked against Bitcoin Core " <> checked <> " only. It goes on, but another version can change the formats of the block and undo files, which are internal to Bitcoin Core: the index could be wrong, or the indexer could stop on files that it cannot read.")
  | otherwise = Nothing
  where
    checked = describeRelease checkedRelease
    -- As Bitcoin Core writes its version in its user agent
    full number = show (number `div` 10000) <> "." <> show (number `div` 100 `mod` 100) <> "." <> show (number `mod` 100)

-- | The line to write when the node gives a version, given the last one
-- that it gave, if any: the warning of a version that is new and not
-- the checked release, and nothing for the version that it gave last.
versionNews :: Maybe NodeVersion -> NodeVersion -> Maybe String
versionNews before now
  | before == Just now = Nothing
  | otherwise = versionWarning now
