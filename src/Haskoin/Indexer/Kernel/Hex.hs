{-# LANGUAGE MagicHash #-}
{-# LANGUAGE UnliftedFFITypes #-}

-- |
-- Module      : Haskoin.Indexer.Kernel.Hex
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The hex kernel, @cbits\/haskoin_indexer_hex.c@: hashes as the JSON of an
-- answer shows them, in hex, last byte first, each between quotes.
--
-- The encoder of a block ("Haskoin.Indexer.Web.Json") uses it, for the
-- hashes of the block, which are values of the heap ('pokeHashHex'), and
-- for the ids of its transactions, which are the bytes of the table of
-- ids ('pokeHashesHex'). A list of ids as values, each written byte by
-- byte, allocated 120 bytes and took some 100 ns for each id.
module Haskoin.Indexer.Kernel.Hex
  ( pokeHashHex,
    pokeHashesHex,
    hashesHexSize,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (ShortByteString (SBS))
import Data.ByteString.Short qualified as SBS
import Data.ByteString.Unsafe (unsafeUseAsCString)
import Data.Word (Word8)
import Foreign.C.Types (CSize (..))
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import GHC.Exts (ByteArray#)

-- | Writes a hash at a place, 66 bytes, and gives the place after them.
-- Bytes that are not 32, which no hash has, write nothing.
pokeHashHex :: ShortByteString -> Ptr Word8 -> IO (Ptr Word8)
pokeHashHex hash@(SBS bytes) place
  | SBS.length hash /= hashSize = pure place
  | otherwise = c_hexListShort place bytes 1 >> pure (place `plusPtr` hashesHexSize 1)

-- | Writes hashes, 32 bytes each, one after the other, with a comma
-- between two of them: 'hashesHexSize' bytes. It gives the place after
-- them. Bytes after the last whole hash are left out.
pokeHashesHex :: ByteString -> Ptr Word8 -> IO (Ptr Word8)
pokeHashesHex hashes place = do
  unsafeUseAsCString hashes $ \from -> c_hexList place (castPtr from) (fromIntegral count)
  pure (place `plusPtr` hashesHexSize count)
  where
    count = BS.length hashes `div` hashSize

-- | The bytes of a list of so many hashes: 64 digits and two quotes for
-- each, and the commas.
hashesHexSize :: Int -> Int
hashesHexSize count = max 0 (67 * count - 1)

-- | Bytes of a hash.
hashSize :: Int
hashSize = 32

-- | @haskoin_indexer_hex_list@. It keeps the core of the runtime: 10,000
-- ids take less than 0.2 ms.
foreign import ccall unsafe "haskoin_indexer_hex_list"
  c_hexList :: Ptr Word8 -> Ptr Word8 -> CSize -> IO ()

-- | The same, from bytes on the heap of the runtime, which cannot move
-- during an @unsafe@ call.
foreign import ccall unsafe "haskoin_indexer_hex_list"
  c_hexListShort :: Ptr Word8 -> ByteArray# -> CSize -> IO ()
