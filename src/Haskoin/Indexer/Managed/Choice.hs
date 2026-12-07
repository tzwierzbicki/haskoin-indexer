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
-- know nothing of Bitcoin Core or of Bitcoin Cash Node. A user who has a
-- node already must be able to name it, and must not get a second node,
-- and a second download of the chain, by forgetting an option.
--
-- == The design
--
-- 'nodeChoice' reads the options: @--node DIR@ names a node that the user
-- runs, and without it the indexer runs its own, on every network. The
-- options that make sense for one of the two only are refused with the
-- other, with a sentence that says which is which.
--
-- 'firstStart' then says whether the indexer may start a node of its
-- own without a word. It may not when all of this holds: it has never
-- started one in this folder, no option says that the user wants one
-- (@--node-data@ or @--bitcoind@), and the machine shows a 'Sign' that
-- the user has a node. There are two signs: block files that may be
-- those of a node of the network are in @~\/.bitcoin@, the default
-- folder of both programs, or the @PATH@ has a @bitcoind@ that may run a
-- node of the network. The second is the wider one. It also holds for a
-- node whose files are elsewhere, such as one installed from a package,
-- which the indexer cannot find, and for a node that is stopped. Its
-- price is one question to a user who installed the program for the
-- indexer alone. The first sign is kept for a node whose program is not
-- on the @PATH@, and because the indexer can then name the folder to
-- give.
--
-- A sign of the other chain is no sign: a @bitcoind@ that says that it
-- is the program of the other chain ("Haskoin.Indexer.Managed.Program"),
-- and block files whose first record starts with the magic bytes of
-- other networks only, such as those of the testnet4 of the other chain
-- ('filesSign'). On mainnet and on regtest, the files of the two chains
-- start with the same magic bytes: only a walk of every block file, to
-- the block where the chains split, would tell them apart, which takes
-- seconds on flash and much longer on a disk that turns, for a question.
-- The question then names both networks, and says that the files do not
-- tell them apart; @--node@ on the wrong folder is refused at its start,
-- by the name of the node and by that block ("Haskoin.Indexer.Node.Splits").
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
    filesSign,
    programSign,
    firstStart,
    question,
    refusal,
    cannotAsk,
  )
where

import Control.Applicative ((<|>))
import Data.List (intercalate)
import Haskoin.Indexer.Managed.Program (Bitcoind (..), otherChain, programName)
import Haskoin.Indexer.Options (Options (..))
import Haskoin.Indexer.Networks (NetworkFacts (..), factsOf)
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
  Just _
    | Just _ <- options.nodeData -> Left (together "--node-data" "--node-data gives the folder of the node that the indexer runs itself")
    | Just _ <- options.bitcoind -> Left (together "--bitcoind" "--bitcoind gives the program of the node that the indexer runs itself")
  Just folder -> Right (TheirNode folder)
  Nothing
    | Just _ <- options.nodeRpc -> Left "The option --node-rpc needs --node DIR: it gives the RPC of a node that you run. The indexer reaches the node that it runs itself with no option."
    | otherwise -> Right OwnNode
  where
    together option what = "The options --node and " <> option <> " cannot be given together: --node names a node that you run, and " <> what <> "."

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
  = -- | Block files of the network may be in this folder, the default
    -- data folder of both programs: those of a node of the network, or
    -- of one of these other networks, whose files start with the same
    -- magic bytes (none on testnet4).
    Files !FilePath ![Network]
  | -- | the @PATH@ has this @bitcoind@, of the program of this name
    Program !FilePath !String
  deriving (Eq, Show)

-- | What the indexer finds on the machine before it starts a node of its
-- own.
data Facts = Facts
  { -- | whether the data folder of its node is there: it started one before
    started :: !Bool,
    -- | the block files of @~\/.bitcoin@ that may be those of a node of
    -- the network, if any ('filesSign')
    files :: !(Maybe Sign),
    -- | the @bitcoind@ of the @PATH@, when it may run a node of the
    -- network
    program :: !(Maybe Sign),
    -- | whether the standard input is a terminal
    terminal :: !Bool
  }
  deriving (Eq, Show)

-- | The sign of the block files of a folder, given the network and the
-- networks whose magic bytes start the first record of its first block
-- file: none when these are networks other than this one, and else the
-- folder with the other networks that the files may be of. A first file
-- with no magic bytes that the indexer knows is a sign too: the indexer
-- asks rather than start a second node.
filesSign :: Network -> FilePath -> [Network] -> Maybe Sign
filesSign network folder found
  | null found || network.name `elem` names = Just (Files folder [other | other <- found, other.name /= network.name])
  | otherwise = Nothing
  where
    names = map (.name) found

-- | The sign of the @bitcoind@ of the @PATH@, for a network: none when it
-- says that it is the program of the other chain.
programSign :: Network -> Bitcoind -> Maybe Sign
programSign network found = case otherChain network found.identity of
  Nothing -> Just (Program found.path (programName found.identity))
  Just _ -> Nothing

-- | Whether the indexer starts a node of its own at once, or asks: see
-- the head of the module. Of the two signs, the files come first: the
-- question then names the folder to give.
firstStart :: Options -> Facts -> FirstStart
firstStart options facts = case facts.files <|> facts.program of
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
        Files theirs [] -> "A node of " <> network.name <> " has its files in " <> theirs <> ". The indexer uses a node that you run only when asked: --node " <> theirs <> " does that."
        Files theirs others -> nodeOf network others <> " has its files in " <> theirs <> ": the files of these networks look the same. If it is a node of " <> network.name <> ", the indexer uses it only when asked: --node " <> theirs <> " does that."
        Program path name -> "This machine has " <> name <> ": " <> path <> ". If you run a node of " <> network.name <> " with it, the indexer uses that node only when asked: --node DIR does that, with the data folder of the node.",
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
  Files theirs _ -> "Nothing was started. To use your node, start the indexer with --node " <> theirs <> "."
  Program _ _ -> "Nothing was started. To use your node, start the indexer with --node DIR, the data folder of the node."

-- | What the indexer says when it should ask and has no terminal, given
-- the network and the sign.
cannotAsk :: Network -> Sign -> String
cannotAsk network = \case
  Files theirs [] -> "A node of " <> network.name <> " has its files in " <> theirs <> ", and the indexer cannot ask whether to use it: its standard input is not a terminal. Give --node " <> theirs <> " to use that node, or " <> own
  Files theirs others -> nodeOf network others <> " has its files in " <> theirs <> ", and the indexer cannot ask whether to use it: its standard input is not a terminal. Give --node " <> theirs <> " to use that node, if it is a node of " <> network.name <> ", or " <> own
  Program path name -> "This machine has " <> name <> ", " <> path <> ", and the indexer cannot ask whether you run a node of " <> network.name <> " with it: its standard input is not a terminal. Give --node DIR to use a node that you run, with its data folder, or " <> own
  where
    own = "--node-data DIR to have the indexer run a node of its own in DIR."

-- | "A node of btc or of bch": a node of the network or of others.
nodeOf :: Network -> [Network] -> String
nodeOf network others = "A node of " <> intercalate " or of " (map (.name) (network : others))
