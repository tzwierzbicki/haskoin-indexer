{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Kernel.ScanRecords
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The scan with records of the scanner kernel in C,
-- @haskoin_indexer_scan_records@: step 2 of the first build. It reads the
-- blocks of a block file with their undo records, and fills arrays with
-- the records that the index is built from
-- ("Haskoin.Indexer.Scan.BuildRecord").
--
-- == The problem
--
-- The chain has 11 billion of these records. Nothing may be done for
-- each of them in Haskell: not a value, not a call. And the first build
-- must run in 8 GB of memory, on a machine that scans several files at
-- once, so the records of a whole file cannot wait in memory: a block
-- file of 134 MB gives up to 100 MB of them.
--
-- == The design
--
-- 'withRecordScans' gives the kernel a whole block file, its undo file
-- and the blocks to scan, with seven arrays of a fixed room. One call of
-- the kernel scans as many blocks as the arrays hold. The result is a
-- t'Batch': the arrays, and the totals of each block. The caller takes
-- the records out, by writing the arrays as they are or by giving them to
-- another call, and the next call fills the arrays again from the next
-- block. So the memory of a scan is the two files and the arrays, however
-- many records the file gives, and Haskell works for each batch and for
-- each block, never for a record.
--
-- The kernel wants, before it scans a block, the room for the most
-- records that a block of that size can have ('roomFor'). So no block is
-- scanned twice, and the arrays need the room of the largest block only.
-- This binding gives them at least that.
--
-- A block that the kernel refuses leaves no record, and has a
-- t'ScanError' in the place of its totals. The kernel also compares the
-- merkle root of the ids with the one of the header, which the scan of
-- the ids leaves to its caller, because the records of a block must not
-- reach the caller before its ids are proven. The C header says all that
-- the kernel checks.
--
-- == Which scripts have an address
--
-- The kernel tells by the bytes of a script whether it has an address,
-- and the networks do not have the same kinds of address: an
-- t'AddressKinds' says which. The kernel must answer as haskoin-core does:
-- 'Haskoin.Indexer.Scan.AddressKey.addressKey' is the definition, and a
-- test compares the two on scripts of every kind. On Bitcoin Cash, the
-- script field of an output that holds tokens starts with a token
-- prefix: the kernel reads the prefix, gives the field the key of the
-- script after it, and marks the amount of its funding record
-- ("Haskoin.Indexer.Scan.Tokens").
--
-- == The foreign calls
--
-- The scan is a @safe@ call, for the reasons that
-- "Haskoin.Indexer.Kernel.Scan" gives, and every pointer that it gets is
-- to memory that the collector does not move: the bytes of a strict
-- 'ByteString' and memory of the C heap. The two small calls, for the
-- room of a block and for one address key, are @unsafe@: they take less
-- than a microsecond, and no collection can run during an @unsafe@ call.
module Haskoin.Indexer.Kernel.ScanRecords
  ( -- * Which scripts have an address
    AddressKinds (..),
    addressKinds,
    addressKey,
    outputKey,

    -- * The blocks to scan
    BlockJob (..),
    UndoPlace (..),

    -- * One block
    scanBlockRecords,

    -- * The blocks of a file
    withRecordScans,
    Batch (..),
    batchBlocks,
    copyRecords,
    Capacity (..),
    noCapacity,
    roomFor,
    capacityBytes,
  )
where

import Control.Exception (bracket, evaluate)
import Data.Bits ((.|.))
import Data.ByteString (ByteString)
import Data.ByteString.Short qualified as SBS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.List (mapAccumL)
import Data.Maybe (isJust)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.ForeignPtr (newForeignPtr_)
import Foreign.Marshal.Alloc (allocaBytes, free)
import Foreign.Marshal.Array (advancePtr, allocaArray, mallocArray, newArray, peekArray, pokeArray)
import Foreign.Ptr (Ptr, WordPtr, castPtr, plusPtr, ptrToWordPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Crypto.Hash (Hash256)
import Haskoin.Indexer.Kernel.Scan (BlockPlace (..), KernelBlock (..), KernelPlace (..), Refusal (..), ScanError (..), kernelPlace, scanError)
import Haskoin.Indexer.Networks (hasTokens)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Scan.BuildRecord
import Haskoin.Indexer.Scan.Record (pokeHash)
import Haskoin.Network.Data (Network)
import System.IO.Unsafe (unsafePerformIO)

-- | The kinds of script that have an address on a network, besides a key
-- hash and a script hash, which every network has: @enum
-- haskoin_indexer_scan_address_kinds@ of the C header. The bits are for
-- a binding that gives them to C code, such as the walk of a block of
-- wallet mode ("Haskoin.Indexer.Wallet.Rest.Block"); 'addressKinds'
-- makes the kinds of a network.
newtype AddressKinds = AddressKinds Word32
  deriving (Eq, Show)

-- | The kinds of address of a network, as haskoin-core decides them: a
-- witness program has an address on a network with a Bech32 prefix, and
-- a script hash of 256 bits and a script field with tokens on a network
-- with a CashAddr prefix ('hasTokens').
addressKinds :: Network n -> AddressKinds
addressKinds network = AddressKinds (kind 1 (isJust network.bech32Prefix) .|. kind 2 (isJust network.cashAddrPrefix) .|. kind 4 (hasTokens network))
  where
    kind bit on = if on then bit else 0

-- | The address key of an output script, as the kernel computes it for
-- each output that it scans: the first 12 bytes of the SHA-256 of the
-- script of its address, or 'Nothing' for a script that has no address.
--
-- It is here for the tests, which compare it with
-- 'Haskoin.Indexer.Scan.AddressKey.addressKey', and for a caller that
-- has many scripts. One call of the kernel for one script is not what a
-- kernel is for.
addressKey :: AddressKinds -> ByteString -> Maybe AddressKey
addressKey kinds = fmap fst . outputKey kinds

-- | The address key of an output script, as 'addressKey' gives it, and
-- whether the script holds tokens: its key is then the key of the script
-- after the token prefix, and the record of the output carries the mark
-- of "Haskoin.Indexer.Scan.Tokens".
outputKey :: AddressKinds -> ByteString -> Maybe (AddressKey, Bool)
outputKey (AddressKinds kinds) script = unsafePerformIO $
  unsafeUseAsCStringLen script $ \(bytes, size) ->
    allocaBytes addressKeySize $ \key -> do
      found <- c_addressKey (castPtr bytes) (fromIntegral size) kinds key
      if found /= 0
        then Just . (,found == 2) . AddressKey <$> SBS.packCStringLen (castPtr key, addressKeySize)
        else pure Nothing

-- | A block to scan with its undo record. All of it comes from the map of
-- the chain: 'Haskoin.Indexer.Scan.Plan.blockJob' makes one.
data BlockJob = BlockJob
  { -- | where the block is in the bytes of the block file, and the count
    -- of its transactions
    block :: !BlockPlace,
    -- | Where its undo data is in the bytes of the undo file. 'Nothing'
    -- for a block with no undo record, which the first block of a chain
    -- is: it must have a coinbase only.
    undo :: !(Maybe UndoPlace),
    -- | the height of the block: no output that it spends can be higher
    height :: !BlockHeight,
    -- | The number of the first transaction of the block: the count of
    -- the transactions of the chain before it.
    firstTx :: !Int,
    -- | the hash of the block before, which the checksum of the undo
    -- record covers
    previous :: !BlockHash,
    -- | the merkle root of the header of the block, which the ids of the
    -- block must have
    merkleRoot :: !Hash256
  }
  deriving (Eq, Show)

-- | Where the undo data of a block is in the bytes that are given with
-- it. Its checksum of 32 bytes follows it, and is not counted.
data UndoPlace = UndoPlace
  { offset :: !Int,
    size :: !Int
  }
  deriving (Eq, Show)

-- | The scan of one block with its undo record. The bytes are those that
-- the places of the job are in: a whole file, or the block and the undo
-- record alone.
--
-- For a test, a request or a block of the tip. The arrays of the result
-- are copies, which the result owns.
scanBlockRecords :: AddressKinds -> Int -> BlockJob -> ByteString -> ByteString -> Either ScanError BlockRecords
scanBlockRecords kinds groupSize job blockBytes undoBytes = unsafePerformIO $ do
  scans <- withRecordScans kinds groupSize noCapacity blockBytes undoBytes [job] (traverse (traverse copyRecords) . batchBlocks)
  case concat scans of
    scan : _ -> pure scan
    -- Never: one job gives one result
    [] -> pure (Left (ScanError OutsideBuffer 0))

-- | The records of a block in memory of their own, which stays valid
-- after the batch that they were in: for a caller that keeps the records
-- of a block of 'batchBlocks' past the action of 'withRecordScans'. The
-- copy is made when the action runs, while the arrays hold the records.
copyRecords :: BlockRecords -> IO BlockRecords
copyRecords records = do
  txPlaces <- copy records.txPlaces
  txIds <- copy records.txIds
  wholeIds <- copy records.wholeIds
  spends <- copy records.spends
  fundings <- copy records.fundings
  histories <- copy records.histories
  undoGroups <- copy records.undoGroups
  pure BlockRecords {totals = records.totals, txPlaces, txIds, wholeIds, spends, fundings, histories, undoGroups}
  where
    copy :: (Storable a) => VS.Vector a -> IO (VS.Vector a)
    copy array = VS.thaw array >>= VS.unsafeFreeze

-- | Scans blocks of one block file with their undo records, and gives the
-- records to an action, one t'Batch' after the other: the blocks of each
-- call of the kernel, in the order of the jobs. The results of the action
-- are in the same order.
--
-- The two strings of bytes are the block file and the undo file with the
-- same number, unmasked, as far as the places of the jobs reach. The
-- undo entries of each block are cut into groups of the size that is
-- given, as "Haskoin.Indexer.Files.UndoGroups" describes them; a size of
-- 0 asks for no group.
--
-- The arrays have at least the capacity that is asked, and at least the
-- room of the largest block ('roomFor'), so every block fits. They are
-- memory of the C heap, which is freed when the scan ends, and each call
-- of the kernel writes over the records of the call before: the action
-- must keep nothing of a batch.
withRecordScans :: AddressKinds -> Int -> Capacity -> ByteString -> ByteString -> [BlockJob] -> (Batch -> IO a) -> IO [a]
withRecordScans (AddressKinds kinds) groupSize asked blockBytes undoBytes jobs action =
  unsafeUseAsCStringLen blockBytes $ \(blockData, blockSize) ->
    unsafeUseAsCStringLen undoBytes $ \(undoData, undoSize) ->
      -- Memory of the C heap, as the call is safe
      bracket (newArray kernelJobs) free $ \jobArray ->
        bracket (mallocArray count) free $ \results ->
          withBuffers capacity $ \buffers ->
            let batchesFrom from
                  | from >= count = pure []
                  | otherwise = do
                      (done, counts) <- callKernel buffers $ \records ->
                        c_scanRecords (castPtr blockData) (fromIntegral blockSize) (castPtr undoData) (fromIntegral undoSize) (jobArray `advancePtr` from) (fromIntegral (count - from)) kinds (fromIntegral (max 0 groupSize)) records (results `advancePtr` from)
                      -- A call that does no job could not fit its first
                      -- block, and gave it a refusal: the scan takes it
                      -- as done, and goes on. This never happens, as
                      -- the arrays have the room of the largest block.
                      let taken = max 1 done
                      blocks <- peekArray taken (results `advancePtr` from)
                      batch <- batchOf buffers groupSize counts blocks
                      (:) <$> action batch <*> batchesFrom (from + taken)
             in batchesFrom 0
  where
    kernelJobs = map kernelJob jobs
    count = length kernelJobs
    capacity = asked `atLeast` roomFor (maximum (0 : [fromIntegral job.place.size | job <- kernelJobs]))

-- | The records of the blocks that one call of the kernel scanned.
--
-- Each array holds the records of the blocks of the batch that were not
-- refused, one block after the other, in the order of 'blocks'. The
-- arrays are the memory that the kernel writes to: they are valid until
-- the action that was given the batch ends. Write them out, or give them
-- to another call, as whole arrays ('Data.Vector.Storable.unsafeWith').
-- Reading a record builds a value.
data Batch = Batch
  { -- | the totals of each block of the batch, or why it was refused
    blocks :: ![Either ScanError BlockResult],
    txPlaces :: !(VS.Vector TxPlace),
    txIds :: !(VS.Vector IdPrefix),
    wholeIds :: !(VS.Vector WholeId),
    spends :: !(VS.Vector SpendRecord),
    fundings :: !(VS.Vector FundingRecord),
    histories :: !(VS.Vector HistoryRecord),
    undoGroups :: !(VS.Vector UndoGroup),
    -- | the count of undo entries of a group, which tells how many groups
    -- each block has ('groupCount')
    groupSize :: !Int
  }

-- | The blocks of a batch, each with its part of the arrays, which is
-- valid as long as the batch is. For a test, and for a caller that needs
-- the records of one block.
batchBlocks :: Batch -> [Either ScanError BlockRecords]
batchBlocks batch = snd (mapAccumL block noCapacity batch.blocks)
  where
    -- The counts of the records of the blocks before, then the block
    block before = \case
      Left refusal -> (before, Left refusal)
      Right totals ->
        let groups = groupCount batch.groupSize totals.txCount
         in ( Capacity (before.txs + totals.txCount) (before.spends + totals.spendCount) (before.fundings + totals.fundingCount) (before.histories + totals.historyCount) (before.groups + groups),
              Right
                BlockRecords
                  { totals,
                    txPlaces = VS.slice before.txs totals.txCount batch.txPlaces,
                    txIds = VS.slice before.txs totals.txCount batch.txIds,
                    wholeIds = VS.slice before.txs totals.txCount batch.wholeIds,
                    spends = VS.slice before.spends totals.spendCount batch.spends,
                    fundings = VS.slice before.fundings totals.fundingCount batch.fundings,
                    histories = VS.slice before.histories totals.historyCount batch.histories,
                    undoGroups = VS.slice before.groups groups batch.undoGroups
                  }
            )

-- | A count of records for each array of a scan: the room of the arrays,
-- or the records that they hold. @struct haskoin_indexer_scan_counts@.
data Capacity = Capacity
  { -- | the places of the transactions, the starts of their ids and
    -- their whole ids
    txs :: !Int,
    spends :: !Int,
    fundings :: !Int,
    histories :: !Int,
    -- | the groups of undo entries
    groups :: !Int
  }
  deriving (Eq, Show)

-- | No room: arrays that 'withRecordScans' makes as large as the room of
-- the largest block.
noCapacity :: Capacity
noCapacity = Capacity 0 0 0 0 0

-- | The larger count of each array.
atLeast :: Capacity -> Capacity -> Capacity
atLeast a b = Capacity (max a.txs b.txs) (max a.spends b.spends) (max a.fundings b.fundings) (max a.histories b.histories) (max a.groups b.groups)

-- | The most records of each kind that a block of this size in bytes can
-- have, which is the room that the kernel wants before it scans such a
-- block: @haskoin_indexer_scan_room@. A transaction takes 60 bytes or
-- more, an input 41, and an output that has an address 13. A group of
-- undo entries has the entry of a transaction at least.
roomFor :: Int -> Capacity
roomFor blockSize = unsafePerformIO $
  allocaArray 5 $ \room -> do
    c_room (fromIntegral (max 0 (min blockSize (fromIntegral (maxBound :: Word32))))) room
    [txs, spends, fundings, histories, groups] <- map fromIntegral <$> peekArray 5 room
    pure Capacity {txs, spends, fundings, histories, groups}

-- | The memory, in bytes, of arrays with this capacity: 48 bytes for a
-- transaction, 22 for a spend record, 28 for a funding record, 16 for a
-- history record and 8 for a group of undo entries.
capacityBytes :: Capacity -> Int
capacityBytes capacity =
  (sizeOf (undefined :: TxPlace) + sizeOf (undefined :: IdPrefix) + sizeOf (undefined :: WholeId)) * capacity.txs
    + sizeOf (undefined :: SpendRecord) * capacity.spends
    + sizeOf (undefined :: FundingRecord) * capacity.fundings
    + sizeOf (undefined :: HistoryRecord) * capacity.histories
    + sizeOf (undefined :: UndoGroup) * capacity.groups

-- | The arrays of a scan, in memory of the C heap.
data Buffers = Buffers
  { txPlaces :: !(Ptr TxPlace),
    txIds :: !(Ptr IdPrefix),
    wholeIds :: !(Ptr WholeId),
    spends :: !(Ptr SpendRecord),
    fundings :: !(Ptr FundingRecord),
    histories :: !(Ptr HistoryRecord),
    undoGroups :: !(Ptr UndoGroup),
    capacity :: !Capacity
  }

-- | Runs an action with arrays of this capacity, and frees them.
withBuffers :: Capacity -> (Buffers -> IO a) -> IO a
withBuffers capacity action =
  array capacity.txs $ \txPlaces ->
    array capacity.txs $ \txIds ->
      array capacity.txs $ \wholeIds ->
        array capacity.spends $ \spends ->
          array capacity.fundings $ \fundings ->
            array capacity.histories $ \histories ->
              array capacity.groups $ \undoGroups ->
                action Buffers {txPlaces, txIds, wholeIds, spends, fundings, histories, undoGroups, capacity}
  where
    array :: (Storable a) => Int -> (Ptr a -> IO b) -> IO b
    array size = bracket (mallocArray size) free

-- | One call of the kernel with these arrays: the count of the jobs that
-- the call did, and the records that it wrote to each array.
--
-- The kernel takes the arrays as @struct haskoin_indexer_scan_records@,
-- 17 numbers of the size of a pointer: the seven arrays, their five
-- capacities, and the five counts, which the call writes. The C compiler
-- checks that layout.
callKernel :: Buffers -> (Ptr KernelRecords -> IO CSize) -> IO (Int, Capacity)
callKernel buffers call =
  allocaArray 17 $ \fields -> do
    pokeArray fields $
      [ptrToWordPtr (castPtr buffers.txPlaces), ptrToWordPtr (castPtr buffers.txIds), ptrToWordPtr (castPtr buffers.wholeIds), ptrToWordPtr (castPtr buffers.spends), ptrToWordPtr (castPtr buffers.fundings), ptrToWordPtr (castPtr buffers.histories), ptrToWordPtr (castPtr buffers.undoGroups)]
        <> map fromIntegral [buffers.capacity.txs, buffers.capacity.spends, buffers.capacity.fundings, buffers.capacity.histories, buffers.capacity.groups]
        <> [0, 0, 0, 0, 0 :: WordPtr]
    done <- call (castPtr fields)
    [txs, spends, fundings, histories, groups] <- map fromIntegral <$> peekArray 5 (fields `advancePtr` 12)
    pure (fromIntegral done, Capacity {txs, spends, fundings, histories, groups})

-- | @struct haskoin_indexer_scan_records@, which only 'callKernel' fills.
data KernelRecords

-- | The batch of a call: the records that the call wrote to the arrays,
-- read where they are, and the result of each block that it did.
batchOf :: Buffers -> Int -> Capacity -> [KernelBlock] -> IO Batch
batchOf buffers groupSize counts results = do
  txPlaces <- filled buffers.txPlaces counts.txs
  txIds <- filled buffers.txIds counts.txs
  wholeIds <- filled buffers.wholeIds counts.txs
  spends <- filled buffers.spends counts.spends
  fundings <- filled buffers.fundings counts.fundings
  histories <- filled buffers.histories counts.histories
  undoGroups <- filled buffers.undoGroups counts.groups
  -- Evaluated here: a result that waits would keep the hash of its block
  blocks <- mapM (evaluate . blockResult) results
  pure Batch {blocks, txPlaces, txIds, wholeIds, spends, fundings, histories, undoGroups, groupSize}
  where
    -- No finalizer: the scan frees the arrays
    filled :: Ptr a -> Int -> IO (VS.Vector a)
    filled array size = (\memory -> VS.unsafeFromForeignPtr0 memory size) <$> newForeignPtr_ array

-- | The totals of a block from its result in the kernel, or its refusal.
blockResult :: KernelBlock -> Either ScanError BlockResult
blockResult block
  | block.status == 0 =
      Right
        BlockResult
          { amount = block.amount,
            fees = block.fees,
            baseSize = fromIntegral block.baseSize,
            txCount = fromIntegral block.txCount,
            witnessTxCount = fromIntegral block.witnessTxCount,
            inputCount = fromIntegral block.inputCount,
            outputCount = fromIntegral block.outputCount,
            spendCount = fromIntegral block.spendCount,
            fundingCount = fromIntegral block.fundingCount,
            historyCount = fromIntegral block.historyCount,
            minted = block.minted
          }
  | otherwise = Left (scanError block)

-- | @struct haskoin_indexer_scan_job@, 104 bytes.
data KernelJob = KernelJob
  { place :: !KernelPlace,
    undoOffset :: !Word64,
    undoSize :: !Word32,
    hasUndo :: !Word32,
    height :: !Word32,
    firstTx :: !Word32,
    previous :: !BlockHash,
    merkleRoot :: !Hash256
  }

-- | The layout of the C structure, which the C compiler checks against
-- the same numbers. Only this binding makes one, so nothing is read
-- here.
instance Storable KernelJob where
  sizeOf _ = 104
  alignment _ = 8
  peek _ = ioError (userError "a job of the kernel is never read")
  poke p job = do
    poke (castPtr p) job.place
    pokeByteOff p 16 job.undoOffset
    pokeByteOff p 24 job.undoSize
    pokeByteOff p 28 job.hasUndo
    pokeByteOff p 32 job.height
    pokeByteOff p 36 job.firstTx
    pokeHash (p `plusPtr` 40) job.previous
    pokeHash (p `plusPtr` 72) job.merkleRoot

-- | A job as the kernel takes it.
--
-- A number that does not fit the field of the kernel is given as one
-- that the kernel refuses, so that a job is never scanned as another
-- one: a place of the undo data that is negative or too large as a place
-- outside any buffer, and a number of transaction that is negative or
-- above 32 bits as the largest number, which the kernel keeps free.
kernelJob :: BlockJob -> KernelJob
kernelJob job =
  KernelJob
    { place = kernelPlace job.block,
      undoOffset,
      undoSize,
      hasUndo = if isJust job.undo then 1 else 0,
      height = job.height,
      firstTx = if job.firstTx < 0 || job.firstTx > largest then maxBound else fromIntegral job.firstTx,
      previous = job.previous,
      merkleRoot = job.merkleRoot
    }
  where
    largest = fromIntegral (maxBound :: Word32)
    (undoOffset, undoSize) = case job.undo of
      Just undo
        | undo.offset < 0 || undo.size < 0 || undo.size > largest -> (maxBound, 0)
        | otherwise -> (fromIntegral undo.offset, fromIntegral undo.size)
      Nothing -> (0, 0)

-- | @haskoin_indexer_scan_records@: scans the blocks of these jobs with
-- their undo records into the arrays, and gives the count of the jobs
-- that it did.
foreign import ccall safe "haskoin_indexer_scan_records"
  c_scanRecords ::
    Ptr Word8 ->
    CSize ->
    Ptr Word8 ->
    CSize ->
    Ptr KernelJob ->
    CSize ->
    Word32 ->
    Word32 ->
    Ptr KernelRecords ->
    Ptr KernelBlock ->
    IO CSize

-- | @haskoin_indexer_scan_room@: writes the five counts of the room of a
-- block of this size.
foreign import ccall unsafe "haskoin_indexer_scan_room"
  c_room :: Word32 -> Ptr CSize -> IO ()

-- | @haskoin_indexer_scan_address_key@: writes the address key of a
-- script and gives 1, or 2 when the script holds tokens, or gives 0.
foreign import ccall unsafe "haskoin_indexer_scan_address_key"
  c_addressKey :: Ptr Word8 -> CSize -> Word32 -> Ptr Word8 -> IO CInt
