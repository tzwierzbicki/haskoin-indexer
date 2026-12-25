{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Seen.Coder
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The fingerprints of the seen set of wallet mode, and their coding in
-- blocks of 4 kB: the binding of the coder in C,
-- @cbits\/haskoin_indexer_seen.c@, whose header gives the format of a
-- block, bit by bit.
--
-- == The problem
--
-- Wallet mode proves that an address was never paid with the seen set:
-- a fingerprint of the address key of every output of every block that it
-- folded. It must never say "not seen" for a key that it holds, and it
-- may say "seen" for a key that it does not hold, with a chance of
-- @p = n \/ 2^w@ for @n@ fingerprints of @w@ bits. On Bitcoin, @n@ is
-- 1.57 billion, so the set must be compact. Sorted and coded as the gaps
-- between them, fingerprints take about @log2(1\/p) + 1.5@ bits each:
-- 35.0 at 64 bits, the default. A plain array takes all 64, and a Bloom
-- filter of the same chance of a false alarm takes @1.44 log2(1\/p)@,
-- 48.2.
--
-- == The design
--
-- A fingerprint is the first 6 to 12 bytes of an address key, its
-- t'Width', most significant first, so that fingerprints order as
-- numbers and as bytes alike. A run of fingerprints is sorted, each once, and coded as
-- the gaps between them with a Golomb-Rice code, in blocks of
-- 'blockBytes'. The first fingerprint of each block is not in the block:
-- the table of first fingerprints, which a reader holds in memory, has
-- it, and finds the one block that can hold a fingerprint with no read
-- of the drive. Each block holds its own count and its own parameter, so
-- that a block can be decoded alone, and so that a merge, which does not
-- know how many fingerprints it will write before it removes the
-- duplicates of its inputs, still writes each block with the best
-- parameter.
--
-- Fingerprints travel between the functions of this module as the bytes
-- of each, one after the other, with nothing between them: a
-- 'ByteString' of fingerprints of a width.
--
-- == Why the coder is in C
--
-- One code serves every width: the C works on numbers of 128 bits, and
-- a remainder of more than 64 bits, from 72 bits of width on, is one
-- case of it and not a second path. Haskell has no number of 128 bits in
-- its base libraries: two words with carries between them would be a
-- second path, which a test must catch at each width. And the C is
-- faster where Haskell has its easiest case: at 56 bits, where words of
-- 64 bits suffice, a decoder in Haskell took 16.0 ns a fingerprint and
-- wrote nothing, and the C took 13.1 and wrote each one (2026-12-07, one
-- core). A first sync decodes and codes each fingerprint several times
-- as its runs merge (@docs\/design\/wallet\/seen-set.md@, "The seen set").
--
-- The C has one second path all the same, at 64 bits, the default: a
-- fingerprint there is loaded, stored and compared as one word of 64
-- bits, and two arrays merge in a loop of their own. The loop over each
-- byte into 128 bits and a branch that the processor could not predict
-- made the merge 59% of a merge step of a first sync (2026-12-12). The
-- arithmetic of the parameter and of the gaps stays in 128 bits, which
-- it needs at 64 bits too. What guards the second path: each literal
-- case of the specs at another width has its like at 64 bits, with the
-- edges of a merge (a fingerprint of 0, the largest, a repeat or a
-- descent after the other array ended), and the property of
-- 'mergeFingerprints' and the check of the kernel in C run at each width
-- against values sorted apart from the coder. The C header says more.
--
-- The calls that decode one block are @unsafe@: a few microseconds. The
-- calls that code, merge and copy the keys of a fold are @safe@, as those
-- of the sort kernel ("Sediment.Sort"), since they take a
-- millisecond or more; so their memory is pinned: the bytes of strict
-- 'ByteString's and memory of 'mallocForeignPtrBytes'.
module Haskoin.Indexer.Wallet.Seen.Coder
  ( -- * Widths and fingerprints
    Width,
    widthOfBits,
    widthBits,
    widthBytes,
    widths,
    defaultWidth,
    fingerprint,
    fingerprintsOf,
    copyFingerprints,
    sortFingerprints,

    -- * Blocks
    blockBytes,
    maxPerBlock,
    decodeBlock,
    decodeBlocks,

    -- * Coding
    Coded (..),
    Encoder,
    newEncoder,
    encodeMore,
    encodeEnd,
    encodeRun,

    -- * Merging
    mergeFingerprints,
  )
where

import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Short (fromShort)
import Data.ByteString.Unsafe (unsafeIndex, unsafeUseAsCString)
import Data.Int (Int64)
import Data.List (sortOn)
import Data.Word (Word64, Word8)
import Foreign.C.Types (CInt (..), CSize (..), CUInt (..))
import Foreign.ForeignPtr (ForeignPtr, mallocForeignPtrBytes, withForeignPtr)
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peek)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Sediment.Sort (Layout (..), sortBuffer)
import System.IO.Unsafe (unsafeDupablePerformIO)

-- | The width of the fingerprints of a seen set: 6 to 12 bytes, 48 to 96
-- bits. The user chooses it at the first start, in whole bytes, and the
-- index keeps it for its life: the fingerprints of another width are
-- other numbers, so a change of width would build the set again from
-- the first block. At 96 bits, a fingerprint is the whole address key,
-- and the set never gives a false alarm.
newtype Width = Width Int
  deriving (Eq, Ord, Show)

-- | The width of so many bits, if it is one: 48, 56, 64, 72, 80, 88 or
-- 96.
widthOfBits :: Int -> Maybe Width
widthOfBits bits
  | bits `mod` 8 == 0, Width (bits `div` 8) `elem` widths = Just (Width (bits `div` 8))
  | otherwise = Nothing

-- | The bits of a fingerprint.
widthBits :: Width -> Int
widthBits (Width bytes) = 8 * bytes

-- | The bytes of a fingerprint.
widthBytes :: Width -> Int
widthBytes (Width bytes) = bytes

-- | Every width, the narrowest first.
widths :: [Width]
widths = map Width [6 .. addressKeySize]

-- | The width when the user gives none: 64 bits.
--
-- A false alarm refuses a new address of the wallet by accident: a key
-- that the set holds when it enters the window of the wallet is taken as
-- one whose history lies in blocks that the index no longer reads, and
-- the answers refuse it ("Haskoin.Indexer.Wallet.Index"). A key that no
-- block paid is held with a chance of @n \/ 2^w@ for @n@ fingerprints of
-- @w@ bits. On Bitcoin at the end of 2026, @n@ is 1,566,177,080 keys:
--
-- * for each address checked, 1,566,177,080 \/ 2^64 =
--   1,566,177,080 \/ 18,446,744,073,709,551,616 = 8.5 × 10⁻¹¹, 1 in 11.8
--   billion; at 56 bits, 1,566,177,080 \/ 2^56 = 2.2 × 10⁻⁸, 256 times
--   more;
-- * for the 100,001 addresses of a new account, 100,001 × 8.5 × 10⁻¹¹ =
--   8.5 × 10⁻⁶, 1 account in 118,000; at 56 bits, 0.22%, 1 in 460;
-- * for a wallet that checks a million addresses in its life,
--   10⁶ × 8.5 × 10⁻¹¹ = 8.5 × 10⁻⁵; at 56 bits, 2.2%.
--
-- Against 56 bits, a first sync of the whole chain built 2026-12-08
-- (@docs\/design\/wallet\/seen-set.md@, "The seen set") measured: on Bitcoin, a set of
-- 7.17 GB at rest in place of 5.48 GB (+31%), 69.7 GB written in place
-- of 58.7 GB (+19%) and 329 MB of resident memory in place of 217 MB,
-- beside other work; on Bitcoin Cash, 1.78 GB in place of 1.37 GB
-- (+30%), 15.8 GB written in place of 13.8 GB (+15%), 3% more time
-- (476 s against 462 s, alone on the machine) and 154 MB of resident
-- memory in place of 134 MB. A set keeps the width that it was made
-- with, which its manifest gives: a set made at 56 bits stays at 56
-- bits.
defaultWidth :: Width
defaultWidth = Width 8

-- | The fingerprint of an address key: its first bytes.
fingerprint :: Width -> AddressKey -> ByteString
fingerprint (Width bytes) (AddressKey key) = BS.take bytes (fromShort key)

-- | The fingerprints of address keys given one after the other, each of
-- 'addressKeySize' bytes, sorted, with the duplicates that the keys
-- make: what a question asks of the seen set
-- ("Haskoin.Indexer.Wallet.Seen.Snapshot"), in the order of its blocks,
-- and ready for 'encodeMore', which skips the duplicates. A fold gathers
-- the fingerprints of its runs with the two functions below
-- ("Haskoin.Indexer.Wallet.Seen.Gather"). Copied out of the keys by
-- one call of the C, in place of one call from Haskell for each key (a
-- million in a fold), then sorted by the sort kernel
-- ("Sediment.Sort"). Bytes that are not whole keys are
-- refused.
fingerprintsOf :: Width -> ByteString -> Either String ByteString
fingerprintsOf width@(Width bytes) keys = unsafeDupablePerformIO $ do
  -- The bytes of a new ByteString belong to this call alone, and are
  -- pinned, as the copy and the sort are safe calls
  sorted <- BI.mallocByteString size
  withForeignPtr sorted $ \out ->
    copyFingerprints width keys out >>= \case
      Left why -> pure (Left why)
      Right () -> fmap (const (BI.BS sorted size)) <$> sortFingerprints width out count
  where
    count = BS.length keys `div` addressKeySize
    size = count * bytes

-- | Copies the fingerprints of address keys given one after the other,
-- each of 'addressKeySize' bytes, to memory that has room for them, in
-- their order: one call of the C for all of them. The memory must be
-- pinned, as the call is safe. Bytes that are not whole keys are refused,
-- and nothing is copied.
copyFingerprints :: Width -> ByteString -> Ptr Word8 -> IO (Either String ())
copyFingerprints (Width bytes) keys out
  | BS.length keys `mod` addressKeySize /= 0 = pure (Left "the address keys of a fold are not whole keys")
  | otherwise = unsafeUseAsCString keys $ \from -> do
      copied <- c_fingerprints (castPtr from) (fromIntegral (BS.length keys `div` addressKeySize)) (fromIntegral bytes) out
      pure (if copied /= 0 then Left (refusal (fromIntegral copied)) else Right ())

-- | Sorts so many fingerprints in pinned memory, in place, with the sort
-- kernel ("Sediment.Sort"). A fingerprint is its whole
-- record, so the order of equal ones does not show.
sortFingerprints :: Width -> Ptr Word8 -> Int -> IO (Either String ())
sortFingerprints (Width bytes) memory count =
  either (const (Left "the sort kernel refused the fingerprints")) Right
    <$> sortBuffer Layout {recordSize = bytes, keyOffset = 0, keySize = bytes} memory (count * bytes)

-- | The bytes of a block: 4,096, a page of the system and a block of
-- most drives, so that a check reads one page
-- (@HASKOIN_INDEXER_SEEN_BLOCK@ of the C header).
blockBytes :: Int
blockBytes = 4096

-- | The most fingerprints of a block: the first, and a code of one bit
-- for each of the gaps of 0 that the rest of the block holds with a
-- parameter of 0 (@HASKOIN_INDEXER_SEEN_MAX_COUNT@).
maxPerBlock :: Int
maxPerBlock = 1 + (blockBytes - 3) * 8

-- | The fingerprints of a block, from its bytes and its first
-- fingerprint, which the table of the run holds: in order, each once.
-- A block that is not what the coder writes is refused, with the reason
-- (the checks of the C header), and never read as a shorter one.
decodeBlock :: Width -> ByteString -> ByteString -> Either String ByteString
decodeBlock width first block
  | BS.length block /= blockBytes = Left ("a block of the seen set has " <> show (BS.length block) <> " bytes")
  | BS.length first /= widthBytes width = Left "the first fingerprint of a block is not of the width of the set"
  | otherwise = decodeBlocks width first block

-- | The fingerprints of blocks that follow one another in a file, from
-- the first fingerprint of each and their bytes: those of 'decodeBlock'
-- for each, joined. A merge decodes 256 blocks of each of its inputs at a
-- time: they are written to one array, of the size that the counts of the
-- blocks give, with no array for each block and no copy to join them.
decodeBlocks :: Width -> ByteString -> ByteString -> Either String ByteString
decodeBlocks (Width bytes) firsts blocks
  | BS.length blocks /= count * blockBytes = Left (show count <> " blocks of the seen set have " <> show (BS.length blocks) <> " bytes")
  | otherwise = unsafeDupablePerformIO $ do
      out <- BI.mallocByteString (bytes * sum rooms)
      withForeignPtr out $ \to ->
        unsafeUseAsCString blocks $ \from -> unsafeUseAsCString firsts $ \starts -> do
          let go _ done [] = pure (Right (BI.BS out done))
              go i done (room : rest) = do
                got <- c_decode (castPtr from `plusPtr` (i * blockBytes)) (castPtr starts `plusPtr` (i * bytes)) (fromIntegral bytes) (to `plusPtr` done) (fromIntegral room)
                if got < 0 then pure (Left (refusal (negate got))) else go (i + 1) (done + fromIntegral got * bytes) rest
          go 0 0 rooms
  where
    count = BS.length firsts `div` bytes
    -- The count of each block, which the kernel checks again
    rooms = [max 1 (min maxPerBlock (countAt (i * blockBytes))) | i <- [0 .. count - 1]]
    countAt at = fromIntegral (unsafeIndex blocks at) `shiftL` 8 .|. fromIntegral (unsafeIndex blocks (at + 1)) :: Int

-- | Blocks that a coder wrote: their bytes, one after the other, and the
-- first fingerprint of each, one after the other.
data Coded = Coded
  { blocks :: !ByteString,
    firsts :: !ByteString
  }
  deriving (Eq, Show)

instance Semigroup Coded where
  a <> b = Coded {blocks = a.blocks <> b.blocks, firsts = a.firsts <> b.firsts}

-- | Joins many pieces with one copy of each: a merge codes the blocks of
-- a turn in a dozen pieces.
instance Monoid Coded where
  mempty = Coded BS.empty BS.empty
  mconcat pieces = Coded {blocks = BS.concat (map (.blocks) pieces), firsts = BS.concat (map (.firsts) pieces)}

-- | An encoder of the fingerprints of one file of a run, in the memory of
-- the collector: a @struct haskoin_indexer_seen_encoder@.
data Encoder = Encoder
  { width :: !Width,
    state :: !(ForeignPtr Word8)
  }

-- | An encoder for a file whose fingerprints have so many first bits
-- fixed, of which there are about so many: the parameter of its first
-- block comes from them, and of the next ones from the blocks before.
-- The count may be too high, as the sum of the counts of the inputs of a
-- merge is.
newEncoder :: Width -> Int -> Int -> IO Encoder
newEncoder width@(Width bytes) partBits count = do
  state <- mallocForeignPtrBytes (fromIntegral c_encoderSize)
  status <- withForeignPtr state $ \encoder ->
    c_start encoder (fromIntegral bytes) (fromIntegral partBits) (fromIntegral (max 0 count))
  if status /= 0
    then ioError (userError ("the coder of the seen set refuses a part of " <> show partBits <> " bits at " <> show (widthBits width) <> " bits"))
    else pure Encoder {width, state}

-- | Codes fingerprints, in order, each at or above the one before, after
-- those of the calls before: the blocks that they filled. The block that
-- they fill now stays open. A fingerprint equal to the one before is
-- skipped, and one below it is refused.
encodeMore :: Encoder -> ByteString -> IO (Either String Coded)
encodeMore encoder fingerprints = go 0 []
  where
    Width bytes = encoder.width
    count = BS.length fingerprints `div` bytes
    -- Room for this many blocks at each call: a few hundred microseconds
    room = 64
    go :: Int -> [Coded] -> IO (Either String Coded)
    go done pieces
      | done >= count = pure (Right (mconcat (reverse pieces)))
      | otherwise = do
          blocks <- BI.mallocByteString (room * blockBytes)
          firsts <- BI.mallocByteString (room * bytes)
          (made, taken) <-
            withForeignPtr encoder.state $ \state -> withForeignPtr blocks $ \toBlocks -> withForeignPtr firsts $ \toFirsts ->
              unsafeUseAsCString (BS.drop (done * bytes) fingerprints) $ \from -> alloca $ \takenPtr -> do
                made <- c_encode state (castPtr from) (fromIntegral (count - done)) toBlocks toFirsts (fromIntegral room) takenPtr
                (made,) <$> peek takenPtr
          if made < 0
            then pure (Left (refusal (negate made)))
            else go (done + fromIntegral taken) (Coded (BI.BS blocks (fromIntegral made * blockBytes)) (BI.BS firsts (fromIntegral made * bytes)) : pieces)

-- | The block that an encoder holds open, which ends its file: none when
-- the encoder took no fingerprint.
encodeEnd :: Encoder -> IO Coded
encodeEnd encoder = do
  block <- BI.mallocByteString blockBytes
  first <- BI.mallocByteString bytes
  made <- withForeignPtr encoder.state $ \state -> withForeignPtr block $ \toBlock -> withForeignPtr first $ \toFirst ->
    c_finish state toBlock toFirst
  pure (if made == 1 then Coded (BI.BS block blockBytes) (BI.BS first bytes) else mempty)
  where
    Width bytes = encoder.width

-- | The blocks of a whole file of fingerprints, in order, whose first so
-- many bits are fixed: for a fold, and for tests.
encodeRun :: Width -> Int -> ByteString -> Either String Coded
encodeRun width partBits fingerprints = unsafeDupablePerformIO $ do
  encoder <- newEncoder width partBits (BS.length fingerprints `div` widthBytes width)
  encodeMore encoder fingerprints >>= \case
    Left why -> pure (Left why)
    Right coded -> Right . (coded <>) <$> encodeEnd encoder

-- | The fingerprints of several sorted arrays, in order, each once. The
-- two smallest arrays merge first, so that a large array, such as the
-- part of the base of the set, is walked once. An array that goes down
-- is refused.
mergeFingerprints :: Width -> [ByteString] -> Either String ByteString
mergeFingerprints (Width bytes) arrays = go (sortOn BS.length arrays)
  where
    go = \case
      [] -> Right BS.empty
      [one] -> merge2 one BS.empty
      a : b : rest -> merge2 a b >>= \merged -> go (sortOn BS.length (merged : rest))
    merge2 a b = unsafeDupablePerformIO $ do
      let room = BS.length a + BS.length b
      out <- BI.mallocByteString (max 1 room)
      got <- withForeignPtr out $ \to ->
        unsafeUseAsCString a $ \first -> unsafeUseAsCString b $ \second ->
          c_merge (fromIntegral bytes) (castPtr first) (fromIntegral (BS.length a `div` bytes)) (castPtr second) (fromIntegral (BS.length b `div` bytes)) to
      pure (if got < 0 then Left (refusal (negate got)) else Right (BI.BS out (fromIntegral got * bytes)))

-- | Why the coder refuses, by the status of the C header.
refusal :: Int64 -> String
refusal = \case
  1 -> "a width of the seen set that is not 6 to 12 bytes"
  2 -> "no room for the fingerprints of a block"
  3 -> "a block of the seen set with a count of 0 or above the most"
  4 -> "a block of the seen set with a parameter that is not below its width"
  5 -> "a code of a block of the seen set passes the end of the block"
  6 -> "a fingerprint of a block of the seen set passes the largest of its width"
  7 -> "a block of the seen set has bits after its last code"
  8 -> "fingerprints of the seen set that go down"
  status -> "the coder of the seen set answers " <> show status

-- | @haskoin_indexer_seen_decode@ of the C header.
foreign import ccall unsafe "haskoin_indexer_seen_decode"
  c_decode :: Ptr Word8 -> Ptr Word8 -> CUInt -> Ptr Word8 -> CSize -> IO Int64

-- | @haskoin_indexer_seen_encoder_size@.
foreign import ccall unsafe "haskoin_indexer_seen_encoder_size"
  c_encoderSize :: CSize

-- | @haskoin_indexer_seen_start@.
foreign import ccall unsafe "haskoin_indexer_seen_start"
  c_start :: Ptr Word8 -> CUInt -> CUInt -> Word64 -> IO CInt

-- | @haskoin_indexer_seen_encode@.
foreign import ccall safe "haskoin_indexer_seen_encode"
  c_encode :: Ptr Word8 -> Ptr Word8 -> CSize -> Ptr Word8 -> Ptr Word8 -> CSize -> Ptr CSize -> IO Int64

-- | @haskoin_indexer_seen_finish@.
foreign import ccall unsafe "haskoin_indexer_seen_finish"
  c_finish :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO CInt

-- | @haskoin_indexer_seen_merge@.
foreign import ccall safe "haskoin_indexer_seen_merge"
  c_merge :: CUInt -> Ptr Word8 -> CSize -> Ptr Word8 -> CSize -> Ptr Word8 -> IO Int64

-- | @haskoin_indexer_seen_fingerprints@: @safe@, as a copy of a million
-- keys takes a millisecond or two.
foreign import ccall safe "haskoin_indexer_seen_fingerprints"
  c_fingerprints :: Ptr Word8 -> CSize -> CUInt -> Ptr Word8 -> IO CInt
