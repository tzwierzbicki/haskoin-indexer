{-# LANGUAGE OverloadedRecordDot #-}

-- | A file in memory that notes each read, for the tests that say how
-- many reads of the disk a lookup costs, and which bytes it asks for.
module Haskoin.Indexer.CountedFile
  ( countedFile,
  )
where

import Data.ByteString (ByteString)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Haskoin.Indexer.Node.BlockFiles (File (..), bytesFile)

-- | A file with these bytes, and the action that gives its reads so far,
-- in their order: the offset and the count of bytes that each asked for.
countedFile :: ByteString -> IO (File IO, IO [(Int, Int)])
countedFile bytes = do
  asked <- newIORef []
  let plain = bytesFile bytes
      counted = File {size = plain.size, range = \offset count -> modifyIORef' asked ((offset, count) :) >> plain.range offset count}
  pure (counted, reverse <$> readIORef asked)
