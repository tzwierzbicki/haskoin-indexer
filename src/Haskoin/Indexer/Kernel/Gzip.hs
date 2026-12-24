-- |
-- Module      : Haskoin.Indexer.Kernel.Gzip
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- gzip made by the gzip kernel in C, @cbits\/haskoin_indexer_gzip.c@.
--
-- haskoin-wallet asks for gzip, and zlib took as long to compress an
-- answer as the indexer took to make it. The kernel is made for the JSON
-- of the answers, which is mostly hex: it takes a sixth of the time of
-- zlib at level 1 on the answers of a sync, and makes them 12 % smaller.
-- It was judged on these answers alone: do not take it for other data
-- without a measure. The C header says how it works, and
-- @docs\/design\/http.md@ ("The gzip of the indexer") has the measures and
-- the encoders that were set aside.
module Haskoin.Indexer.Kernel.Gzip
  ( Encoder,
    newEncoder,
    withEncoder,
    gzipped,
  )
where

import Control.Concurrent (getNumCapabilities, myThreadId, threadCapability)
import Control.Exception (bracket)
import Control.Monad (replicateM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.IORef (IORef, newIORef)
import Data.Vector (Vector)
import Data.Vector qualified as V
import Data.Word (Word8)
import Foreign.C.Types (CChar, CInt (..), CSize (..))
import Foreign.ForeignPtr (ForeignPtr, mallocForeignPtrBytes, withForeignPtr)
import Foreign.Ptr (Ptr, castPtr)
import GHC.IORef (atomicSwapIORef)
import System.IO.Unsafe (unsafePerformIO)

-- | What the kernel holds of one body at a time, 260 kB, and the room for
-- a block that it writes, 64 kB. Both are of the heap of GHC, so that the
-- collector counts them and no finalizer frees them. It serves one body
-- after the other, and one thread at a time.
data Encoder = Encoder (ForeignPtr Kernel) (ForeignPtr CChar)

-- | @struct haskoin_indexer_gzip@.
data Kernel

-- | A new encoder.
newEncoder :: IO Encoder
newEncoder = do
  kernel <- mallocForeignPtrBytes (fromIntegral c_size)
  withForeignPtr kernel c_init
  Encoder kernel <$> mallocForeignPtrBytes (blockSize + blockMore)

-- | Runs an action with an encoder that is kept for the next one,
-- whatever happens to the action. An encoder is larger than most answers:
-- a new one for each would make the collector run for every dozen of them.
withEncoder :: (Encoder -> IO a) -> IO a
withEncoder = bracket takeEncoder (swapPlace . Just)
  where
    takeEncoder = swapPlace Nothing >>= maybe newEncoder pure

-- | The encoders that wait, one place for each capability of the runtime,
-- so that the cores do not wait for each other. When more answers are
-- compressed at once than there are places, as for clients that read
-- slowly, the others get new encoders, and a place keeps the last one put
-- there.
places :: Vector (IORef (Maybe Encoder))
places = unsafePerformIO (getNumCapabilities >>= \n -> V.fromList <$> replicateM n (newIORef Nothing))
{-# NOINLINE places #-}

-- | Puts an encoder, or nothing, in the place of the capability that runs
-- this thread, and gives what was there. The thread may have moved since
-- it took its encoder: the place of its new capability is as good.
swapPlace :: Maybe Encoder -> IO (Maybe Encoder)
swapPlace new = do
  (capability, _) <- myThreadId >>= threadCapability
  atomicSwapIORef (places V.! (capability `mod` V.length places)) new

-- | Compresses the pieces of a body into one member of gzip, and gives
-- each block of it to a function as soon as it is made: a block for each
-- 64 kB of the body. The bytes depend on the body alone, not on how it is
-- cut nor on what the encoder made before. A body may be left at any
-- point, by an exception of the function or a stop of the thread: the
-- encoder is good for the next one.
--
-- The foreign calls are @unsafe@: each works on one block at most, less
-- than 0.1 ms.
gzipped :: Encoder -> (ByteString -> IO ()) -> [ByteString] -> IO ()
gzipped (Encoder kernel room) send body =
  withForeignPtr kernel $ \g -> withForeignPtr room $ \out -> do
    let block end = c_block g end (castPtr out) >>= \made -> BS.packCStringLen (out, fromIntegral made) >>= send
        fill = \case
          [] -> block 1
          piece : rest -> do
            took <- unsafeUseAsCStringLen piece $ \(from, size) -> fromIntegral <$> c_take g (castPtr from) (fromIntegral size)
            if took == BS.length piece then fill rest else block 0 >> fill (BS.drop took piece : rest)
    c_start g
    fill body

-- | @HASKOIN_INDEXER_GZIP_BLOCK@: the most bytes of a body in a block.
blockSize :: Int
blockSize = 65535

-- | @HASKOIN_INDEXER_GZIP_MORE@: what a block may take more than that.
blockMore :: Int
blockMore = 64

foreign import ccall unsafe "haskoin_indexer_gzip_size"
  c_size :: CSize

foreign import ccall unsafe "haskoin_indexer_gzip_init"
  c_init :: Ptr Kernel -> IO ()

foreign import ccall unsafe "haskoin_indexer_gzip_start"
  c_start :: Ptr Kernel -> IO ()

foreign import ccall unsafe "haskoin_indexer_gzip_take"
  c_take :: Ptr Kernel -> Ptr Word8 -> CSize -> IO CSize

foreign import ccall unsafe "haskoin_indexer_gzip_block"
  c_block :: Ptr Kernel -> CInt -> Ptr Word8 -> IO CSize
