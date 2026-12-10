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
-- The question before the first sync of wallet mode, the one before a
-- new first sync, and the one before accounts are added.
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
--
-- A new first sync ("Haskoin.Indexer.Wallet.NewSync") has its
-- own question, on the option that asks for it: the accounts again, what
-- the sync costs on this kind of node, and that @hw@ cannot sync until it
-- ends ('newSyncQuestion'). The option is the user's word for that way;
-- the question, or @--yes@, the word for the accounts.
--
-- An account that a later start adds has a question of its own
-- ('addQuestion'): it lists the accounts that the index follows and those
-- that it adds, and says of each added one whether the index answers it
-- whole at once, or refuses the addresses that blocks it read before paid,
-- which stops every sync of @hw@ for a wallet that holds it until a new
-- first sync ("Haskoin.Indexer.Wallet.Added"). The blocks of the tip
-- layer do not count: a start reads them again, with the added chains. Without a terminal and
-- without @--yes@, the accounts are not added, and the start goes on.
--
-- While a new first sync runs, an added account with a past starts that
-- sync again from its first block, with every account
-- ('addSyncRunning'): the seen set that the sync linked from the index
-- before it cannot tell whether a block that paid the account is behind
-- the sync, which has read it without the account, or ahead, so only a
-- read of every block with the account gives its whole past. That is the
-- cost of a new first sync, and the question says it; only the user at
-- the terminal answers it ('TerminalOnly'), as @--yes@ alone never
-- starts a new first sync: @--yes@ with the option of a new first sync
-- does. An added account without a past is added in place: no block that
-- the index read paid it, and the sync reads the others with it.
--
-- A node folder that holds the blocks of another, such as the node of a
-- whole index given with @--node-data@, is a node of the user's: the
-- question names what the folder holds, and that the indexer will delete
-- its blocks. At the first start this is part of the question of the
-- first sync ('OthersFolder'); at a later start, a question of its own
-- ('nodeFolderQuestion'). Either question is answered at a terminal only
-- ('TerminalOnly'): its yes deletes blocks that took days to download on
-- mainnet, and @--yes@, given for the other questions of a service, must
-- not give it by the way. Without a terminal the start stops, and says
-- which folder, how much it holds, and what to do
-- ('cannotAskNodeFolder').
module Haskoin.Indexer.Wallet.Mode.Question
  ( Node (..),
    QuestionFacts (..),
    Answerer (..),
    Asking (..),
    asking,
    firstSyncQuestion,
    firstSyncText,
    noFirstSync,
    cannotAskFirstSync,
    agreedFirstSync,
    newSyncQuestion,
    newSyncText,
    newSyncCost,
    noNewSync,
    cannotAskNewSync,
    agreedNewSync,
    AddFacts (..),
    addSyncRunning,
    addQuestion,
    addText,
    noAdd,
    cannotAskAdd,
    cannotAskAddRunning,
    agreedAdd,
    leftOutText,
    keptMinutes,
    nodeFolderQuestion,
    nodeFolderText,
    noNodeFolder,
    cannotAskNodeFolder,
    sizeText,
  )
where

import Data.Word (Word64)
import Haskoin.Indexer.Options (newSyncOption)
import Haskoin.Indexer.Wallet.Node.Kind (newSyncAdvice)

-- | The node that wallet mode reads.
data Node
  = -- | the node that the indexer runs, which it prunes
    IndexersNode
  | -- | a node of the user's with @prune=1@: its data folder, as the
    -- user gave it, and the bytes of its blocks now (@size_on_disk@). For
    -- a new first sync, one that has deleted its first blocks.
    PrunedNode !FilePath !Word64
  | -- | A node of the user's that keeps its blocks, with the least and
    -- the most minutes that a read of the whole chain from it takes. For
    -- a new first sync, also one with @prune=1@ that holds them all.
    KeptNode !Int !Int
  | -- | the node that the indexer runs, in a folder that holds the blocks
    -- of another: the folder, what holds them in a few words
    -- ('Haskoin.Indexer.Managed.Node.describeOtherOwner'), and their bytes
    OthersFolder !FilePath !String !Word64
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

-- | Who may say yes to a question of wallet mode.
data Answerer
  = -- | the user at the terminal, or the option @--yes@ in advance
    TerminalOrYes
  | -- | the user at the terminal only: the question of a node folder that
    -- holds the blocks of another, whose yes lets the node of wallet mode
    -- delete them
    TerminalOnly
  deriving (Eq, Show)

-- | Whether the indexer asks a question.
data Asking
  = -- | it asks, on its terminal
    Ask
  | -- | the option that says yes in advance was given
    Agreed
  | -- | it has no terminal, and no option may say yes, or none did
    CannotAsk
  deriving (Eq, Show)

-- | Whether to ask a question, given who may answer it, whether the
-- standard input is a terminal and whether the option that says yes was
-- given.
asking :: Answerer -> Bool -> Bool -> Asking
asking answerer terminal yes
  | yes && answerer == TerminalOrYes = Agreed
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
        PrunedNode folder size -> [deletes folder size, download]
        OthersFolder folder owner size -> holds folder owner : [deletes folder size, download]
        KeptNode least most -> ["An account with transactions that you add after this first sync needs the whole chain read again from your node: " <> sizeText facts.chain <> ", " <> minutes least most <> ", during which hw cannot sync this wallet. An account never used can be added at any time."]
  where
    each = case facts.accounts of
      [_] -> "it"
      _ -> "each"
    download = "An account with transactions that you add after this first sync needs the whole chain downloaded again: " <> sizeText facts.chain <> ", and as long as this first sync. An account never used can be added at any time."

-- | The question of a new first sync: the text, then the line
-- that waits for the answer.
newSyncQuestion :: QuestionFacts -> String
newSyncQuestion facts = newSyncText facts <> "Start a new first sync of " <> these facts.accounts <> "? [y/N] "

-- | The text of 'newSyncQuestion', without the line that waits: what the
-- log keeps when the option said yes.
newSyncText :: QuestionFacts -> String
newSyncText facts =
  unlines
    ( ["A new first sync reads the whole chain again, from its first block, for " <> these facts.accounts <> ":"]
        <> map ("  " <>) facts.accounts
        <> [newSyncCost facts, "Until it ends, hw cannot sync this wallet: the indexer answers as during its first sync."]
    )

-- | What a new first sync costs on the node of the facts, in one line:
-- the question of a new first sync says it, and that of an account added
-- with a past, which needs one.
newSyncCost :: QuestionFacts -> String
newSyncCost facts = case facts.node of
  IndexersNode -> "The node of the indexer deletes its blocks, and needs " <> download
  OthersFolder {} -> "The node of the indexer deletes its blocks, and needs " <> download
  PrunedNode folder _ -> "The node in " <> folder <> " has deleted old blocks: start it again with -reindex once the indexer runs. It needs " <> download
  KeptNode least most -> "The indexer reads the whole chain again from your node: " <> sizeText facts.chain <> ", " <> minutes least most <> "."
  where
    download = "the whole chain downloaded again: " <> sizeText facts.chain <> ", and as long as the first sync."

-- | What the indexer says after an answer to 'newSyncQuestion' that is
-- not a yes.
noNewSync :: String
noNewSync = "Nothing was changed. Start without " <> newSyncOption <> " to go on with the index as it is."

-- | What the indexer says when it should ask 'newSyncQuestion' and has no
-- terminal.
cannotAskNewSync :: String
cannotAskNewSync = "The indexer cannot ask whether to start a new first sync: its standard input is not a terminal. Start it once in a terminal to answer, or give --yes with " <> newSyncOption <> " to say yes in advance."

-- | The line of the log after the text of 'newSyncQuestion', when the
-- option said yes in advance.
agreedNewSync :: String
agreedNewSync = "The option --yes says yes: the new first sync starts."

-- | What the question of added accounts says.
data AddFacts = AddFacts
  { -- | the accounts that the index follows, as their type and origin
    followed :: ![String],
    -- | each account added, with whether a block that the index folded
    -- paid it, so that the index lacks some of its history
    added :: ![(String, Bool)],
    -- | the node and the chain, for what the new first sync that such an
    -- account needs costs ('newSyncCost'); 'Nothing' when none has a past
    sync :: !(Maybe QuestionFacts),
    -- | whether a new first sync runs
    running :: !Bool
  }
  deriving (Eq, Show)

-- | Whether an add starts the new first sync that runs again, from its
-- first block, with every account: when one runs and an added account
-- has a past (the head of the module).
addSyncRunning :: AddFacts -> Bool
addSyncRunning facts = facts.running && any snd facts.added

-- | The question of added accounts: the text, then the line that waits
-- for the answer.
addQuestion :: AddFacts -> String
addQuestion facts = addText facts <> "Add " <> these (map fst facts.added) <> again <> "? [y/N] "
  where
    again = if addSyncRunning facts then ", and start the new first sync again" else ""

-- | The text of 'addQuestion', without the line that waits: what the log
-- keeps when the option said yes, or when it cannot ask.
addText :: AddFacts -> String
addText facts =
  unlines $
    ["The index follows " <> these facts.followed <> ":"]
      <> map ("  " <>) facts.followed
      <> ["--descriptors adds " <> these (map fst facts.added) <> ":"]
      <> map added facts.added
      <> ends
  where
    ends
      | addSyncRunning facts = ["To read their whole past, the new first sync starts again from its first block, with every account. " <> maybe "" newSyncCost facts.sync, "Until it ends, hw cannot sync this wallet: the indexer answers as during its first sync."]
      | any snd facts.added = ["Until a new first sync, hw cannot sync a portfolio that holds an account whose addresses are refused: it says that its network is not synced. The accounts that the index follows already are answered as before.", way]
      | otherwise = []
    added (label, False)
      | facts.running = "  " <> label <> ": the new first sync that runs reads its whole history."
      | otherwise = "  " <> label <> ": the index lacks none of its history, and answers it whole at once."
    added (label, True)
      | facts.running = "  " <> label <> ": blocks that the index read paid this account, and the new first sync that runs cannot tell whether it has read them already."
      | otherwise = "  " <> label <> ": the index read blocks that paid this account before it followed it, and refuses the addresses that they paid until a new first sync."
    -- The command, and its cost on this node when the start knows it
    way = "A new first sync makes them exact: " <> maybe (newSyncAdvice Nothing <> ".") (\sync -> "start the indexer again with " <> newSyncOption <> ". " <> newSyncCost sync) facts.sync

-- | What the indexer says after an answer to 'addQuestion' that is not a
-- yes.
noAdd :: String
noAdd = "Nothing was changed. Start without --descriptors to go on with the accounts that the index follows."

-- | What the indexer says when it should ask 'addQuestion' and has no
-- terminal: it goes on without the accounts.
cannotAskAdd :: String
cannotAskAdd = "The indexer cannot ask whether to add these accounts: its standard input is not a terminal. It goes on with the accounts that it follows. Start it once in a terminal to answer, or give --yes to say yes in advance."

-- | The line of the log after the text of 'addQuestion', when the option
-- said yes in advance.
agreedAdd :: String
agreedAdd = "The option --yes says yes: the accounts are added."

-- | What the indexer says when it should ask 'addQuestion' of an add that
-- starts the new first sync again ('addSyncRunning'), which only the user
-- at the terminal answers: it goes on without the accounts.
cannotAskAddRunning :: String
cannotAskAddRunning = "The indexer cannot ask whether to add these accounts and start the new first sync again: its standard input is not a terminal. It goes on with the accounts that it follows. Start it once in a terminal to answer, or give --yes with " <> newSyncOption <> " to say yes in advance."

-- | What a later start says of the accounts that the index follows and
-- that @--descriptors@ leaves out, given them: the index goes on
-- following them, and how to drop them. Said before any question, so that
-- a user who left an account out to remove it is not misled. A proposal.
leftOutText :: [String] -> String
leftOutText accounts =
  unlines $
    ["--descriptors leaves out " <> these accounts <> ", which the index follows:"]
      <> map ("  " <>) accounts
      <> ["The index goes on following " <> them <> ": an account cannot be removed from a wallet index. A new index of the other accounts, in another folder, leaves " <> them <> " out, and reads the whole chain."]
  where
    them = case accounts of
      [_] -> "it"
      _ -> "them"

-- | The question of a node folder that holds the blocks of another, at a
-- start after the first sync: the folder, what holds them in a few words,
-- and their bytes. The answer is read on the line that waits.
nodeFolderQuestion :: FilePath -> String -> Word64 -> String
nodeFolderQuestion folder owner size = nodeFolderText folder owner size <> "Run the node of wallet mode in this folder? [y/N] "

-- | The text of 'nodeFolderQuestion', without the line that waits: what
-- the log keeps when the indexer cannot ask.
nodeFolderText :: FilePath -> String -> Word64 -> String
nodeFolderText folder owner size = unlines [holds folder owner, deletes folder size]

-- | What the indexer says after an answer to 'nodeFolderQuestion' that is
-- not a yes.
noNodeFolder :: String
noNodeFolder = "Nothing was started. Give another folder for the node with --node-data, or none for the folder of the index."

-- | What the indexer says when it should ask whether to run its node in a
-- folder that holds the blocks of another, at the first start or a later
-- one, and has no terminal, with or without @--yes@: the folder, what
-- holds it, the bytes of its blocks, and what to do. A proposal.
cannotAskNodeFolder :: FilePath -> String -> Word64 -> String
cannotAskNodeFolder folder owner size =
  "The indexer cannot ask whether to run its node in " <> folder <> ", which holds " <> owner <> ": its standard input is not a terminal. The node would delete the blocks of that folder (" <> sizeText size <> "). Only an answer at a terminal says yes to that; --yes does not. Start the indexer once in a terminal to answer, or give another folder for the node with --node-data, or none for the folder of the index."

-- | The line that names what a node folder holds.
holds :: FilePath -> String -> String
holds folder owner = "The folder " <> folder <> " holds " <> owner <> "."

-- | The line of a node of the user's whose blocks wallet mode deletes.
deletes :: FilePath -> Word64 -> String
deletes folder size = "The node in " <> folder <> " keeps " <> sizeText size <> " of blocks. Wallet mode deletes each block once it has read it; only a new download of the whole chain brings them back, and any other program that reads old blocks of this node stops working."

-- | The least and the most minutes of a read of so many bytes of blocks
-- from a node that keeps them, for 'KeptNode': at 490 MB\/s, then at
-- 141 MB\/s, the fastest and the slowest reads of the whole chain of
-- testnet4 through REST, with four connections and with one, measured on
-- 2026-12-07 (@architecture.md@, "Reading through REST"). Rounded up.
keptMinutes :: Word64 -> (Int, Int)
keptMinutes bytes = (at 490, at 141)
  where
    at megabytesASecond = fromIntegral ((bytes + perMinute - 1) `div` perMinute)
      where
        perMinute = megabytesASecond * 60 * 1000000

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
  | most <= 1 = "a minute or less"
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
