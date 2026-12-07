{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Mode.Question
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The question before the first sync of wallet mode.
--
-- == The problem
--
-- Wallet mode keeps the history of the accounts that it follows, read
-- block by block, and its node deletes each block once the indexer has
-- read it. An account with transactions that the user adds after the
-- first sync has its history in deleted blocks: only a new download of
-- the whole chain brings them back, for as long as the first sync took.
-- On a node of the user's with @prune=1@, the deletions are the
-- indexer's, and cannot be undone: any other program that reads the old
-- blocks of that node stops working. The user must know both before the
-- first block is read.
--
-- == The design
--
-- Before the first sync, the indexer lists the accounts that it will
-- follow, by their type and their origin, never their keys, says what an
-- account added later costs on this kind of node, and waits for a yes
-- ('firstSyncQuestion'). On a node of the user's with @prune=1@ it also
-- says how much the node keeps now, and that the indexer deletes it. On a
-- node of the user's that keeps its blocks, it says nothing of pruning:
-- an account added later costs a read of the chain from that node, not a
-- download. The facts that later steps measure, the size of the chain
-- and the time of a read, are parameters.
--
-- The answer is read as the question of the node is
-- ("Haskoin.Indexer.Managed.Choice"): @[y\/N]@, so that only @y@ or
-- @yes@ starts, by 'Haskoin.Indexer.Managed.Answer.saysYes', and
-- anything else starts nothing. A program with no terminal cannot ask
-- ('Asking'): it stops before the first sync and names the option that
-- says yes in advance, which the program may also be given; it then
-- writes the question in its log, so that a service keeps a record of
-- what it agreed to.
module Haskoin.Indexer.Wallet.Mode.Question
  ( Node (..),
    QuestionFacts (..),
    Asking (..),
    asking,
    firstSyncQuestion,
    firstSyncText,
    noFirstSync,
    cannotAskFirstSync,
    agreedFirstSync,
    sizeText,
  )
where

import Data.Word (Word64)

-- | The node that wallet mode reads.
data Node
  = -- | the node that the indexer runs, which it prunes
    IndexersNode
  | -- | a node of the user's with @prune=1@: its data folder, as the
    -- user gave it, and the bytes of its blocks now (@size_on_disk@)
    PrunedNode !FilePath !Word64
  | -- | A node of the user's that keeps its blocks, with the least and
    -- the most minutes that a read of the whole chain from it takes.
    KeptNode !Int !Int
  deriving (Eq, Show)

-- | What the question says.
data QuestionFacts = QuestionFacts
  { -- | the accounts, each as its type and its origin, such as
    -- @wpkh 0d434833\/84'\/0'\/0'@
    accounts :: ![String],
    node :: !Node,
    -- | the bytes of the whole chain: what a new download of it costs
    chain :: !Word64
  }
  deriving (Eq, Show)

-- | Whether the indexer asks before the first sync.
data Asking
  = -- | it asks, on its terminal
    Ask
  | -- | the option that says yes in advance was given
    Agreed
  | -- | it has no terminal, and no option said yes
    CannotAsk
  deriving (Eq, Show)

-- | Whether to ask, given whether the standard input is a terminal and
-- whether the option that says yes was given.
asking :: Bool -> Bool -> Asking
asking terminal yes
  | yes = Agreed
  | terminal = Ask
  | otherwise = CannotAsk

-- | The question: the text, then the line that waits for the answer, on
-- which the answer is read.
firstSyncQuestion :: QuestionFacts -> String
firstSyncQuestion facts = firstSyncText facts <> "Start the first sync with " <> these facts.accounts <> "? [y/N] "

-- | The text of the question, without the line that waits: what the log
-- keeps when the option said yes.
firstSyncText :: QuestionFacts -> String
firstSyncText facts =
  unlines $
    ["Wallet mode follows only " <> these facts.accounts <> ", and keeps the whole history of " <> each <> ":"]
      <> map ("  " <>) facts.accounts
      <> case facts.node of
        IndexersNode -> ["The node deletes each block once the indexer has read it.", download]
        PrunedNode folder size ->
          [ "The node in " <> folder <> " keeps " <> sizeText size <> " of blocks. Wallet mode deletes each block once it has read it; only a new download of the whole chain brings them back, and any other program that reads old blocks of this node stops working.",
            download
          ]
        KeptNode least most -> ["An account with transactions that you add after this first sync needs the whole chain read again from your node: " <> sizeText facts.chain <> ", " <> minutes least most <> ", while the indexer goes on answering. An account never used can be added at any time."]
  where
    each = case facts.accounts of
      [_] -> "it"
      _ -> "each"
    download = "An account with transactions that you add after this first sync needs the whole chain downloaded again: " <> sizeText facts.chain <> ", and as long as this first sync. An account never used can be added at any time."

-- | What the indexer says after an answer that is not a yes.
noFirstSync :: String
noFirstSync = "Nothing was started. The indexer starts the first sync after a yes."

-- | What the indexer says when it should ask and has no terminal.
cannotAskFirstSync :: String
cannotAskFirstSync = "The indexer cannot ask whether to start the first sync of wallet mode: its standard input is not a terminal. Start it once in a terminal to answer, or give --yes to say yes in advance."

-- | The line of the log after the text of the question, when the option
-- said yes in advance.
agreedFirstSync :: String
agreedFirstSync = "The option --yes says yes: the first sync starts."

-- | "these 4 accounts", or "this account" for one.
these :: [String] -> String
these = \case
  [_] -> "this account"
  accounts -> "these " <> show (length accounts) <> " accounts"

-- | A time of a read in minutes, from the least to the most: in hours
-- when both are 2 hours or more.
minutes :: Int -> Int -> String
minutes least most
  | least >= 120 = "about " <> show (least `div` 60) <> " to " <> show ((most + 59) `div` 60) <> " hours"
  | otherwise = "about " <> show least <> " to " <> show most <> " minutes"

-- | A size of the drive for a person, rounded to the nearest: in whole
-- megabytes below 1,000 of them, else in whole gigabytes, so never
-- "1000 MB"; below half a megabyte, "less than 1 MB".
sizeText :: Word64 -> String
sizeText bytes
  | megabytes >= 1000 = "about " <> show ((bytes + 500000000) `div` 1000000000) <> " GB"
  | megabytes >= 1 = "about " <> show megabytes <> " MB"
  | otherwise = "less than 1 MB"
  where
    megabytes = (bytes + 500000) `div` 1000000
