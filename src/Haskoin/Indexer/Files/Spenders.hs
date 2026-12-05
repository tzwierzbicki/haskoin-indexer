{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Files.Spenders
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The file of spenders, @spenders.dat@: for each output of the settled
-- blocks, the input that spends it.
--
-- == The problem
--
-- The wallet reads the spender of an output to find a payment in
-- conflict, and to refuse a sweep of a coin that is spent: the id of the
-- transaction that spends it, and the index of its input. A transaction
-- names the outputs that it spends, and nothing in the chain goes the
-- other way.
--
-- == The format
--
-- A flat array: the record of output number N is the 6 bytes at offset 6
-- × N. The output number is the number of the first output of its block,
-- from the table of blocks, plus the position of the output in the block
-- ('Haskoin.Indexer.Files.Blocks.outputNumber'). So the spenders of all
-- the outputs of a block, or of a transaction, are one range of the file
-- and one read.
--
-- +------+------+----------------------------------------------------+
-- | Byte | Size | Field                                              |
-- +======+======+====================================================+
-- | 0    | 4    | the transaction number of the spender, or          |
-- |      |      | @ffffffff@ for an output that nothing spends       |
-- +------+------+----------------------------------------------------+
-- | 4    | 2    | the index of the input of the spender that spends  |
-- |      |      | the output, or @ffff@ for an output that nothing   |
-- |      |      | spends                                             |
-- +------+------+----------------------------------------------------+
--
-- Each number has its least significant byte first, on every machine, as
-- the numbers of the other flat files.
--
-- The id of the spender comes from the table of ids, @ids.dat@, and its
-- input from the record: an answer reads nothing of the spender itself.
-- Until 2026-12-05 the record held the transaction alone, and an answer
-- read the place of each spender in @txs.dat@, then its bytes in the
-- node's block file, and walked its inputs to the one that spends the
-- output. On mainnet that took 14 µs of the 42 µs of a whole answer of
-- one recent transaction with the files in memory, 26 µs of 59 µs for
-- transactions at random heights, and 79 to 135 µs of 404 to 536 µs with
-- the pages dropped first. The 2 bytes of the input cost 8.1 GB on
-- mainnet.
--
-- Why 2 bytes. The transactions of mainnet up to height 978,084 have
-- 20,000 inputs at most, and none can have more than 24,390: Bitcoin Core
-- refuses a block whose bytes without the witnesses are more than
-- 1,000,000 (@bad-blk-length@), and an input has 41 of them at least. 1
-- byte, with the walk for an input past it, would leave the walk to
-- 6.8% of the spends of mainnet, 244 million inputs of index 255 or
-- more. 4 bytes would cost 16.2 GB, and a file of its own a second read.
-- The first build takes the index from the scanner, which reads it from
-- the bytes of the block that its merkle root proves
-- ("Haskoin.Indexer.Build.Spenders" checks the rest of each spend).
--
-- == The one file that is written in place
--
-- A fold writes the spender of each old output that its blocks spend, at
-- the place of the output. If the indexer stops before the manifest is
-- replaced, such a record names a transaction that is not settled: its
-- number is at or above the count of settled transactions of the
-- manifest. 'decodeSpender' reads such a number as no spender, whatever
-- its input, so the file is right with the old manifest and with the new
-- one. Transaction number @ffffffff@ is never used, since the count that
-- follows it does not fit in 4 bytes.
--
-- For mainnet at height 978,084: 4.04 billion outputs, 24.2 GB. The file
-- is read at a place and never held in memory.
module Haskoin.Indexer.Files.Spenders
  ( SpendingInput (..),
    spenderSize,
    spenderOffset,
    noSpender,
    encodeSpender,
    decodeSpender,
    decodeSpenders,
    readSpenders,
    pokeSpender,
    peekSpender,
    unspentAt,
  )
where

import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Word (Word16, Word32, Word64, Word8)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import Haskoin.Indexer.Node.BlockFiles (File (..))

-- | The input that spends an output: the number of its transaction, and
-- its index among the inputs of that transaction.
data SpendingInput = SpendingInput
  { tx :: !Word32,
    input :: !Word16
  }
  deriving (Eq, Show)

-- | Bytes of a record.
spenderSize :: Int
spenderSize = 6

-- | Where the record of an output number starts in the file.
spenderOffset :: Word64 -> Int
spenderOffset output = spenderSize * fromIntegral output

-- | The number that a record holds for an output that nothing spends.
noSpender :: Word32
noSpender = maxBound

-- | The 6 bytes of a record: the input that spends the output, or
-- 'Nothing'.
encodeSpender :: Maybe SpendingInput -> ByteString
encodeSpender = \case
  Nothing -> BS.replicate spenderSize 0xff
  Just spending -> BS.pack (littleBytes 4 (fromIntegral spending.tx) <> littleBytes 2 (fromIntegral spending.input))
  where
    littleBytes :: Int -> Word64 -> [Word8]
    littleBytes width value = [fromIntegral (value `shiftR` (8 * i)) | i <- [0 .. width - 1]]

-- | The spender of an output from the 6 bytes of its record. A number at
-- or above the count of settled transactions is no spender: see the head
-- of the module. Bytes that are fewer are refused.
decodeSpender ::
  -- | the count of the settled transactions
  Word32 ->
  ByteString ->
  Either String (Maybe SpendingInput)
decodeSpender count bytes
  | BS.length bytes < spenderSize = Left "a record of the file of spenders is cut short"
  | otherwise = Right (spenderIn count bytes 0)

-- | The spender of the record at an offset of bytes that hold it whole.
-- Each byte is read alone: no list of offsets, which costs an allocation
-- at each record.
spenderIn :: Word32 -> ByteString -> Int -> Maybe SpendingInput
spenderIn count bytes at
  | tx < count = Just SpendingInput {tx, input = byte 4 .|. byte 5 `shiftL` 8}
  | otherwise = Nothing
  where
    tx = byte 0 .|. byte 1 `shiftL` 8 .|. byte 2 `shiftL` 16 .|. byte 3 `shiftL` 24
    byte :: (Num a) => Int -> a
    byte i = fromIntegral (BS.index bytes (at + i))

-- | The spenders of outputs that follow each other, from their records
-- one after the other. Bytes that are not whole records are refused.
decodeSpenders :: Word32 -> ByteString -> Either String [Maybe SpendingInput]
decodeSpenders count bytes
  | BS.length bytes `mod` spenderSize /= 0 = Left "a record of the file of spenders is cut short"
  | otherwise = Right [spenderIn count bytes at | at <- [0, spenderSize .. BS.length bytes - spenderSize]]

-- | The spenders of a run of outputs, with one read.
readSpenders ::
  (Monad m) =>
  File m ->
  -- | the count of the settled transactions
  Word32 ->
  -- | the number of the first output
  Word64 ->
  -- | how many outputs
  Int ->
  m (Either String [Maybe SpendingInput])
readSpenders file count first outputs = do
  bytes <- file.range (spenderOffset first) (spenderSize * outputs)
  pure $
    if BS.length bytes < spenderSize * outputs
      then Left "the file of spenders ends before the last output that was asked"
      else decodeSpenders count bytes

-- | Writes the record of a spent output at its rank among the records in
-- memory: the first build fills a part of the file this way, and
-- 'peekSpender' reads it back. Each byte is written alone, so neither the
-- byte order of the processor nor an alignment matters.
pokeSpender :: Ptr Word8 -> Int -> SpendingInput -> IO ()
pokeSpender records rank spending = do
  let at = spenderSize * rank
  mapM_ (\i -> pokeByteOff records (at + i) (fromIntegral (spending.tx `shiftR` (8 * i)) :: Word8)) [0 .. 3]
  mapM_ (\i -> pokeByteOff records (at + 4 + i) (fromIntegral (spending.input `shiftR` (8 * i)) :: Word8)) [0, 1]

-- | The spender in the record at a rank among records in memory, or
-- 'Nothing' for a record of an output that nothing spends.
peekSpender :: Ptr Word8 -> Int -> IO (Maybe SpendingInput)
peekSpender records rank = do
  bytes <- mapM (\i -> peekByteOff records (spenderSize * rank + i)) [0 .. 5] :: IO [Word8]
  let number :: (Num a) => [Word8] -> a
      number = foldr (\byte n -> n * 256 + fromIntegral byte) 0
      tx = number (take 4 bytes)
  pure (if tx == noSpender then Nothing else Just SpendingInput {tx, input = number (drop 4 bytes)})

-- | Whether the record at a rank among records in memory is of an output
-- that nothing spends: its 4 bytes of the spender are all @ff@. For a
-- pass over every output of a part of the file, so it reads each byte
-- alone and builds nothing.
unspentAt :: Ptr Word8 -> Int -> IO Bool
unspentAt records rank = do
  let at = spenderSize * rank
      byte :: Int -> IO Word8
      byte i = peekByteOff records (at + i)
  a <- byte 0
  b <- byte 1
  c <- byte 2
  d <- byte 3
  pure (a .&. b .&. c .&. d == 0xff)
