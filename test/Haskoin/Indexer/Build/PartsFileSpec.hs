-- | The checksum of a file whose parts are written by several threads.
--
-- The bytes of a file here are the numbers 0 to 250, again and again. The
-- checksums were computed with the C library @libxxhash@ 0.8.3 from
-- Python, with no code of the indexer.
module Haskoin.Indexer.Build.PartsFileSpec (spec) where

import Control.Concurrent.Async (AsyncCancelled (..), async, asyncThreadId, cancel, concurrently_, waitCatch, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (fromException)
import Control.Monad (forM_, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Maybe (isJust)
import Foreign.Ptr (castPtr)
import Haskoin.Indexer.Backoff (backstop, blockedOnStm, hang)
import Haskoin.Indexer.Build.PartsFile
import Sediment.Checksum (Checksum (..))
import Test.Hspec

spec :: Spec
spec = describe "checksumOfParts" $ do
  it "gives the checksum of the whole file when its parts are offered in order: 3,000,000 bytes in parts of 1,200,000, 1,700,000 and 100,000" $
    summed [(0, piece 0 1200000), (1, piece 1200000 1700000), (2, piece 2900000 100000)] `shouldReturn` Checksum 0xc121b1d5ab7da7ef

  it "gives the same checksum when the last part is offered first" $
    backstop "the checksum of three parts" (snd <$> checksumOfParts 3 (lastFirst [piece 0 1200000, piece 1200000 1700000, piece 2900000 100000]))
      `shouldReturn` Checksum 0xc121b1d5ab7da7ef

  it "gives the same checksum for 3,000 parts of 1,000 bytes, which are far smaller than what the checksum takes at once" $
    summed [(part, piece (1000 * part) 1000) | part <- [0 .. 2999]] `shouldReturn` Checksum 0xc121b1d5ab7da7ef

  it "passes over the parts that have no byte, the first and the last too" $
    summed [(0, BS.empty), (1, piece 0 3000000), (2, BS.empty), (3, BS.empty)] `shouldReturn` Checksum 0xc121b1d5ab7da7ef

  it "gives the checksum of 2,097,152 bytes, which end where a piece of 1 MiB ends" $
    summed [(0, piece 0 1048576), (1, piece 1048576 1048576)] `shouldReturn` Checksum 0x6ae45521819e6f89

  it "gives the checksum of no byte for a file of no part, and for one of empty parts" $ do
    summed [] `shouldReturn` Checksum 0xef46db3751d8e999
    summed [(0, BS.empty), (1, BS.empty)] `shouldReturn` Checksum 0xef46db3751d8e999

  it "keeps a part until the parts before it are there: its memory is not free before" $
    backstop "the checksum of two parts" . void . checksumOfParts 2 $ \parts ->
      withAsync (offer parts (1, piece 1000 1000)) $ \second -> do
        blockedOnStm (asyncThreadId second) `shouldReturn` True
        offer parts (0, piece 0 1000)
        void (waitCatch second)

  it "stops with the failure of a write, while other parts wait for the part of that write" $
    backstop "a failed write to end the call" (checksumOfParts 2 (\parts -> concurrently_ (offer parts (1, piece 0 10)) (failing parts)))
      `shouldThrow` userErrorOf "the drive is full"

  it "ends when it is stopped, while a part is written and the checksum waits for another" $ do
    writing <- newEmptyMVar
    call <- async . checksumOfParts 2 $ \parts -> part' parts 1 (piece 0 10) (putMVar writing () >> hang)
    backstop "the call to write" (takeMVar writing)
    backstop "a stopped call to end" (cancel call)
    ended <- waitCatch call
    either (\failure -> isJust (fromException failure :: Maybe AsyncCancelled)) (const False) ended `shouldBe` True
  where
    failing parts = part' parts 0 (piece 0 10) (ioError (userError "the drive is full"))
    userErrorOf text = (== userError text)

-- | The bytes of the test file from a place, as many as the count.
piece :: Int -> Int -> ByteString
piece at count = BS.pack [fromIntegral (i `mod` 251) | i <- [at .. at + count - 1]]

-- | The checksum of a file whose parts are offered one after the other.
summed :: [(Int, ByteString)] -> IO Checksum
summed pieces = backstop "the checksum of a file" (snd <$> checksumOfParts (length pieces) (forM_ pieces . offer))

-- | Offers all the parts of a file, each once the one after it is offered:
-- its write is the offer of the parts before it.
lastFirst :: [ByteString] -> Parts -> IO ()
lastFirst pieces parts = foldl (\earlier (part, bytes) -> part' parts part bytes earlier) (pure ()) (zip [0 ..] pieces)

-- | Offers a part whose write does nothing.
offer :: Parts -> (Int, ByteString) -> IO ()
offer parts (part, bytes) = part' parts part bytes (pure ())

-- | Offers a part with an action that stands for its write.
part' :: Parts -> Int -> ByteString -> IO () -> IO ()
part' parts part bytes write =
  unsafeUseAsCStringLen bytes $ \(start, size) -> void (withPart parts part (castPtr start) size write)
