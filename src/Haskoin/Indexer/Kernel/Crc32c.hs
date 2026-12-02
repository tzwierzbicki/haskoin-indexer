-- |
-- Module      : Haskoin.Indexer.Kernel.Crc32c
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The CRC-32C of bytes, from the CRC-32C kernel in C,
-- @cbits\/haskoin_indexer_crc32c.c@.
--
-- The index keeps a CRC-32C of each group of undo entries
-- ("Haskoin.Indexer.Files.UndoGroups"): a full transaction reads the
-- bytes of its group from the node's undo file, and its CRC must be the
-- one of the index, or the bytes are refused. The scanner of the first
-- build computes these CRCs in C; this module computes the one of a
-- question. The kernel asks the processor once whether it has the CRC32
-- instruction of SSE 4.2, and else computes with a table in plain C. The
-- C header says why CRC-32C and not another check.
--
-- The foreign call is @unsafe@: a group is a few kilobytes at most, a
-- few hundred nanoseconds with the instruction.
module Haskoin.Indexer.Kernel.Crc32c
  ( crc32c,

    -- * Choosing the implementation, for tests and the reference
    Implementation,
    implementations,
    portable,
    crc32cWith,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Word (Word32, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (peek)
import System.IO.Unsafe (unsafeDupablePerformIO)

-- | The CRC-32C of bytes: the CRC of Castagnoli, as iSCSI computes it.
crc32c :: ByteString -> Word32
crc32c = crc32cWith fastest

-- | An implementation of the kernel. 'show' gives its name.
data Implementation
  = -- | the CRC32 instruction of SSE 4.2, on x86-64
    Sse42
  | -- | plain C with a table, on every processor
    Portable
  deriving (Eq, Show)

-- | The implementations this processor can run, the fastest first. The
-- portable one is always there, last. As for the SHA-256 kernel, an
-- 'Implementation' can only be taken from here, so a choice is always
-- one that runs.
implementations :: [Implementation]
implementations = filter available [Sse42, Portable]

-- | The implementation in plain C, which every processor runs.
portable :: Implementation
portable = Portable

-- | 'crc32c' with the given implementation.
crc32cWith :: Implementation -> ByteString -> Word32
crc32cWith impl bytes =
  unsafeDupablePerformIO $
    unsafeUseAsCStringLen bytes $ \(start, size) ->
      alloca $ \out -> do
        -- Always 1: an Implementation is one that this processor runs
        _ <- c_crc32cWith (code impl) (castPtr start) (fromIntegral size) out
        peek out

-- | The first of 'implementations'.
fastest :: Implementation
fastest = case implementations of
  impl : _ -> impl
  [] -> portable

-- | Whether this processor can run the implementation.
available :: Implementation -> Bool
available impl = c_available (code impl) /= 0

-- | The number of the implementation in @enum haskoin_indexer_crc32c_impl@
-- of the C header.
code :: Implementation -> CInt
code Portable = 0
code Sse42 = 1

-- | @haskoin_indexer_crc32c_available@: 1 when the processor runs it.
-- Pure, since the processor does not change while the program runs.
foreign import ccall unsafe "haskoin_indexer_crc32c_available"
  c_available :: CInt -> CInt

-- | @haskoin_indexer_crc32c_with@: writes the CRC and gives 1.
foreign import ccall unsafe "haskoin_indexer_crc32c_with"
  c_crc32cWith :: CInt -> Ptr Word8 -> CSize -> Ptr Word32 -> IO CInt
