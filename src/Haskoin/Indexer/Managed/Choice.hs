{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Choice
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Which node the indexer uses: one that it runs itself, or one that the
-- user runs.
--
-- == The problem
--
-- By default the indexer runs a node of its own, so that a user needs to
-- know nothing of Bitcoin Core. A user who has a node already must be
-- able to name it, and must not get a second node, and a second download
-- of the chain, by forgetting an option.
--
-- == The design
--
-- 'nodeChoice' reads the options: @--node DIR@ names a node that the user
-- runs, and without it the indexer runs its own. The options that make
-- sense for one of the two only are refused with the other, with a
-- sentence that says which is which.
--
-- 'firstStart' then says whether the indexer may start a node of its
-- own without a word. It may not when all of this holds: it has never
-- started one in this folder, no option says that the user wants one
-- (@--node-data@ or @--bitcoind@), and a node of the network has its
-- files in the default folder of Bitcoin Core. The indexer then asks,
-- and takes any answer but yes for a no, as the question says with
-- @[y\/N]@. A program with no terminal cannot ask, and stops with the
-- two options to choose from.
module Haskoin.Indexer.Managed.Choice
  ( -- * From the options
    NodeChoice (..),
    nodeChoice,

    -- * The first start of a node of the indexer
    FirstStart (..),
    Facts (..),
    firstStart,
    question,
    saysYes,
    refusal,
    cannotAsk,
  )
where

import Data.Char (isSpace, toLower)
import Haskoin.Indexer.Options (Options (..))
import Haskoin.Network.Data (Network (..))

-- | The node of the indexer.
data NodeChoice
  = -- | a node that the user runs, with this data folder
    TheirNode !FilePath
  | -- | a node that the indexer runs
    OwnNode
  deriving (Eq, Show)

-- | The node that the options ask for, or why they cannot be followed.
nodeChoice :: Options -> Either String NodeChoice
nodeChoice options = case options.node of
  Just folder
    | Just _ <- options.nodeData -> Left (together "--node-data" "--node-data gives the folder of the node that the indexer runs itself")
    | Just _ <- options.bitcoind -> Left (together "--bitcoind" "--bitcoind gives the program of the node that the indexer runs itself")
    | otherwise -> Right (TheirNode folder)
  Nothing
    | Just _ <- options.nodeRpc -> Left "The option --node-rpc needs --node DIR: it gives the RPC of a node that you run. The indexer reaches the node that it runs itself with no option."
    | otherwise -> Right OwnNode
  where
    together option what = "The options --node and " <> option <> " cannot be given together: --node names a node that you run, and " <> what <> "."

-- | What the indexer does before it starts a node of its own.
data FirstStart
  = -- | it starts the node
    Start
  | -- | it asks first
    Ask
  | -- | it should ask, and cannot
    CannotAsk
  deriving (Eq, Show)

-- | What the indexer finds on the machine before it starts a node of its
-- own.
data Facts = Facts
  { -- | whether the data folder of its node is there: it started one before
    started :: !Bool,
    -- | whether a node of the network has its block files in the default
    -- data folder of Bitcoin Core
    theirs :: !Bool,
    -- | whether the standard input is a terminal
    terminal :: !Bool
  }
  deriving (Eq, Show)

-- | Whether the indexer starts a node of its own at once, or asks: see
-- the head of the module.
firstStart :: Options -> Facts -> FirstStart
firstStart options facts
  | facts.started || wanted || not facts.theirs = Start
  | facts.terminal = Ask
  | otherwise = CannotAsk
  where
    wanted = any (/= Nothing) [options.nodeData, options.bitcoind]

-- | The question, given the network, the default data folder of Bitcoin
-- Core and the data folder of the node of the indexer. The answer is
-- read on the same line.
question :: Network -> FilePath -> FilePath -> String
question network theirs own =
  unlines
    [ "A node of " <> network.name <> " has its files in " <> theirs <> ". The indexer uses a node that you run only when asked: --node " <> theirs <> " does that.",
      "Without it, the indexer runs a node of its own, with its files in " <> own <> ", which downloads the whole chain."
    ]
    <> "Run a node of its own? [y/N] "

-- | Whether an answer to the question is a yes: @y@ or @yes@, in any
-- case. Anything else is a no, the empty answer too.
saysYes :: String -> Bool
saysYes answer = map toLower (filter (not . isSpace) answer) `elem` ["y", "yes"]

-- | What the indexer says after a no, given the default data folder of
-- Bitcoin Core.
refusal :: FilePath -> String
refusal theirs = "Nothing was started. To use your node, start the indexer with --node " <> theirs <> "."

-- | What the indexer says when it should ask and has no terminal, given
-- the default data folder of Bitcoin Core.
cannotAsk :: Network -> FilePath -> String
cannotAsk network theirs = "A node of " <> network.name <> " has its files in " <> theirs <> ", and the indexer cannot ask whether to use it: its standard input is not a terminal. Give --node " <> theirs <> " to use that node, or --node-data DIR to have the indexer run a node of its own in DIR."
