-- |
-- Module      : Haskoin.Indexer.Kernel.BytesHex
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Bytes in hex, written by a kernel in C, @cbits\/haskoin_indexer_bytes_hex.c@,
-- where @byteStringHex@ of bytestring writes one byte after the other: for
-- the transactions, the scripts and the witnesses of the answers.
module Haskoin.Indexer.Kernel.BytesHex
  ( bytesHex,
    hexOf,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder)
import Data.ByteString.Builder.Internal (BufferRange (..), BuildStep, bufferFull, builder)
import Data.ByteString.Internal (ByteString (BS), unsafeCreate)
import Data.Word (Word8)
import Foreign.C.Types (CSize (..))
import Foreign.ForeignPtr (ForeignPtr, plusForeignPtr, withForeignPtr)
import Foreign.Ptr (Ptr, minusPtr, plusPtr)

-- | Bytes in hex, in small letters: what @byteStringHex@ gives. The room
-- of the buffer is asked once for all the bytes, or once a buffer when they
-- do not fit in one. A buffer of an answer has 32 kB, so a call is short.
bytesHex :: ByteString -> Builder
bytesHex (BS start size) = builder (from start size)
{-# INLINE bytesHex #-}

-- | Writes the bytes from a place, so many of them, then goes on.
from :: ForeignPtr Word8 -> Int -> BuildStep r -> BuildStep r
from start size next range@(BufferRange place end)
  | size <= 0 = next range
  | otherwise = do
      withForeignPtr start (\bytes -> c_hex place bytes (fromIntegral fitting))
      let rest = place `plusPtr` (2 * fitting)
      if fitting == size
        then next (BufferRange rest end)
        else pure (bufferFull 2 rest (from (start `plusForeignPtr` fitting) (size - fitting) next))
  where
    fitting = min size ((end `minusPtr` place) `div` 2)

-- | 'bytesHex' as bytes, for a short text that is kept and copied: a builder
-- of its own would take a buffer of 2 kB.
hexOf :: ByteString -> ByteString
hexOf (BS start size) = unsafeCreate (2 * size) $ \place ->
  withForeignPtr start (\bytes -> c_hex place bytes (fromIntegral size))

foreign import ccall unsafe "haskoin_indexer_bytes_hex"
  c_hex :: Ptr Word8 -> Ptr Word8 -> CSize -> IO ()
