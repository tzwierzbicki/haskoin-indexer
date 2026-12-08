{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Settled.Index
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- An index opened by its manifest, for the questions of the wallet: the
-- files that it reads, how it reads them, and what a lookup gives when it
-- finds a defect.
--
-- == The problem
--
-- The settled files are the first of the three layers of an answer
-- (@architecture.md@, "The three layers of an answer"). A server asks
-- them thousands of questions at once, and a question about a busy
-- address or a large block reads hundreds of places. The address file
-- has 49 GB and the file of spenders 16 GB on mainnet: no file but the
-- small ones can be held in memory, and the machine can have 8 GB.
--
-- == The design
--
-- 'openIndex' reads the manifest, then holds in memory what is small and
-- is asked at every question: the table of blocks, the two tables of
-- first keys, and the first undo group of each block, about 0.5 GB on
-- mainnet. The six large files are open, and each read is a read at a
-- place ('positionedFile'), from the page cache first
-- ("Haskoin.Indexer.CacheFirst"): no descriptor has a place of its own
-- that a read moves, so any count of threads reads the same descriptor
-- at once. The node's files are opened for each read, as
-- "Haskoin.Indexer.Node.BlocksFolder" reads them: a node has thousands of
-- them.
--
-- A question runs the reads that wait for the drive together,
-- @readsAtOnce@ at a time ('inParallel', 'together'), so that the drive
-- has many of them in its queue: a drive of flash answers 32 reads at
-- once in little more time than one. A question about several items,
-- such as the transactions of several ids, runs its items so many at a
-- time, and each item its own reads so many at a time: @readsAtOnce@
-- squared at most, 1,024 with the default. What serves the questions
-- bounds the count of questions at once, and so the count of reads at
-- once for the whole index. The reads whose bytes are in memory wait for
-- nothing: each part first runs in the thread of the question, and only
-- the parts that would wait for the drive get threads of their own.
--
-- No gate bounds the reads of all questions together. A gate was
-- measured on mainnet with 100 questions of 135 reads at once
-- (@architecture.md@, "The cost of each question"): every kind of gate
-- made them slower, from 3 times (a counter with a queue of waiters) to
-- 100 times (a semaphore of STM, whose release wakes every waiter, on
-- reads that wait for the drive). Without a gate, the 13,500 reads took
-- 40 ms from the drive and 20 ms from memory, with 171 threads of the
-- system.
--
-- == Why reads at a place, and not the files mapped in memory
--
-- A file mapped in memory is read with no call of the system. It was
-- measured against @pread@ on the address file of mainnet
-- (@architecture.md@, "The cost of each question"): with nothing in the
-- cache, reads of 4 kB at random places were 3 times as slow with one
-- thread and 10 times as slow with 32, as the system read 64 kB for each
-- page touched; from the cache, both took less than 10 µs. Two reasons
-- that no measure changes come on top:
--
-- * A read of a page that is not in memory stops the thread of the
--   runtime that touches it, as a call that is not @safe@ does. The
--   garbage collector waits for every such thread before it runs, so a
--   slow drive stops every question at each collection. A @safe@ call of
--   @pread@ lets the runtime go on.
-- * A file that is shorter than the index expects, or that a fold
--   replaces, ends a mapped read with the signal @SIGBUS@, which stops
--   the program. A read at a place gives fewer bytes, which the lookup
--   turns into a t'Failure'.
--
-- == Failures
--
-- A lookup that finds what cannot be right ends with a t'Failure', and
-- never with a wrong answer or a stop of the program: a record that does
-- not decode, a file shorter than its manifest, a transaction whose id is
-- not the one that the file of ids gives it, undo data whose checksum or
-- CRC is wrong. A read that the system refuses ends the same way. A
-- lookup runs in t'Lookup', and 'runLookup' gives its result.
module Haskoin.Indexer.Settled.Index
  ( -- * Opening an index
    Settings (..),
    settingsFor,
    Index (..),
    Sorted (..),
    SortedPair (..),
    NodeReads (..),
    OpenFailure (..),
    openIndex,
    reopenIndex,
    withIndex,
    describeOpenFailure,

    -- * Lookups and their failures
    Lookup,
    Failure (..),
    IndexFile (..),
    runLookup,
    describeFailure,
    defect,
    orDefect,
    nodeDefect,
    orNodeDefect,
    nodeBlock,
    nodeUndo,
    nodeUndoPart,
    inParallel,
    together,
    togetherFor,
    manyTransactions,

    -- * Reads at a place
    positionedFile,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.Async (concurrently, replicateConcurrently_, wait, withAsync)
import Control.Exception (IOException, bracket, try)
import Control.Monad (unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE, withExceptT)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (createAndTrim)
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Maybe (isNothing)
import Data.Serialize (encode)
import Data.Vector qualified as V
import Data.Vector.Mutable qualified as MV
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Foreign.Ptr (plusPtr)
import Haskoin.Block.Common (BlockHeader (..))
import Haskoin.Indexer.CacheFirst (fromDrive, fromMemory, readAt)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), Blocks, blockAt, blockCount, blocksTable, heightOfHash, settledOutputCount, settledTxCount, txCounts)
import Haskoin.Indexer.Files.IdTable (idRecordSize)
import Haskoin.Indexer.Files.Manifest (FileName, GroupsFile (..), Manifest (..), SortedFile (..), SortedFiles (..), decodeManifest, fileNameText, manifestPath)
import Haskoin.Indexer.Files.Sorted (FirstKeys, loadKeys)
import Haskoin.Indexer.Files.Spenders (spenderSize)
import Haskoin.Indexer.Files.Txids (txidKeySize)
import Haskoin.Indexer.Files.Txs (txPlaceSize)
import Haskoin.Indexer.Files.UndoGroups (firstGroups, undoGroupSize)
import Haskoin.Indexer.Node.BlockFiles (File (..), Place (..), headerSize)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder (..), newCounter, pooled, readBlock, readUndo, readUndoPart, takeNext)
import Haskoin.Indexer.Node.UndoFiles (checkUndo)
import Haskoin.Indexer.Scan.AddressKey (addressKeySize)
import Haskoin.Network.Data (Network)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorString, isUserError)
import System.Posix.Files (fileSize, getFdStatus)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (Fd (..))

-- | How to open an index.
data Settings = Settings
  { -- | the folder of the index, which holds its manifest
    folder :: !FilePath,
    -- | The most reads of the disk that one question runs at once: see
    -- the head of the module.
    readsAtOnce :: !Int
  }
  deriving (Eq, Show)

-- | The settings of the index in a folder, with 32 reads at once: the
-- depth of queue at which a drive of flash gives about its most reads a
-- second. A drive with a spinning disk orders the reads of its queue
-- by place, so a deep queue serves it too.
settingsFor :: FilePath -> Settings
settingsFor folder = Settings {folder, readsAtOnce = 32}

-- | An index, open: see the head of the module. 'withIndex' closes its
-- files when no lookup uses it any more.
data Index = Index
  { -- | the network of the node, for the addresses of the answers
    network :: !Network,
    manifest :: !Manifest,
    -- | the table of blocks, in memory
    blocks :: !Blocks,
    -- | the file of transactions
    txs :: !(File IO),
    -- | the table of ids
    ids :: !(File IO),
    -- | the file of spenders
    spenders :: !(File IO),
    -- | the file of undo groups
    undoGroups :: !(File IO),
    -- | The number of the first undo group of each block, by height, then
    -- the count of the settled groups: computed from the table of blocks
    -- ('Haskoin.Indexer.Files.UndoGroups.firstGroups').
    firstGroups :: !(VS.Vector Word32),
    -- | the files of transaction ids
    txids :: !SortedPair,
    -- | the address files
    addresses :: !SortedPair,
    -- | the reads of the node's files
    node :: !NodeReads,
    -- | as in t'Settings'
    readsAtOnce :: !Int
  }

-- | A sorted file of the index: its table of first keys, in memory, and
-- its records, on disk.
data Sorted = Sorted
  { keys :: !FirstKeys,
    file :: !(File IO)
  }

-- | The sorted files of one kind: the base file, which the first build
-- writes, and the recent file, which each fold writes again with the
-- blocks of the folds since the first build. A lookup reads both, the
-- recent file first: its blocks are the newer ones.
data SortedPair = SortedPair
  { base :: !Sorted,
    -- | 'Nothing' before the first fold
    recent :: !(Maybe Sorted)
  }

-- | The reads of the node's files. A test can count them.
data NodeReads = NodeReads
  { -- | The bytes at a place of the block files, unmasked: a block, or a
    -- part of one. Throws an 'IOError' when the file has fewer.
    block :: Place -> IO ByteString,
    -- | The undo data at a place of the undo files, then the 32 bytes of
    -- its checksum, unmasked. Throws an 'IOError' when the file has
    -- fewer.
    undo :: Place -> IO ByteString,
    -- | The bytes at a place of the undo files, unmasked: a group of undo
    -- entries. Throws an 'IOError' when the file has fewer.
    undoPart :: Place -> IO ByteString
  }

-- | Why an index does not open.
data OpenFailure
  = -- | the manifest cannot be read, with the reason
    NoManifest !String
  | -- | the manifest is not one that this version reads, with the reason
    ManifestRefused !String
  | -- | a file of the index is not what the manifest says, with the reason
    IndexDiffers !FilePath !String
  | -- | The node's files do not hold the last settled block, or its undo
    -- data, at the place that the table of blocks gives, with the reason:
    -- the index was built from the files of another node or of another
    -- network, or the node was reindexed.
    NodeDiffers !Place !String
  deriving (Eq, Show)

-- | A sentence that says why an index does not open. The one of
-- 'NodeDiffers' also says what to do: the folder may hold the index of
-- another network, which the user keeps, so it names another folder,
-- and never asks to delete this one.
describeOpenFailure :: OpenFailure -> String
describeOpenFailure = \case
  NoManifest why -> "The manifest of the index cannot be read: " <> why
  ManifestRefused why -> "The manifest of the index is refused: " <> why
  IndexDiffers path why -> path <> " is not the file that the manifest describes: " <> why
  NodeDiffers place why ->
    "The node's files do not hold the last settled block at its place, in file " <> show place.file <> " at byte " <> show place.offset <> ": " <> why
      <> ". The index was built from the files of another node or of another network, or the node was reindexed after the build. Give the folder of this node's index with --dir, or a new folder, where the indexer builds one."

-- | Opens the index of a folder on the files of a node, runs an action
-- with it, and closes its files. The action must not let a lookup of
-- the index run after it ends.
--
-- Refused, beside a manifest that cannot be read or of another version
-- of the format: a file that is missing, a flat file shorter than the
-- counts of the manifest, a sorted file of another size than the
-- manifest gives, and a table that does not load; a table of blocks
-- whose last block is not the block of the manifest, or whose counts are
-- not those of the manifest, the count of undo groups too; and a node
-- whose files do not hold the last settled block, with its undo data,
-- where the table of blocks says.
--
-- The last check reads two places of the node's files. It finds the
-- files of another node or of another network, whose blocks are others,
-- and a node that was reindexed when the reindex moved the last settled
-- block. It cannot find every such node: that needs the places of the
-- whole chain, which the follower of the chain checks when it starts
-- ("Haskoin.Indexer.Follow.Watch").
withIndex :: Settings -> BlocksFolder -> (Index -> IO a) -> IO (Either OpenFailure a)
withIndex settings node action =
  bracket (openIndex settings node) (either (const (pure ())) snd) $ \case
    Left failure -> pure (Left failure)
    Right (index, _) -> Right <$> action index

-- | Opens the index of a folder, with the action that closes its files:
-- see 'withIndex'.
openIndex :: Settings -> BlocksFolder -> IO (Either OpenFailure (Index, IO ()))
openIndex settings node = openWith settings node Nothing

-- | Opens the index of a folder again after a fold or a join has
-- replaced its manifest, with the action that closes the files of the
-- new value. The tables of first keys of the base files are those of the
-- index before, when the manifest names the same base files: they are
-- most of the memory of an open index, 274 MB on mainnet, and only the
-- first build and a join of base and recent
-- ("Haskoin.Indexer.Follow.Join") change them. The index before stays
-- open, and its readers keep reading it: see "Haskoin.Indexer.Follow".
reopenIndex :: Settings -> BlocksFolder -> Index -> IO (Either OpenFailure (Index, IO ()))
reopenIndex settings node before = openWith settings node (Just before)

-- | Opens the index of a folder, with the tables of the base files of an
-- index opened before, if any, when the manifest names the same files.
openWith :: Settings -> BlocksFolder -> Maybe Index -> IO (Either OpenFailure (Index, IO ()))
openWith settings node before = runExceptT $ do
  manifest <- withExceptT ManifestRefused . except . decodeManifest =<< readWhole NoManifest (manifestPath settings.folder)
  blocks <- loadBlocks (path manifest.blocks) manifest
  txidKeys <- tables txidKeySize manifest.txids (\index -> (index.manifest.txids, index.txids))
  addressKeys <- tables addressKeySize manifest.addresses (\index -> (index.manifest.addresses, index.addresses))
  groups <- countGroups manifest blocks
  let fromNode = NodeReads {block = readBlock node, undo = readUndo node, undoPart = readUndoPart node}
  checkNode fromNode blocks
  -- Opened last, so that a failure before leaves no file open
  opened <-
    ExceptT . openParts $
      [ (path manifest.txs, AtLeast (txPlaceSize * fromIntegral manifest.txCount)),
        (path manifest.ids, AtLeast (idRecordSize * fromIntegral manifest.txCount)),
        (path manifest.spenders, AtLeast (spenderSize * fromIntegral manifest.outputCount)),
        (path manifest.undoGroups.name, AtLeast (undoGroupSize * fromIntegral manifest.undoGroups.groups))
      ]
        <> concatMap sortedParts [manifest.txids, manifest.addresses]
  case (opened, pair txidKeys (drop 4 opened)) of
    ((_, txs) : (_, ids) : (_, spenders) : (_, undoGroups) : _, Just (txids, rest)) | Just (addresses, []) <- pair addressKeys rest ->
      pure
        ( Index
            { network = node.network,
              manifest,
              blocks,
              txs,
              ids,
              spenders,
              undoGroups,
              firstGroups = groups,
              txids,
              addresses,
              node = fromNode,
              readsAtOnce
            },
          mapM_ (closeFd . fst) opened
        )
    -- Never: 'openParts' opens each file that it is given, or none
    _ -> lift (mapM_ (closeFd . fst) opened) >> throwE (IndexDiffers settings.folder "the files of the index were not all opened")
  where
    readsAtOnce = max 1 settings.readsAtOnce
    path :: FileName -> FilePath
    path name = settings.folder </> fileNameText name
    sortedParts files = [(path file.records, Exactly file.size) | file <- files.base : maybe [] pure files.recent]
    -- The tables of the base file and of the recent file of a kind
    tables keySize files ofIndex = do
      base <- case ofIndex <$> before of
        Just (named, open) | named.base == files.base -> pure open.base.keys
        _ -> loadTable keySize files.base
      recent <- traverse (loadTable keySize) files.recent
      pure (base, recent)
    loadTable keySize sorted = do
      bytes <- readWhole (IndexDiffers (path sorted.keys)) (path sorted.keys)
      withExceptT (IndexDiffers (path sorted.keys)) (except (loadKeys keySize sorted.size bytes))
    -- The files of a kind, from its tables and the files opened for it,
    -- with the files that are left
    pair (base, recent) files = case (files, recent) of
      ((_, baseFile) : rest, Nothing) -> Just (SortedPair (Sorted base baseFile) Nothing, rest)
      ((_, baseFile) : (_, recentFile) : rest, Just keys) -> Just (SortedPair (Sorted base baseFile) (Just (Sorted keys recentFile)), rest)
      _ -> Nothing

-- | An action, or the error of the system that it threw.
tryIO :: IO a -> IO (Either IOException a)
tryIO = try

-- | The bytes of a small file of the index, whole, or the failure that
-- its reason makes.
readWhole :: (String -> OpenFailure) -> FilePath -> ExceptT OpenFailure IO ByteString
readWhole failure name = ExceptT (first (failure . show) <$> tryIO (BS.readFile name))

-- | The table of blocks of a manifest, checked against it: its last
-- block is the block of the manifest, and its counts are those of the
-- manifest.
loadBlocks :: FilePath -> Manifest -> ExceptT OpenFailure IO Blocks
loadBlocks name manifest = do
  bytes <- readWhole (IndexDiffers name) name
  blocks <- withExceptT (IndexDiffers name) (except (blocksTable (fromIntegral manifest.height + 1) bytes))
  unless (heightOfHash blocks manifest.hash == Just manifest.height) $
    throwE (IndexDiffers name "its last block is not the block of the manifest")
  unless (settledTxCount blocks == manifest.txCount && settledOutputCount blocks == manifest.outputCount) $
    throwE (IndexDiffers name "its counts of transactions and outputs are not those of the manifest")
  pure blocks

-- | The first undo group of each block of the table, then the count of
-- all the groups, which must be the one of the manifest.
countGroups :: Manifest -> Blocks -> ExceptT OpenFailure IO (VS.Vector Word32)
countGroups manifest blocks
  | VS.last groups == manifest.undoGroups.groups = pure groups
  | otherwise = throwE (ManifestRefused ("it counts " <> show manifest.undoGroups.groups <> " undo groups, and the table of blocks gives " <> show (VS.last groups)))
  where
    groups = firstGroups manifest.undoGroups.groupSize (txCounts blocks)

-- | Checks that the node's files hold the last settled block, and its
-- undo data, at the places that the table of blocks gives: see
-- 'withIndex'.
checkNode :: NodeReads -> Blocks -> ExceptT OpenFailure IO ()
checkNode fromNode blocks = case blockAt blocks (fromIntegral (blockCount blocks - 1)) of
  -- Never: a table of a manifest has a block at least
  Nothing -> pure ()
  Just entry -> do
    let header = Place {file = entry.block.file, offset = entry.block.offset, size = headerSize}
    bytes <- ExceptT (first (NodeDiffers header . reasonOf) <$> tryIO (fromNode.block header))
    unless (bytes == encode entry.header) $
      throwE (NodeDiffers header "another block is at the place of the last settled block")
    case entry.undo of
      Nothing -> pure ()
      Just undo -> do
        record <- ExceptT (first (NodeDiffers undo . reasonOf) <$> tryIO (fromNode.undo undo))
        withExceptT (NodeDiffers undo) (except (() <$ checkUndo entry.header.prev record))

-- | The reason of an error of the system, for a sentence: the text of an
-- error that the indexer raised, such as a read that passes the end of
-- a file, without the @user error@ around it that 'show' gives.
reasonOf :: IOException -> String
reasonOf problem
  | isUserError problem = ioeGetErrorString problem
  | otherwise = show problem

-- | How large a file of the index must be.
data Expected
  = -- | A flat file: the counts of the manifest give its records, and a
    -- fold that did not complete can have added more.
    AtLeast !Int
  | -- | a sorted file, which is written whole
    Exactly !Int

-- | Opens files of the index for reads at a place, and checks their
-- sizes: each file with its descriptor, or none, and the reason. A
-- failure closes the files that are open.
openParts :: [(FilePath, Expected)] -> IO (Either OpenFailure [(Fd, File IO)])
openParts = go []
  where
    go opened [] = pure (Right (reverse opened))
    go opened (part : rest) =
      openPart part >>= \case
        Left failure -> mapM_ (closeFd . fst) opened >> pure (Left failure)
        Right file -> go (file : opened) rest

-- | Opens a file of the index for reads at a place, and checks its size.
openPart :: (FilePath, Expected) -> IO (Either OpenFailure (Fd, File IO))
openPart (name, expected) =
  tryIO (openFd name ReadOnly defaultFileFlags) >>= \case
    Left problem -> pure (Left (IndexDiffers name (show problem)))
    Right fd -> do
      size <- fromIntegral . fileSize <$> getFdStatus fd
      case sizeProblem size of
        Just why -> closeFd fd >> pure (Left (IndexDiffers name why))
        Nothing -> pure (Right (fd, positionedFile name size fd))
  where
    sizeProblem :: Int -> Maybe String
    sizeProblem size = case expected of
      AtLeast least | size < least -> Just ("it has " <> show size <> " bytes, fewer than the " <> show least <> " of the counts of the manifest")
      Exactly bytes | size /= bytes -> Just ("it has " <> show size <> " bytes, and the manifest says " <> show bytes)
      _ -> Nothing

-- | A file that is read at a place, by any count of threads at once,
-- from the page cache first ('readAt').
--
-- The size of the file is the one that it had when it was opened. A read
-- gives no byte past it: a file of the index does not change while it is
-- open, but for the bytes that a fold adds past the counts of the
-- manifest. So a read that a damaged record makes too long takes no more
-- memory than the file has. A read that the system refuses throws an
-- 'IOError' that names the file.
positionedFile ::
  -- | the name of the file, for the errors
  FilePath ->
  -- | its size in bytes
  Int ->
  Fd ->
  File IO
positionedFile name size descriptor = File {size = pure size, range}
  where
    range offset count
      | offset < 0 || wanted <= 0 = pure BS.empty
      | otherwise = createAndTrim wanted (fill 0)
      where
        wanted = min count (size - offset)
        fill got buffer
          | got >= wanted = pure got
          | otherwise = do
              more <- readAt name descriptor (buffer `plusPtr` got) (wanted - got) (offset + got)
              if more == 0 then pure got else fill (got + more) buffer

-- | A lookup in an index: reads that can end with a t'Failure'.
type Lookup = ExceptT Failure IO

-- | Why a lookup gives no answer.
data Failure
  = -- | A file of the index holds what cannot be right, with what is
    -- wrong.
    IndexDefect !IndexFile !String
  | -- | The node's files do not give, at a place that the table of blocks
    -- names, what the index says is there, with what is wrong.
    NodeDefect !Place !String
  | -- | the system refused a read of a file of the index, with its error
    Unreadable !String
  | -- | An index that holds only a part of the chain refuses a question
    -- that it cannot answer exactly, with the sentence that says why to
    -- the client: not a defect, and not a line of the log, which never
    -- names what a client asks ("Haskoin.Indexer.Wallet.Web.Refusals").
    -- The whole index never refuses.
    Refusal !String
  deriving (Eq, Show)

-- | The files of the index, as a t'Failure' names them.
data IndexFile
  = TableOfBlocks
  | TxsFile
  | SpendersFile
  | TxidsFile
  | AddressFile
  | UndoGroupsFile
  | TableOfIds
  deriving (Eq, Show, Enum, Bounded)

-- | A sentence that says why a lookup gives no answer.
describeFailure :: Failure -> String
describeFailure = \case
  IndexDefect file why -> "The " <> name file <> " of the index is damaged: " <> why
  NodeDefect place why -> "The node's files do not hold what the index says, in file " <> show place.file <> " at byte " <> show place.offset <> ": " <> why
  Unreadable why -> "A file of the index cannot be read: " <> why
  Refusal why -> why
  where
    name = \case
      TableOfBlocks -> "table of blocks"
      TxsFile -> "file of transactions"
      SpendersFile -> "file of spenders"
      TxidsFile -> "file of transaction ids"
      AddressFile -> "address file"
      UndoGroupsFile -> "file of undo groups"
      TableOfIds -> "table of ids"

-- | The result of a lookup. A read that the system refused is a
-- 'Unreadable' failure.
runLookup :: Lookup a -> IO (Either Failure a)
runLookup action = either (Left . Unreadable . show) id <$> tryIO (runExceptT action)

-- | Ends a lookup with a defect of a file of the index.
defect :: IndexFile -> String -> Lookup a
defect file = throwE . IndexDefect file

-- | The value of a decoder, or a defect of a file of the index with the
-- reason of the decoder.
orDefect :: IndexFile -> Either String a -> Lookup a
orDefect file = either (defect file) pure

-- | Ends a lookup with a defect of the node's files at a place.
nodeDefect :: Place -> String -> Lookup a
nodeDefect place = throwE . NodeDefect place

-- | The value of a decoder of the node's files, or a defect at the
-- place that was read, with the reason of the decoder.
orNodeDefect :: Place -> Either String a -> Lookup a
orNodeDefect place = either (nodeDefect place) pure

-- | The bytes at a place of the node's block files. A file that has
-- fewer, or that cannot be read, is a 'NodeDefect'.
nodeBlock :: Index -> Place -> Lookup ByteString
nodeBlock index place = ExceptT (first (NodeDefect place . show) <$> tryIO (index.node.block place))

-- | The undo data at a place of the node's undo files, then its
-- checksum. A file that has fewer, or that cannot be read, is a
-- 'NodeDefect'.
nodeUndo :: Index -> Place -> Lookup ByteString
nodeUndo index place = ExceptT (first (NodeDefect place . show) <$> tryIO (index.node.undo place))

-- | The bytes at a place of the node's undo files: a group of undo
-- entries, with no checksum. A file that has fewer, or that cannot be
-- read, is a 'NodeDefect'.
nodeUndoPart :: Index -> Place -> Lookup ByteString
nodeUndoPart index place = ExceptT (first (NodeDefect place . show) <$> tryIO (index.node.undoPart place))

-- | A lookup of each item, in the order of the items, or the failure of
-- the first item that has one. The lookup of an item may run its own
-- reads several at once too: see the head of the module.
--
-- The items first run with their bytes in memory only
-- ('Haskoin.Indexer.CacheFirst.fromMemory'): in the thread of the
-- caller, or, for more than @inThread@ items, on as many threads as the
-- runtime has cores (@fromMemoryFirst@). The items whose reads would wait
-- for the drive then run again, @readsAtOnce@ at a time. In an attempt of
-- the caller, such an item ends that attempt instead, so that the caller
-- runs its own parts at once.
--
-- Once an item would wait, the items not tried yet skip their attempt
-- and run with the others that wait: when one read is cold, the next
-- ones mostly are too, and each attempt that ends costs a call of the
-- system and runs its item twice. A single item runs once, in the
-- thread of the caller: it has no other to wait with.
inParallel :: Index -> (a -> Lookup b) -> [a] -> Lookup [b]
inParallel _ action [one] = (: []) <$> action one
inParallel index action items = ExceptT $ do
  cores <- getNumCapabilities
  let work = V.fromList items
      count = V.length work
  -- Each item writes its result at its rank, in the first pass or in the
  -- second: no pass over the results joins the two
  results <- MV.new count
  let item rank = MV.write results rank =<< runLookup (action (work V.! rank))
  waiting <- fromMemoryFirst (if count > inThread then cores else 1) count item
  unless (null waiting) $ void (fromDrive (pooled (min index.readsAtOnce (length waiting)) waiting item))
  sequence . V.toList <$> V.unsafeFreeze results

-- | The first pass of 'inParallel': the items of ranks 0 to the count,
-- less 1, with their bytes in memory only, on a count of threads; it
-- gives the ranks of the items that did not run, in order. One thread
-- is the thread of the caller.
--
-- Each thread runs all its items in one attempt ('fromMemory'): an
-- attempt costs a few hundred nanoseconds, as much as an item that reads
-- the ids of a few transactions, and a page of 200,000 transactions has
-- tens of thousands of such items. Once an item would wait for the
-- drive, its thread stops, and the others stop before their next item.
--
-- The ranks left are those of the items that stopped their thread and
-- those that no thread took: no mark for each item, and no pass over
-- them. With such marks, a result of @Maybe@ for each item and a pass
-- that joined the two passes, the fan-out of 200,000 items that do
-- almost nothing took 36 to 38 ms on 4 cores, against 29 to 30 ms
-- without them, and 34 ms on 32 threads with no attempt, as before
-- the attempts (2026-12-05).
fromMemoryFirst :: Int -> Int -> (Int -> IO ()) -> IO [Int]
fromMemoryFirst threads count item = do
  next <- newCounter
  cold <- newIORef False
  stopped <- newIORef []
  let walk current = do
        stop <- readIORef cold
        unless stop $ do
          rank <- takeNext next
          when (rank < count) $ writeIORef current rank >> item rank >> walk current
      worker = do
        current <- newIORef 0
        done <- fromMemory (walk current)
        when (isNothing done) $ do
          writeIORef cold True
          rank <- readIORef current
          atomicModifyIORef' stopped (\ranks -> (rank : ranks, ()))
  if workers <= 1 then worker else replicateConcurrently_ workers worker
  -- The first rank that no thread took
  untaken <- takeNext next
  ranks <- readIORef stopped
  pure (sort ranks ++ [untaken .. count - 1])
  where
    workers = min threads count

-- | The most items of 'inParallel' that run their attempts in the
-- thread of the caller. A thread costs a few microseconds, and an item
-- some tens: the spenders of a transaction run in its thread, and the
-- 100 transactions of a question share the cores.
inThread :: Int
inThread = 8

-- | Two lookups at once, or the failure of the first that has one.
--
-- The first runs with its bytes in memory only, in the thread of the
-- caller, as in 'inParallel'. When it would wait for the drive, the two
-- run at once, the second in a thread of its own, with no attempt: when
-- one read is cold, the other mostly is too. Else the second runs in an
-- attempt too, and again alone when it would wait.
together :: Lookup a -> Lookup b -> Lookup (a, b)
together one other = ExceptT $ do
  first' <- fromMemory (runLookup one)
  both <$> case first' of
    Nothing -> withAsync (runLookup other) (\later -> (,) <$> runLookup one <*> wait later)
    Just a -> (a,) <$> (maybe (runLookup other) pure =<< fromMemory (runLookup other))
  where
    both (a, b) = (,) <$> a <*> b

-- | Two lookups about a count of transactions: 'together' for a few, and
-- for many, two at once, each on a thread of its own. The parts of a
-- block of many transactions use it: its transactions, its undo data and
-- its spenders.
--
-- 'together' runs two parts whose bytes are in memory one after the
-- other, in the thread of the caller: for parts of tens of microseconds,
-- a thread costs more than it gains. Parts about many transactions take
-- milliseconds each. On testnet4 inside 4 cores (2026-12-05), the ids and
-- the places of pages of 200,000 transactions of two addresses took 66.6
-- and 69.4 ms with the parts one after the other; 60.8 and 69.3 ms at
-- once, with the first part in the thread of the caller; 56.5 and 61.4
-- ms with each part on a thread of its own, as before the attempts from
-- memory. Why the thread of the caller is slower for the first part was
-- not found. Such a page now works out its parts run by run, faster
-- still, and light questions beside it wait less
-- ('Haskoin.Indexer.Settled.Addresses.txRefs').
togetherFor :: Int -> Lookup a -> Lookup b -> Lookup (a, b)
togetherFor count one other
  | count > manyTransactions = ExceptT (both <$> concurrently (runLookup one) (runLookup other))
  | otherwise = together one other
  where
    both (a, b) = (,) <$> a <*> b

-- | The count of transactions past which 'togetherFor' runs its two
-- lookups at once. On testnet4, a page of 1,000 transactions took 0.24
-- ms with its two parts one after the other, and 0.26 ms before, at once
-- (inside the noise); a block of 112 transactions 1.05 ms against 1.20.
-- No count between 1,000 and 12,475 was measured.
manyTransactions :: Int
manyTransactions = 1000
