{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Store
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The wallet store: the folded blocks of wallet mode, in the folder of a
-- generation, and its reads.
--
-- == The problem
--
-- Wallet mode keeps the blocks of its tip layer in memory and folds the
-- older ones into files, as the whole index does. But its node is
-- pruned: the files must hold everything that an answer about a watched
-- address needs, with no read of the node, and nothing about the other
-- addresses. A fold must also be undone when the node disconnects a
-- folded block, and a stop at any moment must leave the files as they
-- were before a fold or after it.
--
-- == The files
--
-- * @manifest@: which files hold the store, and how much of each
--   ("Haskoin.Indexer.Wallet.Store.Manifest"). Written last: its rename
--   commits a fold.
-- * @blocks.dat@: a line of 180 bytes for each block of the main chain
--   up to the folded height, the format of the whole index
--   ("Haskoin.Indexer.Files.Blocks"), with its numbers of transactions
--   and of outputs, its sums and its work. Its places in the node's
--   files mean nothing here: the block file and its offset are 0, the
--   size of the block is kept (the answer of a block gives it), and the
--   place of the undo data is all zero, which reads as none
--   ('Haskoin.Indexer.Wallet.Tip.blockEntryOf'). A fold appends its lines.
-- * @records.dat@: each transaction that the wallet keeps, whole
--   ("Haskoin.Indexer.Wallet.Record"), by its number; and its table of
--   first keys, @records-keys.dat@ ("Haskoin.Indexer.Files.Sorted"). A
--   fold appends to both: its numbers are above all others.
-- * @txids-N.dat@: for each record, by its id: the id (32 bytes, as a
--   block holds it), its number (4, most significant first), the
--   position of its first output in its block (4) and its kind (1): 41
--   bytes.
-- * @spenders-N.dat@: for each output of a wallet transaction that a
--   folded block spends: the number of the transaction and the index of
--   the output, the number of the spender and the index of its input, 4
--   bytes each, most significant first, sorted; the first 4 bytes are
--   the key of the table, so that the spenders of one transaction are in
--   one block of the file.
-- * @addresses-N.dat@: the record of each watched address key that a
--   folded block paid, in the format of the base address file of the
--   whole index ("Haskoin.Indexer.Files.Address.Record"), by key: the
--   same history, unspent outputs, received total and balance, with the
--   same numbers.
-- * @journal-N.dat@: what the fold of each block that may be undone
--   changed ("Haskoin.Indexer.Wallet.Journal").
-- * The files of the seen set ("Haskoin.Indexer.Wallet.Seen.Writer"),
--   whose state the manifest holds.
-- * @frozen.dat@, during a new first sync only: the lines of
--   @blocks.dat@ of the generation before it, which it read to the end
--   ('frozenName'). A fold adds the keys of a block to the seen set only
--   when the block is not the one of its frozen line: the seen set of the
--   new generation starts as the set of the one before, linked, which
--   holds the keys of those blocks already, and would otherwise hold them
--   twice. The file goes once the folds pass its last line.
--
-- The tables of the files whose name has a number are built when the
-- store opens, from the files: they are small. Their files are written
-- anew at each fold, under the number of its commit, and the files of
-- the commit before are deleted once the manifest names the new ones.
--
-- Everything of a generation is in its folder: a new first sync makes
-- its own, and links the files of the seen set of the generation before
-- into it ('Haskoin.Indexer.Wallet.Seen.Writer.linkInto'); it copies the
-- lines of @blocks.dat@ that the store before counts into its frozen
-- lines, since its own @blocks.dat@ starts empty and the start deletes
-- the folder before once the new one is live.
--
-- == Refusals
--
-- A fold, an undo and a merge of the seen set are refused (@Left@) only
-- before their commit: the store given stays the current one, and the
-- files written for the commit that did not come are written over by the
-- next. After the commit, the store opens the files of its new
-- generation; when they do not read back as it wrote them, which only a
-- change of the drive behind it can cause, the step throws: no store
-- value matches the drive any more, and a start opens what was
-- committed.
--
-- == Readers
--
-- The answers read a store from several threads while the follower
-- folds and undoes (the readers in "Haskoin.Indexer.Wallet.Index"). Every
-- read gives its place (@pread@), so threads share the descriptors. A
-- store value stays readable, with the answers of its commit, until its
-- last reader is done, as the open index of the whole index does:
--
-- * Each commit opens the files whose name has a number anew, and a
--   snapshot of the seen set ('storeSnapshot'): a __generation__ of the
--   store, which counts its readers ('holdStore', 'letGoStore'). The
--   commit after it does not close them, and deletes the files, which
--   the system keeps while they are open. They close when a newer
--   generation is shown to the readers and the last reader of theirs is
--   done ('retireOlder'); a generation that no reader was shown closes
--   at the next commit. A merge of the seen set is a commit too.
-- * @blocks.dat@ and the file of records grow at each fold, past what
--   older generations read. An undo cuts neither: its manifest counts
--   less, a start cuts the rest, and the next fold writes over it. That
--   fold must not run while a reader holds a generation from before the
--   undo: 'retireOlder' waits for those readers.
--
-- == Memory
--
-- An open store holds the number of the first transaction of each
-- folded block (4 bytes a block: 3.7 MB for the 930,000 blocks of
-- Bitcoin), the tables of first keys of its sorted files, its journal,
-- the first 12 bytes of the id of each of its wallet transactions in a
-- 'KeyTable' (about 30 bytes each), and the tables of the seen set. Not
-- the lines of @blocks.dat@: they are read when asked.
module Haskoin.Indexer.Wallet.Store
  ( -- * An open store
    Store,
    openStore,
    createStore,
    frozenName,
    closeStore,
    storeFolder,
    storeManifest,
    storeHeight,
    storeLastEntry,
    storeWalletIds,
    storeSeen,
    storeJournal,
    storeFiles,

    -- * Readers
    storeSnapshot,
    holdStore,
    letGoStore,
    showStore,
    retireOlder,

    -- * Reads
    entryAt,
    heightOfNumber,
    lookupFundings,
    storeTxids,
    recordAt,
    addressOf,
    spendingsOf,
    allAddresses,
    allRecords,
    lastFoldedRecords,

    -- * Writes
    StorePoint (..),
    FoldBlock (..),
    foldBlocks,
    undoLastBlock,

    -- * Merges of the seen set
    mergeSeen,
    WrittenStep,
    writeSeenStep,
    commitSeenStep,
    seenMergeDue,
    seenPile,
  )
where

import Control.Concurrent.STM (STM, TVar, atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (bracket, bracketOnError, mask, onException)
import Control.Monad (forM, forM_, unless, when)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short qualified as SBS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.List (sort, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, listToMaybe)
import Data.Serialize (decode, encode, putWord32be, runPut)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Foreign.Ptr (castPtr)
import Haskoin.Block.Common (BlockHeader)
import Haskoin.Indexer.Build.Drive (removeIfThere, syncFile, writeAt, writeDurably)
import Haskoin.Indexer.Exceptions (closeEach)
import Haskoin.Indexer.Files.Address.Fold (Changes (..), changedData)
import Haskoin.Indexer.Files.Address.Lookup (Found (..), findAddress)
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Kind (..), Start (..))
import Haskoin.Indexer.Files.Address.Record qualified as Address
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), decodeEntry, encodeEntry)
import Haskoin.Indexer.Files.Blocks qualified as Blocks
import Haskoin.Indexer.Files.Manifest (fileNameText)
import Haskoin.Indexer.Files.Sorted (Edit (..), FirstKeys, Seam (..), Span (..), blockOf, editPart, fileStart, fixedKeys, loadKeys, mergeFixed, partKeys, recordsBelow)
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Settled.Index (positionedFile)
import Haskoin.Indexer.Wallet.Journal (JournalEntry (..), decodeJournal, encodeJournal, undoChanges)
import Haskoin.Indexer.Wallet.KeyTable (KeyTable, bytesWords, emptyTable, insertKeys)
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..), numberBytes)
import Haskoin.Indexer.Wallet.Record qualified as Record
import Haskoin.Indexer.Wallet.Seen.Coder (Width)
import Haskoin.Indexer.Wallet.Seen.Snapshot (Snapshot, closeSnapshot, openSnapshot)
import Haskoin.Indexer.Wallet.Seen.State (Policy, Run (..), RunFile (..), SeenState (..), fileBytes, pileOf)
import Haskoin.Indexer.Wallet.Seen.Writer (Change (..), SeenPoint (..), Writer, applyChange, openWriter, piecesOf, stepDue, writeFold, writeStep, writerState)
import Haskoin.Indexer.Wallet.Store.Manifest
import Haskoin.Indexer.Wallet.Tip (Funding (..), Spending (..))
import Haskoin.Transaction.Common (TxHash)
import System.Directory (doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO (IOMode (ReadMode), SeekMode (AbsoluteSeek), hSeek, withBinaryFile)
import System.Posix.Files (fileSize, getFdStatus, getFileStatus, setFileSize)
import System.Posix.IO (OpenMode (..), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (Fd)
import System.Posix.Unistd (fileSynchronise)

-- | A sorted file of a store, open: its table and its bytes.
data Sorted = Sorted
  { keys :: !FirstKeys,
    file :: !(File IO),
    fd :: !Fd
  }

-- | The files of one commit of a store that its answers read, and their
-- readers: see the readers in the head of the module.
data Generation = Generation
  { -- | rising with each commit that opens files
    number :: !Int,
    -- | the undos of the open store before this generation
    undos :: !Int,
    users :: !(TVar Int),
    -- | whether a reader was given a wallet of this generation
    shown :: !(TVar Bool),
    -- | replaced by a newer generation that readers are shown
    retired :: !(TVar Bool),
    -- | the seen set of the commit
    snapshot :: !Snapshot,
    close :: IO ()
  }

-- | An open wallet store: see the head of the module.
data Store = Store
  { folder :: !FilePath,
    manifest :: !StoreManifest,
    -- | the number of the first transaction of each folded block, and
    -- the line of the last one
    firstTxs :: !(VU.Vector Word32),
    lastEntry :: !(Maybe BlockEntry),
    blocksFd :: !Fd,
    recordsFd :: !Fd,
    records :: !Sorted,
    txids :: !Sorted,
    spenders :: !Sorted,
    addresses :: !Sorted,
    journal :: ![JournalEntry],
    walletIds :: !KeyTable,
    seen :: !Writer,
    generation :: !Generation,
    -- | the generations of the open store whose files are open, by number
    generations :: !(TVar (IntMap Generation))
  }

-- | The folder of a store.
storeFolder :: Store -> FilePath
storeFolder store = store.folder

-- | The manifest of a store.
storeManifest :: Store -> StoreManifest
storeManifest store = store.manifest

-- | The height of the last folded block: -1 when none is.
storeHeight :: Store -> Int
storeHeight store = store.manifest.blocks - 1

-- | The line of @blocks.dat@ of the last folded block.
storeLastEntry :: Store -> Maybe BlockEntry
storeLastEntry store = store.lastEntry

-- | The first 12 bytes of the ids of the wallet transactions of a store.
storeWalletIds :: Store -> KeyTable
storeWalletIds store = store.walletIds

-- | The writer of the seen set of a store.
storeSeen :: Store -> Writer
storeSeen store = store.seen

-- | The journal of a store, by rising height.
storeJournal :: Store -> [JournalEntry]
storeJournal store = store.journal

-- | The files of a store that its manifest names, but those of its seen
-- set.
storeFiles :: StoreManifest -> [FilePath]
storeFiles m =
  [ "manifest",
    "blocks.dat",
    "records.dat",
    "records-keys.dat",
    numberedName "txids" m.txidsFile,
    numberedName "spenders" m.spendersFile,
    numberedName "addresses" m.addressesFile,
    numberedName "journal" m.journalFile
  ]

-- | Bytes of a line of the file of ids, and of the file of spenders.
txidSize, spendingSize :: Int
txidSize = 41
spendingSize = 16

-- | Opens the store of a folder, or makes an empty one there with a
-- seen set of a width, whose merges follow a policy. First puts the
-- folder in the state that its
-- manifest names: cuts @blocks.dat@ and the file of records to their
-- counts, and deletes every file of a store or of a seen set that the
-- manifest does not name, what a fold or an undo that stopped left.
-- Refused, with the reason: a manifest that does not decode, a file that
-- it names whose size or bytes do not match it, or a file of the seen set
-- that is missing. A file of the store that is missing throws.
-- Refused or thrown, it leaves no file open: each opening closes those
-- before it.
openStore :: Policy -> Width -> FilePath -> IO (Either String Store)
openStore policy width folder = do
  there <- doesFileExist (storeManifestPath folder)
  manifest <-
    if there
      then decodeStoreManifest <$> BS.readFile (storeManifestPath folder)
      else Right <$> createStore folder (emptyManifest width).seen
  either (pure . Left) (openManifest policy folder) manifest

-- | Makes an empty store in a folder, that has folded no block, with the
-- files of a seen set in the folder: an empty set, or the set of the
-- generation before, which a new first sync links
-- ('Haskoin.Indexer.Wallet.Seen.Writer.linkInto'). Its manifest is
-- written last, and commits it.
createStore :: FilePath -> SeenState -> IO StoreManifest
createStore folder seen = do
  let empty = manifestOfSeen seen
  forM_ (drop 1 (storeFiles empty)) (\name -> BS.writeFile (folder </> name) BS.empty >> syncFile (folder </> name))
  writeDurably (storeManifestPath folder) (encodeStoreManifest empty)
  pure empty

-- | The file of the frozen lines of a store: see the head of the module.
frozenName :: FilePath
frozenName = "frozen.dat"

-- | Opens the store that a manifest names, with the policy of the merges
-- of its seen set.
openManifest :: Policy -> FilePath -> StoreManifest -> IO (Either String Store)
openManifest policy folder m = do
  cutTo (folder </> "blocks.dat") (m.blocks * Blocks.entrySize)
  cutTo (folder </> "records.dat") m.recordsEnd
  cutTo (folder </> "records-keys.dat") m.keysEnd
  names <- listDirectory folder
  let named = Set.fromList (storeFiles m)
      ours name = name `elem` ["blocks.dat", "records.dat", "records-keys.dat"] || any (\kind -> (kind <> "-") `isPrefix` name) ["txids", "spenders", "addresses", "journal"] || ".new" `isSuffix` name
  forM_ [name | name <- names, ours name, Set.notMember name named] (removeIfThere . (folder </>))
  seenOpened <- openWriter policy folder m.seen
  case seenOpened of
    Left why -> pure (Left why)
    Right seen -> do
      blocksBytes <- BS.readFile (folder </> "blocks.dat")
      let firstTxs = VU.generate m.blocks (\h -> littleEndian (BS.take 4 (BS.drop (h * Blocks.entrySize + 104) blocksBytes)))
          lastLine = if m.blocks == 0 then Right Nothing else Just <$> decodeEntry (BS.take Blocks.entrySize (BS.drop ((m.blocks - 1) * Blocks.entrySize) blocksBytes))
      case lastLine of
        Left why -> pure (Left ("blocks.dat of the wallet store: " <> why))
        Right lastEntry
          | BS.length blocksBytes < m.blocks * Blocks.entrySize -> pure (Left "blocks.dat of the wallet store has fewer lines than its manifest says")
          | otherwise ->
              keptOpen (openFd (folder </> "blocks.dat") ReadWrite defaultFileFlags) closeFd $ \blocksFd ->
                keptOpen (openFd (folder </> "records.dat") ReadWrite defaultFileFlags) closeFd $ \recordsFd -> do
                  keysBytes <- BS.readFile (folder </> "records-keys.dat")
                  generations <- newTVarIO IntMap.empty
                  buildStore folder m firstTxs lastEntry blocksFd recordsFd keysBytes seen generations 0 0
  where
    isPrefix prefix name = take (length prefix) name == prefix
    isSuffix suffix name = reverse (take (length suffix) (reverse name)) == suffix

-- | The store of an opened manifest, from its files: a new generation,
-- with its number and the undos before it, among the generations of the
-- open store.
buildStore :: FilePath -> StoreManifest -> VU.Vector Word32 -> Maybe BlockEntry -> Fd -> Fd -> ByteString -> Writer -> TVar (IntMap Generation) -> Int -> Int -> IO (Either String Store)
buildStore folder m firstTxs lastEntry blocksFd recordsFd keysBytes seen generations number undos = do
  journalBytes <- BS.readFile (folder </> numberedName "journal" m.journalFile)
  txidsBytes <- BS.readFile (folder </> numberedName "txids" m.txidsFile)
  spendersBytes <- BS.readFile (folder </> numberedName "spenders" m.spendersFile)
  addressBytes <- BS.readFile (folder </> numberedName "addresses" m.addressesFile)
  let sizes = [(numberedName "txids" m.txidsFile, BS.length txidsBytes, m.txidsCount * txidSize), (numberedName "spenders" m.spendersFile, BS.length spendersBytes, m.spendersCount * spendingSize), (numberedName "addresses" m.addressesFile, BS.length addressBytes, m.addressesBytes), (numberedName "journal" m.journalFile, BS.length journalBytes, m.journalBytes)]
  case [name | (name, got, want) <- sizes, got /= want] of
    name : _ -> pure (Left (name <> " of the wallet store has another size than its manifest says"))
    [] -> do
      let tables = do
            recordKeys <- loadKeys 4 m.recordsEnd keysBytes
            txidKeys <- fixedKeys 32 txidSize txidsBytes
            spenderKeys <- fixedKeys 4 spendingSize spendersBytes
            addressKeys <- addressTable addressBytes
            journal <- decodeJournal journalBytes
            pure (recordKeys, txidKeys, spenderKeys, addressKeys, journal)
      case tables of
        Left why -> pure (Left ("the wallet store: " <> why))
        Right (recordKeys, txidKeys, spenderKeys, addressKeys, journal) -> do
          -- Each opening closes those before it when it throws
          (txids, spenders, addresses, snapshot) <-
            bracketOnError (openSorted (folder </> numberedName "txids" m.txidsFile) txidKeys) closeSorted $ \txids ->
              bracketOnError (openSorted (folder </> numberedName "spenders" m.spendersFile) spenderKeys) closeSorted $ \spenders ->
                bracketOnError (openSorted (folder </> numberedName "addresses" m.addressesFile) addressKeys) closeSorted $ \addresses ->
                  (,,,) txids spenders addresses <$> openSnapshot seen
          generation <- Generation number undos <$> newTVarIO 0 <*> newTVarIO False <*> newTVarIO False <*> pure snapshot <*> pure (closeEach (map closeSorted [txids, spenders, addresses] <> [closeSnapshot snapshot]))
          atomically (modifyTVar' generations (IntMap.insert number generation))
          pure . Right $
            Store
              { folder,
                manifest = m,
                firstTxs,
                lastEntry,
                blocksFd,
                recordsFd,
                records = Sorted {keys = recordKeys, file = positionedFile (folder </> "records.dat") m.recordsEnd recordsFd, fd = recordsFd},
                txids,
                spenders,
                addresses,
                journal,
                walletIds = walletIdsOf txidsBytes,
                seen,
                generation,
                generations
              }

-- | Opens a sorted file of a store with its table.
openSorted :: FilePath -> FirstKeys -> IO Sorted
openSorted path keys = do
  fd <- openFd path ReadOnly defaultFileFlags
  size <- (fromIntegral . fileSize <$> getFdStatus fd) `onException` closeFd fd
  pure Sorted {keys, file = positionedFile path size fd, fd}

-- | Closes a sorted file of a store.
closeSorted :: Sorted -> IO ()
closeSorted sorted = closeFd sorted.fd

-- | A file opened for a step that may be refused or throw: closed once
-- when it does, and kept open by a step that gives its value, which then
-- holds it. This is 'bracketOnError' written out, with the close of a
-- refusal after its handler: a close that throws there must not be
-- followed by a second one, which could close a file that another thread
-- opened under the same number meanwhile.
keptOpen :: IO handle -> (handle -> IO ()) -> (handle -> IO (Either String a)) -> IO (Either String a)
keptOpen open close step = mask $ \restore -> do
  handle <- open
  result <- restore (step handle) `onException` close handle
  case result of
    Left why -> close handle >> pure (Left why)
    Right value -> pure (Right value)

-- | The table of first keys of an address file of a store.
addressTable :: ByteString -> Either String FirstKeys
addressTable bytes = do
  (entries, _) <- partKeys addressKeySize Address.recordSizeAt fileStart bytes
  loadKeys addressKeySize (BS.length bytes) entries

-- | The first 12 bytes of the ids of the wallet transactions of a file
-- of ids.
walletIdsOf :: ByteString -> KeyTable
walletIdsOf bytes = insertKeys emptyTable [bytesWords bytes (n * txidSize) | n <- [0 .. BS.length bytes `div` txidSize - 1], BS.index bytes (n * txidSize + 40) == 0]

-- | Closes the files of a store, of every generation. No read may run on
-- it after.
closeStore :: Store -> IO ()
closeStore store = do
  open <- atomically (readTVar store.generations <* writeTVar store.generations IntMap.empty)
  closeEach ([g.close | g <- IntMap.elems open] <> map closeFd [store.blocksFd, store.recordsFd])

-- | The seen set of the commit of a store, open as long as the store is
-- readable: for the keys that the store does not watch.
storeSnapshot :: Store -> Snapshot
storeSnapshot store = store.generation.snapshot

-- | Counts a reader of a store, which may read it until 'letGoStore'.
holdStore :: Store -> STM ()
holdStore store = modifyTVar' store.generation.users (+ 1)

-- | Ends a reader of a store: the files of its generation close when it
-- was the last and a newer generation was shown.
letGoStore :: Store -> IO ()
letGoStore store = do
  let g = store.generation
  closing <- atomically $ do
    modifyTVar' g.users (subtract 1)
    (&&) . (== 0) <$> readTVar g.users <*> readTVar g.retired
  when closing (closeGeneration store g)

-- | Notes that readers may be given a store: its files then stay open
-- after the next commit, until 'retireOlder' and their last reader.
showStore :: Store -> STM ()
showStore store = writeTVar store.generation.shown True

-- | Retires every generation older than the one of a store, once readers
-- are shown this one: each closes when its last reader is done. Then
-- waits until no reader holds a generation from before an undo of this
-- store: the next fold writes over lines that those read.
retireOlder :: Store -> IO ()
retireOlder store = do
  let now = store.generation
  closing <- atomically $ do
    older <- filter (\g -> g.number < now.number) . IntMap.elems <$> readTVar store.generations
    fmap catMaybes . forM older $ \g -> do
      already <- readTVar g.retired
      writeTVar g.retired True
      idle <- (== 0) <$> readTVar g.users
      pure (if idle && not already then Just g else Nothing)
  closeEach (map (closeGeneration store) closing)
  atomically $ do
    open <- IntMap.elems <$> readTVar store.generations
    check (all (\g -> g.number >= now.number || g.undos == now.undos) open)

-- | Closes the files of a generation, which leaves the open ones.
closeGeneration :: Store -> Generation -> IO ()
closeGeneration store g = atomically (modifyTVar' store.generations (IntMap.delete g.number)) >> g.close

-- | Cuts a file to a size, if it is longer, and has it written to the
-- drive.
cutTo :: FilePath -> Int -> IO ()
cutTo path size = do
  there <- doesFileExist path
  when there $ do
    now <- fromIntegral . fileSize <$> getFileStatus path
    when (now > size) (setFileSize path (fromIntegral size) >> syncFile path)

-- | The line of @blocks.dat@ of a folded height. The answers read it
-- from several threads on one descriptor, so the read gives its place
-- ('positionedFile', @pread@): a seek then a read would let another
-- thread move the place between the two.
entryAt :: Store -> Int -> IO (Either String BlockEntry)
entryAt store height
  | height < 0 || height >= store.manifest.blocks = pure (Left ("the wallet store has no block at height " <> show height))
  | otherwise = decodeEntry <$> blocksFile.range (height * Blocks.entrySize) Blocks.entrySize
  where
    blocksFile = positionedFile "blocks.dat" (store.manifest.blocks * Blocks.entrySize) store.blocksFd

-- | The height of the folded block of a transaction number: 'Nothing'
-- past the folded blocks.
heightOfNumber :: Store -> Word32 -> Maybe Int
heightOfNumber store number
  | VU.null store.firstTxs || number < VU.head store.firstTxs = Nothing
  | maybe True (\line -> number >= line.firstTx + line.txCount) store.lastEntry = Nothing
  | otherwise = Just (go 0 (VU.length store.firstTxs))
  where
    -- The last height whose first number is not above it, from low to
    -- before high
    go low high
      | high - low <= 1 = low
      | store.firstTxs VU.! middle <= number = go middle high
      | otherwise = go low middle
      where
        middle = (low + high) `div` 2

-- | The block of a sorted file that may hold a key, read whole.
blockBytes :: Sorted -> ByteString -> IO (Maybe ByteString)
blockBytes sorted key = case blockOf sorted.keys key of
  Nothing -> pure Nothing
  Just span' -> Just <$> sorted.file.range span'.offset span'.size

-- | Where the wallet store keeps each of these transactions: those that
-- it does not keep are left out.
lookupFundings :: Store -> [TxHash] -> IO (Map TxHash Funding)
lookupFundings store txids = Map.fromList . catMaybes <$> mapM one txids
  where
    one txid = do
      let key = encode txid
      found <- blockBytes store.txids key
      pure $ do
        bytes <- found
        let at = recordsBelow txidSize key bytes
            line = BS.take txidSize (BS.drop (at * txidSize) bytes)
        if BS.take 32 line == key && BS.length line == txidSize
          then Just (txid, Funding {number = bigEndian (BS.take 4 (BS.drop 32 line)), firstOutput = bigEndian (BS.take 4 (BS.drop 36 line)), kind = if BS.index line 40 == 0 then WalletTx else SpenderRecord})
          else Nothing

-- | The ids of every transaction that the store keeps, wallet
-- transactions and spender records.
storeTxids :: Store -> IO [TxHash]
storeTxids store = do
  bytes <- store.txids.file.range 0 (store.manifest.txidsCount * txidSize)
  pure [txid | n <- [0 .. BS.length bytes `div` txidSize - 1], Right txid <- [decode (BS.take 32 (BS.drop (n * txidSize) bytes))]]

-- | A number of 4 bytes, least significant first.
littleEndian :: ByteString -> Word32
littleEndian = BS.foldr' (\byte n -> n * 256 + fromIntegral byte) 0

-- | A number of 4 bytes, most significant first.
bigEndian :: ByteString -> Word32
bigEndian = BS.foldl' (\n byte -> n * 256 + fromIntegral byte) 0

-- | The record of a number, if the store keeps one.
recordAt :: Store -> Word32 -> IO (Either String (Maybe Record))
recordAt store number = do
  let key = numberBytes number
  found <- blockBytes store.records key
  pure $ case found of
    Nothing -> Right Nothing
    Just bytes -> walk bytes 0
      where
        walk block at
          | at >= BS.length block = Right Nothing
          | size == 0 || at + size > BS.length block = Left "the file of records of the wallet store is not whole"
          | BS.take 4 (BS.drop at block) == key = Just <$> Record.decodeRecord (BS.take size (BS.drop at block))
          | otherwise = walk block (at + size)
          where
            size = Record.recordSizeAt block at

-- | The record of an address key in the store, if a folded block paid it.
addressOf :: Store -> AddressKey -> IO (Either String (Maybe AddressData))
addressOf store key =
  findAddress Base store.addresses.keys store.addresses.file key >>= \case
    Left why -> pure (Left why)
    Right Nothing -> pure (Right Nothing)
    Right (Just found) -> do
      bytes <- if BS.length found.loaded >= found.start.size then pure found.loaded else store.addresses.file.range found.place found.start.size
      pure (Just . fst <$> Address.decodeRecord Base bytes)

-- | Every address record of a store, by key: for a start, which finds the
-- uses of each chain again in them.
allAddresses :: Store -> IO (Either String [AddressData])
allAddresses store = do
  bytes <- store.addresses.file.range 0 store.manifest.addressesBytes
  pure (go bytes)
  where
    go bytes
      | BS.null bytes = Right []
      | otherwise = Address.decodeRecord Base bytes >>= \(address, rest) -> (address :) <$> go rest

-- | The records of the last folded block of a store, which its journal
-- entry places in the file of records. Refused: a store whose journal
-- does not hold its last folded block.
lastFoldedRecords :: Store -> IO (Either String [Record])
lastFoldedRecords store = case reverse store.journal of
  entry : _ | entry.height == storeHeight store -> recordsFrom store entry.recordsEnd
  _ -> pure (Left "the journal of the wallet store has no entry for its last folded block")

-- | Every record of a store, by number: what a new first sync or an
-- export reads whole.
allRecords :: Store -> IO (Either String [Record])
allRecords store = recordsFrom store 0

-- | The records of a store from an offset of its file of records to its
-- end.
recordsFrom :: Store -> Int -> IO (Either String [Record])
recordsFrom store at = walk <$> store.records.file.range at (store.manifest.recordsEnd - at)
  where
    walk bytes
      | BS.null bytes = Right []
      | size == 0 || size > BS.length bytes = Left "the file of records of the wallet store is not whole"
      | otherwise = (:) <$> Record.decodeRecord (BS.take size bytes) <*> walk (BS.drop size bytes)
      where
        size = Record.recordSizeAt bytes 0

-- | The spenders of the outputs of a transaction of the store, by rising
-- index of the output.
spendingsOf :: Store -> Word32 -> IO [Spending]
spendingsOf store number = do
  found <- blockBytes store.spenders (numberBytes number)
  pure $ case found of
    Nothing -> []
    Just bytes ->
      [ spending
      | n <- [0 .. BS.length bytes `div` spendingSize - 1],
        let spending = spendingAt (BS.take spendingSize (BS.drop (n * spendingSize) bytes)),
        spending.funding == number
      ]

-- | A spender from its 16 bytes.
spendingAt :: ByteString -> Spending
spendingAt bytes = Spending {funding = word 0, output = word 4, spender = word 8, input = word 12}
  where
    word at = bigEndian (BS.take 4 (BS.drop at bytes))

-- | The 16 bytes of a spender.
spendingBytes :: Spending -> ByteString
spendingBytes s = runPut (mapM_ putWord32be [s.funding, s.output, s.spender, s.input])

-- | The 41 bytes of the line of a record in the file of ids.
txidLine :: Record -> ByteString
txidLine record = encode record.txid <> numberBytes record.number <> numberBytes record.firstOutput <> BS.singleton (if record.kind == WalletTx then 0 else 1)

-- | The points of a write of the store, which a test stops at to play a
-- crash there: a file written or appended to, and on the drive; the
-- commit of the manifest; a file of a commit before deleted; and the
-- points of the seen set.
data StorePoint
  = Wrote !FilePath
  | Committed
  | Dropped !FilePath
  | SeenAt !SeenPoint
  deriving (Eq, Show)

-- | A block that a fold takes from the tip layer: its height, its line,
-- its records, by number, the changes of the address records of its
-- watched keys and the spenders that it sets, as
-- "Haskoin.Indexer.Wallet.Tip" gives them, and the keys of its outputs.
data FoldBlock = FoldBlock
  { height :: !Int,
    entry :: !BlockEntry,
    records :: ![Record],
    changes :: ![Changes],
    spendings :: ![Spending],
    outputKeys :: !ByteString
  }

-- | Appends bytes to a file at an offset, and has them written to the
-- drive.
appendAt :: FilePath -> Int -> ByteString -> IO ()
appendAt path at bytes =
  bracket (openFd path WriteOnly defaultFileFlags) closeFd $ \fd -> do
    unsafeUseAsCStringLen bytes (\(p, n) -> writeAt path fd at (castPtr p) n)
    fileSynchronise fd

-- | Folds blocks into a store: the next blocks after its folded height,
-- in order. The changes of a key that is unknown ('Set') lose the
-- outputs that its record does not have; any other key whose changes do
-- not fit its record is a defect. The journal keeps the entries of the
-- blocks above a height, and of the new ones. See the head of
-- "Haskoin.Indexer.Wallet.Index" for what must be durable before.
--
-- The writes, each followed by its point: the lines of @blocks.dat@, the
-- records and their table (appended past the counts of the manifest);
-- the new files of ids, spenders, addresses and journal; the run of the
-- seen set of the keys of the outputs of the blocks; the manifest, which
-- commits all of it; then the files of the commit before are deleted.
foldBlocks :: Store -> Set AddressKey -> Int -> [FoldBlock] -> (StorePoint -> IO ()) -> IO (Either String Store)
foldBlocks store unknown journalAbove given hook
  | null given = pure (Right store)
  | [b.height | b <- given] /= [storeHeight store + 1 .. storeHeight store + length given] = pure (Left "a fold of blocks that do not follow the folded height")
  | otherwise =
      trimmedFor store unknown given >>= \case
        Left why -> pure (Left why)
        Right blocks -> foldTrimmed store journalAbove blocks hook

-- | The blocks of a fold, with the spends of each unknown key cut to the
-- outputs that its record holds, or that the fold pays it: an unknown key
-- was paid before it entered the window, and its record lacks those
-- outputs. The journal then undoes exactly what the fold did. A key left
-- with no change loses its entry: an unknown key that has no record, and
-- whose outputs from before it entered are all that a block spends, gets
-- no record (an address record holds one transaction at least).
trimmedFor :: Store -> Set AddressKey -> [FoldBlock] -> IO (Either String [FoldBlock])
trimmedFor store unknown blocks = do
  let keys = Set.toList (Set.intersection unknown (Set.fromList [c.key | b <- blocks, c <- b.changes, not (null c.spent)]))
  found <- mapM (\key -> fmap (\record -> (key, maybe [] (\a -> VU.toList a.unspent) record)) <$> addressOf store key) keys
  pure $ do
    held <- Map.fromList <$> sequence found
    let funded = Map.fromListWith (<>) [(c.key, c.funded) | b <- blocks, c <- b.changes]
        points key = Set.fromList [(o.tx, o.position) | o <- Map.findWithDefault [] key held <> Map.findWithDefault [] key funded]
        trim c
          | Map.member c.key held = Changes {key = c.key, funded = c.funded, spent = [s | s@(o, _) <- c.spent, Set.member (o.tx, o.position) (points c.key)]}
          | otherwise = c
        changed c = not (null c.funded && null c.spent)
    pure [FoldBlock {height = b.height, entry = b.entry, records = b.records, changes = filter changed (map trim b.changes), spendings = b.spendings, outputKeys = b.outputKeys} | b <- blocks]

-- | 'foldBlocks' after 'trimmedFor'.
foldTrimmed :: Store -> Int -> [FoldBlock] -> (StorePoint -> IO ()) -> IO (Either String Store)
foldTrimmed store journalAbove blocks hook = do
      let m = store.manifest
          commit = m.commit + 1
      -- The lines of blocks.dat
      case mapM (\b -> encodeEntry b.entry) blocks of
        Left why -> pure (Left why)
        Right lines' -> do
          appendAt (store.folder </> "blocks.dat") (m.blocks * Blocks.entrySize) (BS.concat lines')
          hook (Wrote "blocks.dat")
          -- The records and their table, block by block, for the journal
          let step (recordsEnd, keysEnd, seam, out) b = do
                let bytes = BS.concat (map Record.encodeRecord b.records)
                (entries, seam') <- partKeys 4 Record.recordSizeAt seam bytes
                pure (recordsEnd + BS.length bytes, keysEnd + BS.length entries, seam', out <> [(b, bytes, entries, (recordsEnd, keysEnd, seam.lastBlock))])
          case foldlM' step (m.recordsEnd, m.keysEnd, Seam {recordsEnd = m.recordsEnd, lastBlock = m.lastBlock}, []) blocks of
            Left why -> pure (Left why)
            Right (recordsEnd, keysEnd, seam, placed) -> do
              appendAt (store.folder </> "records.dat") m.recordsEnd (BS.concat [bytes | (_, bytes, _, _) <- placed])
              appendAt (store.folder </> "records-keys.dat") m.keysEnd (BS.concat [entries | (_, _, entries, _) <- placed])
              hook (Wrote "records.dat")
              oldTxids <- store.txids.file.range 0 (m.txidsCount * txidSize)
              let txids = mergeFixed txidSize oldTxids (BS.concat (sort [txidLine r | b <- blocks, r <- b.records]))
              writeDurably (store.folder </> numberedName "txids" commit) txids
              hook (Wrote (numberedName "txids" commit))
              oldSpenders <- store.spenders.file.range 0 (m.spendersCount * spendingSize)
              let spenders = mergeFixed spendingSize oldSpenders (BS.concat (map spendingBytes (sort [s | b <- blocks, s <- b.spendings])))
              writeDurably (store.folder </> numberedName "spenders" commit) spenders
              hook (Wrote (numberedName "spenders" commit))
              oldAddresses <- store.addresses.file.range 0 m.addressesBytes
              let first = minimum [b.entry.firstTx | b <- blocks]
                  merged = Map.toAscList (Map.fromListWith (\new old -> Changes {key = old.key, funded = old.funded <> new.funded, spent = old.spent <> new.spent}) [(c.key, c) | b <- blocks, c <- b.changes])
                  edit (key, changes) = Right Edit {key = keyBytes key, make = \old -> folded first changes =<< traverse (fmap fst . Address.decodeRecord Base) old}
              case editPart addressKeySize Address.recordSizeAt (const 0) oldAddresses (map edit merged) of
                Left why -> pure (Left why)
                Right addresses -> do
                  writeDurably (store.folder </> numberedName "addresses" commit) addresses
                  hook (Wrote (numberedName "addresses" commit))
                  let entries = [JournalEntry {height = b.height, recordsEnd = re, keysEnd = ke, lastBlock = lb, changes = b.changes} | (b, _, _, (re, ke, lb)) <- placed]
                      journal = filter (\e -> e.height > journalAbove) store.journal <> filter (\e -> e.height > journalAbove) entries
                      journalBytes = encodeJournal journal
                  writeDurably (store.folder </> numberedName "journal" commit) journalBytes
                  hook (Wrote (numberedName "journal" commit))
                  fresh <- notFrozen store.folder blocks
                  folded' <- writeFold store.seen (piecesOf [b.outputKeys | b <- fresh]) (hook . SeenAt)
                  case folded' of
                    Left why -> pure (Left why)
                    Right change -> do
                      let m' =
                            m
                              { commit,
                                blocks = m.blocks + length blocks,
                                recordsEnd,
                                keysEnd,
                                lastBlock = seam.lastBlock,
                                txidsFile = commit,
                                txidsCount = BS.length txids `div` txidSize,
                                spendersFile = commit,
                                spendersCount = BS.length spenders `div` spendingSize,
                                addressesFile = commit,
                                addressesBytes = BS.length addresses,
                                journalFile = commit,
                                journalBytes = BS.length journalBytes,
                                seen = change.state
                              } ::
                              StoreManifest
                      commitManifest store m' hook
                      seen <- applyChange store.seen change (hook . SeenAt)
                      dropPassedFrozen store.folder m'.blocks
                      -- concat makes an array of the exact size; ++ with a
                      -- list fuses into one grown by doubling
                      Right <$> reopened store m' seen (VU.concat [store.firstTxs, VU.fromList [b.entry.firstTx | b <- blocks]]) (Just (last blocks).entry) store.generation.undos
  where
    keyBytes (AddressKey short) = SBS.fromShort short

-- | The blocks of a fold whose keys the seen set does not hold already:
-- each that differs from the frozen line at its height, or that has no
-- frozen line there (see the head of the module).
notFrozen :: FilePath -> [FoldBlock] -> IO [FoldBlock]
notFrozen folder blocks = do
  frozen <- readFrozen folder [b.height | b <- blocks]
  pure [b | b <- blocks, Map.lookup b.height frozen /= Just b.entry.header]

-- | The headers of the frozen lines at some heights, those that the file
-- has. Only the lines from the lowest height to the highest are read: the
-- file holds a line for each block of the chain before, and a fold reads
-- a few of them.
readFrozen :: FilePath -> [Int] -> IO (Map Int BlockHeader)
readFrozen folder heights = do
  let path = folder </> frozenName
      low = max 0 (minimum heights)
      high = maximum heights
  there <- doesFileExist path
  if null heights || high < 0 || not there
    then pure Map.empty
    else do
      bytes <- withBinaryFile path ReadMode $ \handle -> do
        hSeek handle AbsoluteSeek (fromIntegral (low * Blocks.entrySize))
        BS.hGet handle ((high - low + 1) * Blocks.entrySize)
      let lineAt h = BS.take Blocks.entrySize (BS.drop ((h - low) * Blocks.entrySize) bytes)
      pure (Map.fromList [(h, line.header) | h <- heights, h >= low, BS.length (lineAt h) == Blocks.entrySize, Right line <- [decodeEntry (lineAt h)]])

-- | Deletes the frozen lines once a store holds a block at the height of
-- each, given the count of its blocks: no later fold has a frozen line.
dropPassedFrozen :: FilePath -> Int -> IO ()
dropPassedFrozen folder blocks = do
  let path = folder </> frozenName
  there <- doesFileExist path
  when there $ do
    size <- fromIntegral . fileSize <$> getFileStatus path
    when (blocks * Blocks.entrySize >= size) (removeIfThere path)

-- | A left fold that stops at the first refusal.
foldlM' :: (b -> a -> Either String b) -> b -> [a] -> Either String b
foldlM' f = go
  where
    go acc [] = Right acc
    go acc (x : xs) = f acc x >>= \acc' -> go acc' xs

-- | The bytes of the record of an address after a fold, from its record
-- before. Refused: a spend of an output that the record does not have.
folded :: Word32 -> Changes -> Maybe AddressData -> Either String ByteString
folded first changes before
  | not (VU.null after.spent) = Left "a fold spends an output of a watched address that its record does not have"
  | otherwise = Address.encodeRecord Base AddressData {key = after.key, received = after.received, history = after.history, unspent = after.unspent, spent = VU.empty}
  where
    after = changedData first before changes

-- | Writes a manifest that commits, then deletes the files of the
-- commit before that the new one does not name.
commitManifest :: Store -> StoreManifest -> (StorePoint -> IO ()) -> IO ()
commitManifest store m' hook = do
  writeDurably (storeManifestPath store.folder) (encodeStoreManifest m')
  hook Committed
  forM_ [name | name <- storeFiles store.manifest, name `notElem` storeFiles m'] $ \name ->
    removeIfThere (store.folder </> name) >> hook (Dropped name)

-- | The store after a commit, with the first numbers of its blocks, its
-- last line and the count of its undos: the new sorted files opened, a
-- new generation. Those of the commit before stay open if a reader was
-- shown them ('retireOlder' closes them), and close now if not. Throws
-- when the files do not read back as the commit wrote them (see the
-- refusals in the head of the module).
reopened :: Store -> StoreManifest -> Writer -> VU.Vector Word32 -> Maybe BlockEntry -> Int -> IO Store
reopened store m' seen firstTxs lastEntry undos = do
  shown <- readTVarIO store.generation.shown
  unless shown (closeGeneration store store.generation)
  keysBytes <- BS.readFile (store.folder </> "records-keys.dat")
  built <- buildStore store.folder m' firstTxs lastEntry store.blocksFd store.recordsFd (BS.take m'.keysEnd keysBytes) seen store.generations (store.generation.number + 1) undos
  either (\why -> ioError (userError ("the wallet store does not read back what it committed: " <> why))) pure built

-- | Undoes the last folded block of a store with its journal: its
-- records, ids and spenders leave the files, each address record that it
-- changed gets its value before it back, and its line of @blocks.dat@
-- goes, all committed as a fold. The seen set keeps its keys. Refused
-- when the journal has no entry for the block. The ids of its records
-- must be in the left ids before (see "Haskoin.Indexer.Wallet.Index").
--
-- The writes: the new files of ids, spenders, addresses and journal, the
-- manifest, then the deletion of the files of the commit before. The
-- lines of @blocks.dat@ and of the file of records past the counts of the
-- manifest stay, for the readers of the store before (see the readers in
-- the head of the module).
undoLastBlock :: Store -> (StorePoint -> IO ()) -> IO (Either String Store)
undoLastBlock store hook = case (reverse store.journal, store.lastEntry) of
  (entry : _, Just line) | entry.height == storeHeight store -> do
    let m = store.manifest
        commit = m.commit + 1
        first = line.firstTx
        keepLines size bytes test = BS.concat [one | n <- [0 .. BS.length bytes `div` size - 1], let one = BS.take size (BS.drop (n * size) bytes), test one]
    oldTxids <- store.txids.file.range 0 (m.txidsCount * txidSize)
    let txids = keepLines txidSize oldTxids (\one -> bigEndian (BS.take 4 (BS.drop 32 one)) < first)
    writeDurably (store.folder </> numberedName "txids" commit) txids
    hook (Wrote (numberedName "txids" commit))
    oldSpenders <- store.spenders.file.range 0 (m.spendersCount * spendingSize)
    let spenders = keepLines spendingSize oldSpenders (\one -> (spendingAt one).spender < first)
    writeDurably (store.folder </> numberedName "spenders" commit) spenders
    hook (Wrote (numberedName "spenders" commit))
    oldAddresses <- store.addresses.file.range 0 m.addressesBytes
    let edit changes = Right Edit {key = case changes.key of AddressKey short -> SBS.fromShort short, make = maybe (Left "an undo changes an address that has no record") (undone changes)}
        undone changes old = do
          (after, _) <- Address.decodeRecord Base old
          maybe (Right BS.empty) (Address.encodeRecord Base) (undoChanges first after changes)
    case editPart addressKeySize Address.recordSizeAt (const 0) oldAddresses (map edit (sortOn (\c -> c.key) entry.changes)) of
      Left why -> pure (Left why)
      Right addresses -> do
        writeDurably (store.folder </> numberedName "addresses" commit) addresses
        hook (Wrote (numberedName "addresses" commit))
        let journalBytes = encodeJournal (init store.journal)
        writeDurably (store.folder </> numberedName "journal" commit) journalBytes
        hook (Wrote (numberedName "journal" commit))
        let m' =
              m
                { commit,
                  blocks = m.blocks - 1,
                  recordsEnd = entry.recordsEnd,
                  keysEnd = entry.keysEnd,
                  lastBlock = entry.lastBlock,
                  txidsFile = commit,
                  txidsCount = BS.length txids `div` txidSize,
                  spendersFile = commit,
                  spendersCount = BS.length spenders `div` spendingSize,
                  addressesFile = commit,
                  addressesBytes = BS.length addresses,
                  journalFile = commit,
                  journalBytes = BS.length journalBytes
                } ::
                StoreManifest
        -- Read before the commit, which a refusal must not follow
        lastEntry <- if m'.blocks == 0 then pure (Right Nothing) else fmap Just <$> entryAt store {manifest = m'} (m'.blocks - 1)
        case lastEntry of
          Left why -> pure (Left why)
          Right line' -> do
            writeDurably (storeManifestPath store.folder) (encodeStoreManifest m')
            hook Committed
            forM_ [name | name <- storeFiles m, name `notElem` storeFiles m'] $ \name -> removeIfThere (store.folder </> name) >> hook (Dropped name)
            Right <$> reopened store m' store.seen (VU.take m'.blocks store.firstTxs) line' (store.generation.undos + 1)
  _ -> pure (Left "the journal of the wallet store has no entry for its last folded block")

-- | Runs the next step of a merge of the seen set of a store that is
-- due, and commits it: 'Nothing' when none is due. The store after it is
-- a new generation, whose snapshot holds the merged runs: the runs that
-- the merge deletes stay open for the readers of the store before. The
-- step written ('writeSeenStep') and its commit ('commitSeenStep') in
-- one call, in the thread of the caller.
mergeSeen :: Store -> (StorePoint -> IO ()) -> IO (Either String (Maybe Store))
mergeSeen store hook =
  writeSeenStep store >>= \case
    Left why -> pure (Left why)
    Right Nothing -> pure (Right Nothing)
    Right (Just written) -> Right . Just <$> commitSeenStep store written hook

-- | A step of a merge of the seen set, written and not committed: its
-- change, and the folder and the number of the commit of the store that
-- it was planned on, which 'commitSeenStep' checks.
data WrittenStep = WrittenStep
  { folder :: !FilePath,
    commit :: !Int,
    change :: !Change
  }

-- | Writes the next step of a merge of the seen set of a store that is
-- due, and does not commit it: 'Nothing' when none is due. Refused (its
-- inputs do not read as the state says) or thrown (a full drive, a read
-- that fails), it leaves no file. Safe in any thread: it reads only files
-- that the store's state names, and writes one file under a name that no
-- state names, as long as no change of the seen set is committed until
-- it returns. So it tells no point: the commit tells the point of its
-- file.
writeSeenStep :: Store -> IO (Either String (Maybe WrittenStep))
writeSeenStep store = fmap (fmap (WrittenStep store.folder store.manifest.commit)) <$> writeStep store.seen (\_ -> pure ())

-- | Commits a written step on the current store, which must be the store
-- that it was planned on, or one that holds the same commit: the file of
-- the step and its point, the manifest of the generation by one rename,
-- the deletion of the files that the new state dropped, then the new
-- store. The manifest is that of the current store with the state of the
-- step, never that of a store from before.
--
-- Before it commits, it checks that no commit came since the plan (the
-- same folder and the same number of commit), and that each file of the
-- step is on the drive with its size. A check that fails is a defect of
-- the caller: it throws, commits nothing, and deletes nothing. The file
-- of the step may then hold the run of a later fold under the same name,
-- which a deletion would lose; a file that no state names goes at the
-- next start ("Haskoin.Indexer.Wallet.Seen.Writer").
commitSeenStep :: Store -> WrittenStep -> (StorePoint -> IO ()) -> IO Store
commitSeenStep store written hook = do
  stepRefusal store written >>= mapM_ (\why -> ioError (userError ("a step of a merge of the seen set cannot be committed: " <> why)))
  mapM_ (hook . SeenAt . FileWritten . fst) written.change.added
  let m' = (store.manifest {commit = store.manifest.commit + 1, seen = written.change.state} :: StoreManifest)
  writeDurably (storeManifestPath store.folder) (encodeStoreManifest m')
  hook Committed
  seen <- applyChange store.seen written.change (hook . SeenAt)
  -- A new generation, whose snapshot holds the merged runs
  reopened store m' seen store.firstTxs store.lastEntry store.generation.undos

-- | Why a written step cannot be committed on a store, if it cannot: the
-- checks of 'commitSeenStep'.
stepRefusal :: Store -> WrittenStep -> IO (Maybe String)
stepRefusal store written
  | written.folder /= store.folder = pure (Just ("it was written in " <> written.folder <> ", and the store is in " <> store.folder))
  | written.commit /= store.manifest.commit = pure (Just ("it was planned at commit " <> show written.commit <> ", and the store is at commit " <> show store.manifest.commit))
  | otherwise = listToMaybe . catMaybes <$> mapM wrongSize files
  where
    state = written.change.state
    files = [file | run <- state.runs, file <- run.files, file.name `elem` map fst written.change.added]
    wrongSize file = do
      let path = store.folder </> fileNameText file.name
      there <- doesFileExist path
      size <- if there then Just . fromIntegral . fileSize <$> getFileStatus path else pure Nothing
      pure $
        if size == Just (fileBytes state.width file)
          then Nothing
          else Just (path <> " is not on the drive with its " <> show (fileBytes state.width file) <> " bytes")

-- | Whether a step of a merge of the seen set of a store is due.
seenMergeDue :: Store -> Bool
seenMergeDue store = stepDue store.seen

-- | The pile of the seen set of a store
-- ('Haskoin.Indexer.Wallet.Seen.State.pileOf').
seenPile :: Store -> Int
seenPile store = pileOf (writerState store.seen)
