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
-- The indexer runs a node of the networks of Bitcoin only
-- ('Haskoin.Indexer.Networks.ownNode'), and downloads no program of
-- Bitcoin Cash. A network of Bitcoin Cash needs @--node@, and refuses
-- @--node-data@ and @--bitcoind@, which are for a node that the indexer
-- runs, with or without @--node@: taken in silence, they would let a
-- user believe that the indexer runs that node. The indexer guesses no
-- folder for Bitcoin Cash: Bitcoin Cash Node keeps its files in
-- @~\/.bitcoin@ by default, as Bitcoin Core does, and the files of
-- mainnet and of regtest cannot tell the two chains apart.
--
-- 'firstStart' then says whether the indexer may start a node of its
-- own without a word. It may not when all of this holds: it has never
-- started one in this folder, no option says that the user wants one
-- (@--node-data@ or @--bitcoind@), and the machine shows a 'Sign' that
-- the user has a node. There are two signs: a node of the network has
-- its block files in the default folder of Bitcoin Core, or the @PATH@
-- has a @bitcoind@. The second is the wider one. It also holds for a
-- node whose files are elsewhere, such as one installed from a package,
-- which the indexer cannot find, and for a node that is stopped. Its
-- price is one question to a user who installed Bitcoin Core for the
-- indexer alone. The first sign is kept for a node whose program is not
-- on the @PATH@, and because the indexer can then name the folder to
-- give.
--
-- The indexer then asks, and takes any answer but yes for a no, as the
-- question says with @[y\/N]@ ("Haskoin.Indexer.Managed.Answer"). A program with no terminal cannot ask,
-- and stops with the two options to choose from. The rule is the same
-- for every network: on regtest a second node costs nothing, but a rule
-- with an exception is harder to tell.
module Haskoin.Indexer.Managed.Choice
  ( -- * From the options
    NodeChoice (..),
    nodeChoice,

    -- * The first start of a node of the indexer
    FirstStart (..),
    Sign (..),
    Facts (..),
    firstStart,
    question,
    refusal,
    cannotAsk,
  )
where

import Control.Applicative ((<|>))
import Haskoin.Indexer.Networks (Client (..), NetworkFacts (..), factsOf)
import Haskoin.Indexer.Node.Version (describeRelease)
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
nodeChoice options = case ((factsOf options.network).ownNode, options.node) of
  (Nothing, _)
    | Just _ <- options.nodeData -> Left (noOwnNode "--node-data gives the folder of a node that the indexer runs itself")
    | Just _ <- options.bitcoind -> Left (noOwnNode "--bitcoind gives the program of a node that the indexer runs itself")
  (Nothing, Nothing) -> Left ("The indexer runs no node of " <> client.chain <> ", and downloads none: " <> runYourOwn)
  (Just _, Just _)
    | Just _ <- options.nodeData -> Left (together "--node-data" "--node-data gives the folder of the node that the indexer runs itself")
    | Just _ <- options.bitcoind -> Left (together "--bitcoind" "--bitcoind gives the program of the node that the indexer runs itself")
  (_, Just folder) -> Right (TheirNode folder)
  (Just _, Nothing)
    | Just _ <- options.nodeRpc -> Left "The option --node-rpc needs --node DIR: it gives the RPC of a node that you run. The indexer reaches the node that it runs itself with no option."
    | otherwise -> Right OwnNode
  where
    client = (factsOf options.network).client
    together option what = "The options --node and " <> option <> " cannot be given together: --node names a node that you run, and " <> what <> "."
    noOwnNode what = "The option " <> what <> ", and the indexer runs no node of " <> client.chain <> ": " <> runYourOwn
    runYourOwn = "run " <> client.name <> " " <> describeRelease client.checked <> " yourself, and give its data folder with --node DIR."

-- | What the indexer does before it starts a node of its own.
data FirstStart
  = -- | it starts the node
    Start
  | -- | it asks first, for this sign
    Ask !Sign
  | -- | it should ask, for this sign, and cannot
    CannotAsk !Sign
  deriving (Eq, Show)

-- | A sign that the user has a node already.
data Sign
  = -- | A node of the network has its block files in this folder, the
    -- default data folder of Bitcoin Core.
    Files !FilePath
  | -- | the @PATH@ has this @bitcoind@
    Program !FilePath
  deriving (Eq, Show)

-- | What the indexer finds on the machine before it starts a node of its
-- own.
data Facts = Facts
  { -- | whether the data folder of its node is there: it started one before
    started :: !Bool,
    -- | The default data folder of Bitcoin Core, when a node of the
    -- network has its block files there.
    files :: !(Maybe FilePath),
    -- | the @bitcoind@ of the @PATH@, if any
    program :: !(Maybe FilePath),
    -- | whether the standard input is a terminal
    terminal :: !Bool
  }
  deriving (Eq, Show)

-- | Whether the indexer starts a node of its own at once, or asks: see
-- the head of the module. Of the two signs, the files come first: the
-- question then names the folder to give.
firstStart :: Options -> Facts -> FirstStart
firstStart options facts = case (Files <$> facts.files) <|> (Program <$> facts.program) of
  Just sign
    | not (facts.started || wanted) -> if facts.terminal then Ask sign else CannotAsk sign
  _ -> Start
  where
    wanted = any (/= Nothing) [options.nodeData, options.bitcoind]

-- | The question, given the network, the sign and the data folder of the
-- node of the indexer. The answer is read on the same line.
question :: Network -> Sign -> FilePath -> String
question network sign own =
  unlines
    [ case sign of
        Files theirs -> "A node of " <> network.name <> " has its files in " <> theirs <> ". The indexer uses a node that you run only when asked: --node " <> theirs <> " does that."
        Program path -> "This machine has Bitcoin Core: " <> path <> ". If you run a node of " <> network.name <> " with it, the indexer uses that node only when asked: --node DIR does that, with the data folder of the node.",
      "Without it, the indexer runs a node of its own, with its files in " <> own <> ", " <> chain <> "."
    ]
    <> "Run a node of its own? [y/N] "
  where
    chain
      | (factsOf network).regtest = "on a new chain"
      | otherwise = "which downloads the whole chain"

-- | What the indexer says after a no, given the sign.
refusal :: Sign -> String
refusal = \case
  Files theirs -> "Nothing was started. To use your node, start the indexer with --node " <> theirs <> "."
  Program _ -> "Nothing was started. To use your node, start the indexer with --node DIR, the data folder of the node."

-- | What the indexer says when it should ask and has no terminal, given
-- the network and the sign.
cannotAsk :: Network -> Sign -> String
cannotAsk network = \case
  Files theirs -> "A node of " <> network.name <> " has its files in " <> theirs <> ", and the indexer cannot ask whether to use it: its standard input is not a terminal. Give --node " <> theirs <> " to use that node, or " <> own
  Program path -> "This machine has Bitcoin Core, " <> path <> ", and the indexer cannot ask whether you run a node of " <> network.name <> " with it: its standard input is not a terminal. Give --node DIR to use a node that you run, with its data folder, or " <> own
  where
    own = "--node-data DIR to have the indexer run a node of its own in DIR."
