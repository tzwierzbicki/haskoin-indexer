{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Program
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Which program the node of the indexer runs: what each @bitcoind@ that
-- the indexer finds says that it is, and the one that it chooses.
--
-- == The problem
--
-- Bitcoin Core and Bitcoin Cash Node both name their program @bitcoind@,
-- keep their files in @~\/.bitcoin@ and write files of the same format.
-- A machine may have one of them on its @PATH@ and the user start the
-- indexer on a network of the other. Run as the node of the indexer,
-- the program of the other chain would download the other chain, and on
-- regtest its files could not even be told apart: the indexer would
-- serve blocks of Bitcoin Cash as blocks of Bitcoin.
--
-- == The design
--
-- The indexer asks each program that it may run what it is
-- (@bitcoind --version@), before it runs it, and reads the first line
-- ('identityOf'): @Bitcoin Core daemon version v32.1.0 bitcoind@, or
-- @Bitcoin Cash Node Daemon version v29.2.0-07576013c@. 'choose' then
-- takes the program in the order of "Haskoin.Indexer.Managed.Fetch":
--
-- * The program of @--bitcoind@ is the user's choice: the program of the
--   other chain is refused, and the indexer stops with what it found.
-- * The @bitcoind@ of the @PATH@ and the one that the indexer downloaded
--   are found, not chosen: the program of the other chain is passed over,
--   with a line that says so, and the indexer goes on to the next one,
--   or to a download.
--
-- A program that names itself as neither, such as Bitcoin Knots, is run,
-- as the indexer follows a node of such a program that the user runs
-- ("Haskoin.Indexer.Node.Version"): it may well be a node of the right
-- chain. The line that names the program of the node says that it is
-- not the program of the network, and the RPC of the node warns again
-- once the node runs.
module Haskoin.Indexer.Managed.Program
  ( -- * What a program says that it is
    Identity (..),
    identityOf,
    otherChain,
    programName,

    -- * The program of the node
    Place (..),
    Bitcoind (..),
    choose,
    describeBitcoind,
  )
where

import Data.Char (isDigit)
import Data.List (find, isPrefixOf, partition)
import Data.Maybe (catMaybes, isJust, listToMaybe)
import Haskoin.Indexer.Networks (Client (..), NetworkFacts (..), clients, factsOf)
import Haskoin.Network.Data (Network (..))

-- | What a program says that it is, by the first line of what it writes
-- for @--version@.
data Identity
  = -- | a program that the indexer knows, with its version, such as
    -- @32.1.0@
    Known !Client !String
  | -- | another program, with the first line that it wrote, which may be
    -- empty
    Unknown !String
  deriving (Eq, Show)

-- | What a program is, from what it writes for @--version@: a program
-- that the indexer knows when the first line starts with its name and
-- gives a version after the word @version@, as both programs write it.
identityOf :: String -> Identity
identityOf output = case lines output of
  first : _
    | Just client <- find (\client -> (client.name <> " ") `isPrefixOf` first) clients,
      Just version <- versionIn (words first) ->
        Known client version
    | otherwise -> Unknown first
  [] -> Unknown ""
  where
    -- The numbers of the word after "version", without its v and what
    -- follows the numbers, such as the commit of a build
    versionIn = \case
      "version" : ('v' : word) : _ | version@(_ : _) <- takeWhile (\c -> isDigit c || c == '.') word -> Just version
      _ : rest -> versionIn rest
      [] -> Nothing

-- | The program of another chain than the network, with its version,
-- when a program says that it is one.
otherChain :: Network -> Identity -> Maybe (Client, String)
otherChain network = \case
  Known client version | client.chain /= (factsOf network).client.chain -> Just (client, version)
  _ -> Nothing

-- | A program for the user: its name when the indexer knows it.
programName :: Identity -> String
programName = \case
  Known client _ -> client.name
  Unknown _ -> "a bitcoind"

-- | Where the indexer found a program.
data Place
  = -- | the user gave it with @--bitcoind@
    Given
  | -- | it is the @bitcoind@ of the @PATH@
    OnPath
  | -- | the indexer downloaded it
    Downloaded
  deriving (Eq, Show)

-- | A program @bitcoind@ that the indexer found, and what it says that
-- it is.
data Bitcoind = Bitcoind
  { place :: !Place,
    path :: !FilePath,
    identity :: !Identity
  }
  deriving (Eq, Show)

-- | The program that the node of a network runs, given the program of
-- @--bitcoind@, the @bitcoind@ of the @PATH@ and the one that the indexer
-- downloaded, each when there is one: see the head of the module. 'Left'
-- with the sentence that refuses the program of @--bitcoind@; else the
-- lines that say which programs were passed over, and the program, or
-- 'Nothing' when there is none to run, which asks for a download.
choose :: Network -> Maybe Bitcoind -> Maybe Bitcoind -> Maybe Bitcoind -> Either String ([String], Maybe Bitcoind)
choose network given onPath downloaded = case given of
  Just found -> maybe (Right ([], Just found)) (Left . refusal found) (otherChain network found.identity)
  Nothing ->
    let (passed, kept) = partition (isJust . otherChain network . (.identity)) (catMaybes [onPath, downloaded])
     in Right ([refusal found other | found <- passed, Just other <- [otherChain network found.identity]], listToMaybe kept)
  where
    expected = (factsOf network).client
    refusal found (client, version) =
      "The bitcoind " <> whereFound found.place <> ", " <> found.path <> ", is " <> client.name <> " " <> version <> ", and --net " <> network.name <> " is " <> expected.chain <> ": " <> case found.place of
        Given -> "give the bitcoind of " <> expected.name <> ", or leave the option out, and the indexer finds or downloads one."
        _ -> "the indexer does not run it."

-- | The line that says which program the node of a network runs.
describeBitcoind :: Network -> Bitcoind -> String
describeBitcoind network found = case found.identity of
  Known client version -> "The node of the indexer is " <> client.name <> " " <> version <> ", the bitcoind " <> whereFound found.place <> ": " <> found.path <> "."
  Unknown line ->
    "The node of the indexer is the bitcoind " <> whereFound found.place <> ": " <> found.path <> ". It does not name itself " <> expected.name <> ": "
      <> if null line then "its --version says nothing." else "its --version says \"" <> line <> "\"."
  where
    expected = (factsOf network).client

-- | Where a program was found, after "the bitcoind".
whereFound :: Place -> String
whereFound = \case
  Given -> "of --bitcoind"
  OnPath -> "of the PATH"
  Downloaded -> "that the indexer downloaded"
