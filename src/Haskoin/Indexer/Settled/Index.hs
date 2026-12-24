{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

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
-- (@docs\/design\/layers.md@, "The three layers of an answer"). A server asks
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
-- ("Haskoin.Indexer.Cold"): no descriptor has a place of its own
-- that a read moves, so any count of threads reads the same descriptor
-- at once. The node's files are opened for each read, as
-- "Haskoin.Indexer.Node.BlocksFolder" reads them: a node has thousands of
-- them.
--
-- A question has the drive work on many of its reads at once
-- ('inParallel', 'oneByOne', 'together'): a drive of flash answers 100
-- reads at once in little more time than one. Each part of a question runs
-- until it misses bytes, and the thread of the question then waits for what
-- all the parts miss with one call, some 128 reads a thread, and runs them
-- again ("Haskoin.Indexer.FanOut"). What serves the questions bounds the
-- count of questions at once, and so the count of reads at once for the
-- whole index.
--
-- Where the system cannot say which bytes are in memory, the parts run on
-- threads that wait, @readsAtOnce@ at a time, and each part its own reads so
-- many at a time: @readsAtOnce@ squared at most, 1,024 with the default.
--
-- No gate bounds the reads of all questions together. A gate was
-- measured on mainnet with 100 questions of 135 reads at once
-- (@docs\/design\/cost-of-questions.md@, "The cost of each question"): every kind of gate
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
-- (@docs\/design\/cost-of-questions.md@, "The cost of each question"): with nothing in the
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
    Direct (..),
    DirectPair (..),
    withNodeFileOf,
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
    kernelOr,
    describeFailure,
    defect,
    orDefect,
    nodeDefect,
    orNodeDefect,
    nodeBlock,
    nodeUndo,
    nodeUndoPart,
    inParallel,
    oneByOne,
    together,
    togetherFor,
    manyTransactions,

    -- * Reads at a place
    positionedFile,
  )
where

import Control.Exception (IOException, bracket, try)
import Control.Monad (unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE, withExceptT)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise (encode)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHeader (..))
import Haskoin.Indexer.Cold (positionedFile)
import Haskoin.Indexer.FanOut qualified as FanOut
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), Blocks, blockAt, blockCount, blocksTable, heightOfHash, settledOutputCount, settledTxCount, txCounts)
import Haskoin.Indexer.Files.IdTable (idRecordSize)
import Haskoin.Indexer.Files.Manifest (FileName, GroupsFile (..), Manifest (..), SortedFile (..), SortedFiles (..), decodeManifest, fileNameText, manifestPath)
import Haskoin.Indexer.Files.Spenders (spenderSize)
import Haskoin.Indexer.Files.Txids (txidKeySize)
import Haskoin.Indexer.Files.Txs (txPlaceSize)
import Haskoin.Indexer.Files.UndoGroups (firstGroups, undoGroupSize)
import Haskoin.Indexer.Kernel.Descriptors (closeAgain, openAgain)
import Haskoin.Indexer.Kernel.Fetch (FetchFiles (..), FetchIndex, fetchIndex)
import Haskoin.Indexer.Kernel.Json (addressRules)
import Haskoin.Indexer.Kernel.Lookup (DirectFile, directFile)
import Haskoin.Indexer.Kernel.Rows (DirectIds, directIds)
import Haskoin.Indexer.Networks (hasTokens)
import Haskoin.Indexer.Node.BlockFiles (File (..), Place (..), headerSize)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder (..), Kind, readBlock, readUndo, readUndoPart, withKeptFileUnasked)
import Haskoin.Indexer.Node.UndoFiles (checkUndo)
import Haskoin.Indexer.Scan.AddressKey (addressKeySize)
import Haskoin.Network.Data (Net, Network)
import Sediment.File (Expected (..))
import Sediment.File qualified
import Sediment.Join (Sorted (..), SortedPair (..))
import Sediment.Parallel (atOnce)
import Sediment.Run (loadKeys)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorString, isUserError)
import System.Posix.IO (closeFd)
import System.Posix.Types (Fd (..))

-- | How to open an index.
data Settings = Settings
  { -- | the folder of the index, which holds its manifest
    folder :: !FilePath,
    -- | The most threads that wait for the reads of one question, where the
    -- system cannot say which bytes are in memory: see the head of the
    -- module.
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
data Index (n :: Net) = Index
  { -- | the network of the node, for the addresses of the answers
    network :: !(Network n),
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
    -- | the files that the kernels read themselves
    direct :: !(Maybe Direct),
    -- | the reads of the node's files
    node :: !NodeReads,
    -- | as in t'Settings'
    readsAtOnce :: !Int
  }

-- | The files of an index as the kernels read them themselves, past the
-- t'File' of each: the sorted files for "Haskoin.Indexer.Kernel.Lookup",
-- the table of ids for "Haskoin.Indexer.Kernel.Rows", and all that a
-- transaction needs for "Haskoin.Indexer.Kernel.Fetch". An index without
-- them reads through the files alone, with the same answers: a test that
-- counts the reads of a question opens such an index.
data Direct = Direct
  { txids :: !DirectPair,
    addresses :: !DirectPair,
    -- | the table of ids with the table of blocks, for the rows of a page
    ids :: !DirectIds,
    fetch :: !FetchIndex,
    -- | runs an action on a file of the node: 'withNodeFileOf'
    nodeFile :: forall a. Kind -> Int -> (Fd -> IO a) -> IO a
  }

-- | Runs an action on a file of the node, by its kind and its number, which
-- is kept open ('withKeptFileUnasked').
withNodeFileOf :: Direct -> Kind -> Int -> (Fd -> IO a) -> IO a
withNodeFileOf Direct {nodeFile} = nodeFile

-- | The base file and the recent file of a kind.
data DirectPair = DirectPair
  { base :: !DirectFile,
    recent :: !(Maybe DirectFile)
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
    "The node's files do not hold the last settled block at its place, in file "
      <> show place.file
      <> " at byte "
      <> show place.offset
      <> ": "
      <> why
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
withIndex :: Settings -> BlocksFolder n -> (Index n -> IO a) -> IO (Either OpenFailure a)
withIndex settings node action =
  bracket (openIndex settings node) (either (const (pure ())) snd) $ \case
    Left failure -> pure (Left failure)
    Right (index, _) -> Right <$> action index

-- | Opens the index of a folder, with the action that closes its files:
-- see 'withIndex'.
openIndex :: Settings -> BlocksFolder n -> IO (Either OpenFailure (Index n, IO ()))
openIndex settings node = openWith settings node Nothing

-- | Opens the index of a folder again after a fold or a join has
-- replaced its manifest, with the action that closes the files of the
-- new value. The tables of first keys of the base files are those of the
-- index before, when the manifest names the same base files: they are
-- most of the memory of an open index, 274 MB on mainnet, and only the
-- first build and a join of base and recent
-- ("Haskoin.Indexer.Follow.Join") change them. The index before stays
-- open, and its readers keep reading it: see "Haskoin.Indexer.Follow".
reopenIndex :: Settings -> BlocksFolder n -> Index n -> IO (Either OpenFailure (Index n, IO ()))
reopenIndex settings node before = openWith settings node (Just before)

-- | Opens the index of a folder, with the tables of the base files of an
-- index opened before, if any, when the manifest names the same files.
openWith :: Settings -> BlocksFolder n -> Maybe (Index n) -> IO (Either OpenFailure (Index n, IO ()))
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
  -- Each file again for the kernels, which read them all
  forKernels <- lift (mapM (openAgain . fst) opened)
  let close = mapM_ closeAgain forKernels >> mapM_ (closeFd . fst) opened
  case zip forKernels (map snd opened) of
    (txsAgain, txs) : (idsAgain, ids) : (spendersAgain, spenders) : (groupsAgain, undoGroups) : sorted
      | Just (txids, directTxids, rest) <- pair txidKeys sorted,
        Just (addresses, directAddresses, []) <- pair addressKeys rest -> do
          directRows <- lift (directIds blocks idsAgain (hasTokens node.network))
          fetch <-
            lift . fetchIndex $
              FetchFiles
                { txids = (directTxids.base, directTxids.recent),
                  blocks,
                  firstGroups = groups,
                  groupSize = manifest.undoGroups.groupSize,
                  txs = txsAgain,
                  ids = idsAgain,
                  spenders = spendersAgain,
                  undoGroups = groupsAgain,
                  key = node.key,
                  rules = addressRules node.network
                }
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
                  direct =
                    Just
                      Direct
                        { txids = directTxids,
                          addresses = directAddresses,
                          ids = directRows,
                          fetch,
                          nodeFile = withKeptFileUnasked node
                        },
                  node = fromNode,
                  readsAtOnce
                },
              close
            )
    -- Never: 'openParts' opens each file that it is given, or none
    _ -> lift close >> throwE (IndexDiffers settings.folder "the files of the index were not all opened")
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
      ((fd, baseFile) : rest, Nothing) ->
        Just (SortedPair (Sorted base baseFile) Nothing, DirectPair (directFile base fd) Nothing, rest)
      ((fd, baseFile) : (recentFd, recentFile) : rest, Just keys) ->
        Just (SortedPair (Sorted base baseFile) (Just (Sorted keys recentFile)), DirectPair (directFile base fd) (Just (directFile keys recentFd)), rest)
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

-- | Opens files of the index for reads at a place, and checks their
-- sizes ('Sediment.File.openParts'): each file with its descriptor, or
-- none, and the reason. The reads are those of "Haskoin.Indexer.Cold".
openParts :: [(FilePath, Expected)] -> IO (Either OpenFailure [(Fd, File IO)])
openParts parts =
  Sediment.File.openParts parts >>= \case
    Left (name, why) -> pure (Left (IndexDiffers name why))
    Right opened -> Right <$> sequence [(\size -> (fd, positionedFile name size fd)) <$> file.size | ((name, _), (fd, file)) <- zip parts opened]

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
  | -- | The index and the undo data of the node do not agree on an output
    -- that a new block spends, with how: which one is wrong is not known.
    Disagreement !String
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
  Disagreement why -> "The index and the undo data of the node do not agree: " <> why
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

-- | What a kernel finds in a file of the index, or, for what it does not
-- decide and for an index without 'direct', what the path in Haskell finds:
-- see "Haskoin.Indexer.Kernel.Lookup".
kernelOr :: Maybe file -> (file -> IO (Maybe a)) -> Lookup a -> Lookup a
kernelOr file ask otherwise' = maybe (pure Nothing) (lift . ask) file >>= maybe otherwise' pure
{-# INLINE kernelOr #-}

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
nodeBlock :: Index n -> Place -> Lookup ByteString
nodeBlock index place = ExceptT (first (NodeDefect place . show) <$> tryIO (index.node.block place))

-- | The undo data at a place of the node's undo files, then its
-- checksum. A file that has fewer, or that cannot be read, is a
-- 'NodeDefect'.
nodeUndo :: Index n -> Place -> Lookup ByteString
nodeUndo index place = ExceptT (first (NodeDefect place . show) <$> tryIO (index.node.undo place))

-- | The bytes at a place of the node's undo files: a group of undo
-- entries, with no checksum. A file that has fewer, or that cannot be
-- read, is a 'NodeDefect'.
nodeUndoPart :: Index n -> Place -> Lookup ByteString
nodeUndoPart index place = ExceptT (first (NodeDefect place . show) <$> tryIO (index.node.undoPart place))

-- | A lookup of each item, in the order of the items, or the failure of
-- the first item that has one, on the free cores, with the reads that they
-- miss at once on the drive: see "Haskoin.Indexer.FanOut". The lookup of an
-- item may have several items of its own: see the head of the module.
inParallel :: Index n -> (a -> Lookup b) -> [a] -> Lookup [b]
inParallel index action items = ExceptT (FanOut.inParallel index.readsAtOnce (runLookup . action) items)

-- | 'inParallel' for small lookups, which stay in the thread of the
-- caller: see 'Haskoin.Indexer.FanOut.oneByOne'.
oneByOne :: Index n -> (a -> Lookup b) -> [a] -> Lookup [b]
oneByOne index action items = ExceptT (FanOut.oneByOne index.readsAtOnce (runLookup . action) items)

-- | Two lookups, or the failure of the first that has one: one after the
-- other in the thread of the caller, with the reads that both miss at once
-- on the drive ('Haskoin.Indexer.FanOut.oneByOne').
together :: Lookup a -> Lookup b -> Lookup (a, b)
together one other = joined <$> ExceptT (FanOut.oneByOne 2 runLookup [Left <$> one, Right <$> other])
  where
    joined = \case
      [Left a, Right b] -> (a, b)
      _ -> error "Haskoin.Indexer.Settled.Index.together: not one result for each lookup"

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
-- ('Haskoin.Indexer.Settled.Rows.txParts').
togetherFor :: Int -> Lookup a -> Lookup b -> Lookup (a, b)
togetherFor count one other
  | count > manyTransactions = ExceptT (atOnce (runLookup one) (runLookup other))
  | otherwise = together one other

-- | The count of transactions past which 'togetherFor' runs its two
-- lookups at once. On testnet4, a page of 1,000 transactions took 0.24
-- ms with its two parts one after the other, and 0.26 ms before, at once
-- (inside the noise); a block of 112 transactions 1.05 ms against 1.20.
-- No count between 1,000 and 12,475 was measured.
manyTransactions :: Int
manyTransactions = 1000
