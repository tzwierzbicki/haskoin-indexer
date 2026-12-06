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
-- What the node says of itself: which program it is, and which release.
-- The indexer refuses a node of another chain than its network, and warns
-- of a node that is not the release that it is checked against.
--
-- == The problem
--
-- The indexer reads the block files, the undo files and @xor.dat@ of the
-- node. Their formats are internal to the program of the node, Bitcoin
-- Core or Bitcoin Cash Node: a release may change them without notice.
-- The readers are checked against one release of each
-- ('Haskoin.Indexer.Networks.Client'). With another one, the index could
-- be wrong, or the indexer could stop on a file that it cannot read.
--
-- The two programs also write files of the same format, and on regtest
-- the same first block: the indexer would read the files of a node of
-- Bitcoin Cash as those of Bitcoin, and serve its blocks as blocks of
-- Bitcoin. Both programs keep the default folder and the default ports of
-- Bitcoin Core on mainnet, so a user can point the indexer at the wrong
-- one by mistake.
--
-- == The design
--
-- The indexer asks the node its version (@getnetworkinfo@). A node is a
-- program that the indexer knows when its user agent has one part, named
-- as that program names it ('Haskoin.Indexer.Networks.agentName'), such as
-- @\/Satoshi:32.1.0\/@ or @\/Bitcoin Cash Node:29.2.0\/@, with the
-- comments of @-uacomment@ in parentheses after the version or without
-- them. A node whose user agent has a part of its own after that one,
-- such as @\/Satoshi:32.1.0\/Knots:20251110\/@, is another program,
-- whatever its version number.
--
-- * A program that the indexer knows, of another chain than the network
--   ('wrongClient'): the indexer refuses to start. Its files would be
--   read, but they are the blocks of another chain.
-- * Another program, which the indexer does not know: one line warns,
--   and the indexer goes on ('versionWarning'). It may be a node of the
--   right chain, such as Bitcoin Knots, which keeps the formats of
--   Bitcoin Core.
-- * The program of the network, of another release than the checked one:
--   one line warns too, and the indexer goes on. Another release may well
--   keep the formats, and the checksum of each undo record and the checks
--   of the readers would stop the indexer on most changes. A refusal
--   would stop a user who upgrades the node before the indexer is checked
--   against the new release.
--
-- Two versions are the same release when their major and minor numbers
-- are the same: 32.1.0 and 32.1.1 are both 32.1.
--
-- The indexer asks at its start, before the first build, and every 10
-- seconds while it serves ("Haskoin.Indexer.Follow.Node"). It warns when
-- a version comes that differs from the last one that the node gave
-- ('versionNews'): a node that starts again with the same version gives
-- no second line, and a node upgraded while the indexer runs gives one.
-- A node of another chain is refused at the start, and also while the
-- indexer serves, when the node's RPC did not answer at the start: the
-- follower then ends with the same sentence ('wrongClient').
module Haskoin.Indexer.Node.Version
  ( NodeVersion (..),
    describeRelease,
    releaseOf,
    clientOf,
    wrongClient,
    versionWarning,
    versionNews,
  )
where

import Data.List (find)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Indexer.Networks (Client (..), NetworkFacts (..), Release (..), clients, factsOf)
import Haskoin.Network.Data (Network (..))

-- | What the node says of its version (@getnetworkinfo@).
data NodeVersion = NodeVersion
  { -- | its version as a number, such as 320100 for Bitcoin Core 32.1.0
    -- and 29020000 for Bitcoin Cash Node 29.2.0
    -- ('Haskoin.Indexer.Networks.versionScale')
    number :: !Int,
    -- | its user agent, such as @\/Satoshi:32.1.0\/@
    agent :: !Text
  }
  deriving (Eq, Show)

-- | A release as both programs write it, such as @32.1@.
describeRelease :: Release -> String
describeRelease release = show release.major <> "." <> show release.minor

-- | The three numbers of a version number of a program.
versionOf :: Client -> Int -> (Int, Int, Int)
versionOf client number = (scaled `div` 10000, scaled `div` 100 `mod` 100, scaled `mod` 100)
  where
    scaled = number `div` client.versionScale

-- | The release of a version number of a program.
releaseOf :: Client -> Int -> Release
releaseOf client number = let (major, minor, _) = versionOf client number in Release {major, minor}

-- | A version as the program writes it in its user agent, such as
-- @29.2.0@.
describeVersion :: Client -> Int -> String
describeVersion client number = let (major, minor, third) = versionOf client number in show major <> "." <> show minor <> "." <> show third

-- | The program that the indexer knows whose user agent this is: a single
-- part with the name of the program. The comments of @-uacomment@ cannot
-- hold a slash.
clientOf :: Text -> Maybe Client
clientOf agent = case T.splitOn "/" agent of
  ["", part, ""] -> find (\client -> (client.agentName <> ":") `T.isPrefixOf` part) clients
  _ -> Nothing

-- | The sentence that refuses a node of a program that serves another
-- chain than the network, given how the program names the address of
-- the RPC of the node, or 'Nothing' for any other node.
wrongClient :: String -> Network -> NodeVersion -> Maybe String
wrongClient address network version = case clientOf version.agent of
  Just found
    | found.chain /= expected.chain ->
        Just ("The node at " <> address <> " is " <> found.name <> " " <> describeVersion found version.number <> ", and --net " <> network.name <> " is " <> expected.chain <> ": give the data folder and the RPC of a node that runs " <> expected.name <> ".")
  _ -> Nothing
  where
    expected = (factsOf network).client

-- | The line that warns of a node that is not the checked release of the
-- program of the network, or 'Nothing' for a node of that release.
versionWarning :: Client -> NodeVersion -> Maybe String
versionWarning expected version
  | clientOf version.agent /= Just expected =
      Just ("The node names itself " <> T.unpack version.agent <> ", which is not " <> expected.name <> ", and the indexer is checked against " <> expected.name <> " " <> checked <> " only. It goes on, but another node can write its block and undo files in other formats: the index could be wrong, or the indexer could stop on files that it cannot read.")
  | releaseOf expected version.number /= expected.checked =
      Just ("The node is " <> expected.name <> " " <> describeVersion expected version.number <> ", and the indexer is checked against " <> expected.name <> " " <> checked <> " only. It goes on, but another version can change the formats of the block and undo files, which are internal to " <> expected.name <> ": the index could be wrong, or the indexer could stop on files that it cannot read.")
  | otherwise = Nothing
  where
    checked = describeRelease expected.checked

-- | The line to write when the node gives a version, given the program of
-- the network and the last version that the node gave, if any: the
-- warning of a version that is new and not the checked release of that
-- program ('versionWarning'), and nothing for the version that it gave
-- last.
versionNews :: Client -> Maybe NodeVersion -> NodeVersion -> Maybe String
versionNews expected before now
  | before == Just now = Nothing
  | otherwise = versionWarning expected now
