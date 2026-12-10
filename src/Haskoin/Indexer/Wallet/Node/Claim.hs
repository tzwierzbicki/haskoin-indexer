{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Node.Claim
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The claim of a node of the user's that wallet mode prunes: one node
-- that prunes on request serves one wallet index.
--
-- == The problem
--
-- Wallet mode deletes each block of a node with @prune=1@ once the index
-- has read and folded it ("Haskoin.Indexer.Wallet.Node.Prune"). Two
-- wallet indexes on one such node each prune it behind their own reads:
-- the faster deletes blocks that the slower has not read, and the slower
-- is lost until the node downloads the whole chain again. The locks of
-- the indexer cover the folder of an index and the node that the indexer
-- runs, whose node file names its index ("Haskoin.Indexer.Managed.Node"),
-- not a node of the user's.
--
-- == The design
--
-- The rule is 'rightNeeded', in one place: a node of the user's that
-- prunes on request serves one wallet index. Before it prunes such a
-- node, the follower claims it: the file @indexer-wallet@ of the node's
-- data folder names the id of the index ("Haskoin.Indexer.Managed.IndexId"),
-- in the line @index ID@ of the node file of a wallet index. The claim is
-- made at each start and after each restart of the node, before any call
-- that changes the node, and held again before each @pruneblockchain@:
-- 'Haskoin.Indexer.Wallet.Node.Calls.pruneTo' takes a t'PruneRight', which
-- only 'claimNode' makes for a node of the user's.
--
-- * Two starts at the same moment: the file is written whole under a
--   name of the index's own, then linked to its name, which fails when
--   the file is there: one link wins, and both read back the same file.
-- * A file that names another index refuses the start, and a prune
--   after it: the sentence names the file and the node's folder, and
--   says how to free the node. A first start reads the file before its
--   question, and writes nothing then ('peekClaim'), as does a later
--   start before the question of an added account or of a new first
--   sync. Only the user releases a claim, by deleting the file: an index
--   cannot know that another is gone for good. A file deleted under a
--   running index is claimed again at its next prune.
-- * A node that keeps its blocks serves any number of indexes: nothing is
--   written, and a file that is there does not count.
-- * The node that the indexer runs is not claimed here: its node file
--   names its index already.
-- * A node that the indexer cannot claim is never pruned, and the start
--   is refused with the reason: a folder that cannot be written, or a
--   folder that is not the node's (an RPC on another machine, or a
--   @--node@ that names another folder), which the node's own log path
--   tells ('folderRefusal'). A claim in another folder would keep no
--   other index off the node.
module Haskoin.Indexer.Wallet.Node.Claim
  ( -- * The rule
    ClaimPlace (..),
    RightNeeded (..),
    rightNeeded,

    -- * The right to prune
    PruneRight (..),
    Claim,
    claimedPlace,

    -- * The file
    claimPath,
    renderClaim,
    ClaimState (..),
    claimState,
    claimRefusal,
    claimNode,
    peekClaim,
    othersFile,

    -- * The node's folder
    folderRefusal,
  )
where

import Control.Exception (IOException, displayException, try)
import Data.ByteString.Char8 qualified as C
import Data.List (isPrefixOf)
import Haskoin.Indexer.Build.Drive (removeIfThere, syncFolder, writeDurably)
import Haskoin.Indexer.Managed.IndexId (IndexId, indexIdText, parseIndexId)
import Haskoin.Indexer.Wallet.Node.Kind (NodeKind (..))
import System.Directory (getPermissions, writable)
import System.FilePath (takeDirectory, (</>))
import System.IO (readFile')
import System.IO.Error (isAlreadyExistsError, isDoesNotExistError)
import System.Posix.Files (createLink)

-- | Where the follower claims a node of the user's: the node's data
-- folder, as @--node@ gives it, and the id of the index.
data ClaimPlace = ClaimPlace
  { folder :: !FilePath,
    index :: !IndexId
  }
  deriving (Eq, Show)

-- | What the follower needs before it may prune a node.
data RightNeeded
  = -- | nothing more: the right is given
    Given !PruneRight
  | -- | a claim of the node of the user's at this place
    ToClaim !ClaimPlace
  deriving (Eq, Show)

-- | The rule: a node of the user's that prunes on request serves one
-- wallet index. What the follower needs before it prunes, given the
-- place of a node of the user's ('Nothing' for the node that the indexer
-- runs) and the node's kind.
rightNeeded :: Maybe ClaimPlace -> NodeKind -> RightNeeded
rightNeeded place kind = case (kind, place) of
  (KeepsBlocks, _) -> Given NoPrune
  (PrunesByHand, Nothing) -> Given IndexersNode
  (PrunesByHand, Just at) -> ToClaim at

-- | Who may prune the node.
data PruneRight
  = -- | the node that the indexer runs, whose node file names its index
    IndexersNode
  | -- | a node of the user's, claimed for this index
    UsersNode !Claim
  | -- | a node that the follower does not prune: it keeps its blocks
    NoPrune
  deriving (Eq, Show)

-- | A node of the user's claimed for an index: made by 'claimNode' only.
newtype Claim = Claim ClaimPlace
  deriving (Eq, Show)

-- | The place of a claimed node.
claimedPlace :: Claim -> ClaimPlace
claimedPlace (Claim place) = place

-- | The file of the claim, in the node's data folder.
claimPath :: FilePath -> FilePath
claimPath folder = folder </> "indexer-wallet"

-- | The lines of the file: the line @index ID@ of the node file of a
-- wallet index.
renderClaim :: IndexId -> String
renderClaim index = unlines ["index " <> indexIdText index]

-- | What the file of the claim says, for an index.
data ClaimState
  = -- | there is no file: the node is free
    Free
  | -- | the file names this index
    Ours
  | -- | the file names another index
    Others !IndexId
  | -- | the file names no index: written by hand, or damaged
    Unreadable
  deriving (Eq, Show)

-- | What the file says, given its text, if any, for an index.
claimState :: IndexId -> Maybe String -> ClaimState
claimState index = \case
  Nothing -> Free
  Just text -> case map words (lines text) of
    [["index", name]] | Just named <- parseIndexId name -> if named == index then Ours else Others named
    _ -> Unreadable

-- | Why a start or a prune refuses a node whose file is another's,
-- given the node's data folder: 'Nothing' when the index may prune it.
-- A proposal.
claimRefusal :: FilePath -> ClaimState -> Maybe String
claimRefusal folder = \case
  Free -> Nothing
  Ours -> Nothing
  Others other ->
    let named = indexIdText other
     in Just ("The node in " <> folder <> " deletes its blocks on request (prune=1), and serves the wallet index " <> named <> ": its file " <> file <> " says so. " <> oneIndex <> " If the index " <> named <> " is deleted, or follows another node now, delete " <> file <> " to free this node: the file index-id in the folder of an index holds its id.")
  Unreadable -> Just ("The node in " <> folder <> " deletes its blocks on request (prune=1), and its file " <> file <> ", which names the wallet index that the node serves, names none. " <> oneIndex <> " If no other wallet index follows this node, delete " <> file <> " to free it.")
  where
    file = claimPath folder
    oneIndex = "Such a node serves one wallet index only: each index deletes the blocks that it has read, which another may not have read yet. Give this index a node that keeps its blocks (no prune setting), which serves any number of indexes, or another node."

-- | Claims a node of the user's for an index: writes the file if there is
-- none, whole and at once (see the head of the module), then reads it
-- back. The claim, or the sentence that refuses the node.
claimNode :: ClaimPlace -> IO (Either String Claim)
claimNode place = do
  noted <- readClaim file
  case noted of
    Right Nothing -> do
      written <- try @IOException (writeDurably own (C.pack (renderClaim place.index)) >> linkOnce >> syncFolder place.folder)
      removeIfThere own
      either (pure . Left . cannotUse) (const (readClaim file >>= decided)) written
    _ -> decided noted
  where
    file = claimPath place.folder
    -- A name of this index's own, beside the file
    own = file <> "." <> indexIdText place.index
    decided = \case
      Left e -> pure (Left (cannotUse e))
      Right text -> pure (maybe (Right (Claim place)) Left (claimRefusal place.folder (claimState place.index text)))
    -- A file that another start linked first counts as written
    linkOnce =
      try (createLink own file) >>= \case
        Left e | not (isAlreadyExistsError e) -> ioError e
        _ -> pure ()
    cannotUse e =
      "The indexer cannot write or read " <> file <> " (" <> displayException e <> "), where it notes which wallet index the node in " <> place.folder <> " serves. " <> unclaimed

-- | Why a claim would fail, from the folder and its file as they are:
-- the folder cannot be written, or the file is another index's
-- ('othersFile'). Reads, and writes nothing.
peekClaim :: ClaimPlace -> IO (Maybe String)
peekClaim place =
  try @IOException (writable <$> getPermissions place.folder) >>= \case
    Right False -> pure (Just ("The indexer cannot write in " <> place.folder <> ", where it notes which wallet index the node serves. " <> unclaimed))
    _ -> othersFile place

-- | Why the node is another index's, from its file as it is: reads, and
-- writes nothing. A file that cannot be read says nothing here: the claim
-- says why.
othersFile :: ClaimPlace -> IO (Maybe String)
othersFile place = either (const Nothing) (claimRefusal place.folder . claimState place.index) <$> readClaim (claimPath place.folder)

-- | The text of the file, 'Nothing' when there is none.
readClaim :: FilePath -> IO (Either IOException (Maybe String))
readClaim file =
  try (readFile' file) >>= \case
    Right text -> pure (Right (Just text))
    Left e | isDoesNotExistError e -> pure (Right Nothing)
    Left e -> pure (Left e)

-- | Why the indexer cannot claim the node in a folder, given the host of
-- its RPC, the folder of its network's files in that folder, and the
-- node's log path ('Haskoin.Indexer.Wallet.Node.Calls.nodeLogPath'),
-- both made canonical: 'Nothing' when the node is on this machine, and
-- writes its log in that folder. A proposal.
folderRefusal :: String -> FilePath -> FilePath -> FilePath -> Maybe String
folderRefusal host folder networkFolder logPath
  | not (onThisMachine host) = Just ("The node's RPC is at " <> host <> ", which is not an address of the loopback (localhost, 127.0.0.1 or ::1): the indexer cannot know that the node runs on this machine, and note in its data folder that the node serves this index. " <> unclaimed)
  | takeDirectory logPath /= networkFolder = Just ("The node that answers writes its log in " <> takeDirectory logPath <> ", not in " <> networkFolder <> ": " <> folder <> " is not its data folder, and the indexer cannot note there that the node serves this index. " <> unclaimed)
  | otherwise = Nothing
  where
    onThisMachine name = name `elem` ["localhost", "::1", "[::1]"] || "127." `isPrefixOf` name

-- | The end of the sentences of a node that cannot be claimed.
unclaimed :: String
unclaimed = "The indexer prunes a node of --node only once it has noted there that the node serves this index, so that no other wallet index prunes it. Give --node the data folder of a node on this machine, in which the indexer can write, or give the index a node that keeps its blocks (no prune setting)."
