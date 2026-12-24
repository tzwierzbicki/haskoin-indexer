{-# LANGUAGE MagicHash #-}
{-# LANGUAGE UnliftedFFITypes #-}

-- |
-- Module      : Haskoin.Indexer.Kernel.SegWit
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The reader of SegWit addresses in C, @cbits\/haskoin_indexer_segwit.c@:
-- the witness version and program of an address from its text, for the
-- addresses that a request names ("Haskoin.Indexer.Web.AddressText").
--
-- It takes only the text that haskoin-core writes for an address. Any
-- other text, an address in capitals among them, is left to haskoin-core.
-- The call is @unsafe@: a text has 90 characters at most, and takes some
-- 0.1 µs.
module Haskoin.Indexer.Kernel.SegWit
  ( readSegWit,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Internal qualified as BI
import Data.Text.Array qualified as TA
import Data.Text.Internal (Text (..))
import Data.Word (Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (Ptr)
import GHC.Exts (ByteArray#)

-- | The witness version and the program of an address of a network, given
-- the human-readable part of its addresses, in small letters. 'Nothing' for
-- a text that is not one that haskoin-core writes. The length of the
-- program, 40 bytes at most, is for the caller to check.
readSegWit :: Text -> Text -> Maybe (Word8, ByteString)
readSegWit (Text (TA.ByteArray prefix) 0 prefixSize) (Text (TA.ByteArray text) offset size)
  | found < 0 = Nothing
  | otherwise = Just (fromIntegral (found `div` 256), program)
  where
    (program, found) = BI.unsafeCreateUptoN' 40 $ \bytes -> do
      answer <- c_read text (fromIntegral offset) (fromIntegral size) prefix (fromIntegral prefixSize) bytes
      pure (if answer < 0 then 0 else fromIntegral answer `mod` 256, answer)
-- A part that is a slice of another text, which no network has
readSegWit _ _ = Nothing

-- | @haskoin_indexer_segwit_read@: answers the version and the size of the
-- program, or a number below 0.
foreign import ccall unsafe "haskoin_indexer_segwit_read"
  c_read :: ByteArray# -> CSize -> CSize -> ByteArray# -> CSize -> Ptr Word8 -> IO CInt
