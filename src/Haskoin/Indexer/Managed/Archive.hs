{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Archive
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- One file out of a tar archive.
--
-- == The problem
--
-- The indexer takes @bitcoind@ out of the archive of the program that
-- it downloaded ("Haskoin.Indexer.Managed.Fetch"). The machine may have
-- no @tar@ program, and the archive holds programs that the indexer does
-- not want on the drive.
--
-- == The design
--
-- A tar archive is a sequence of blocks of 512 bytes: a header for each
-- file, with its path and its size, then the bytes of the file, filled
-- up to a whole block. 'tarFile' walks the headers of a lazy string of
-- bytes to the path asked, and gives the bytes of that file alone, so
-- that the archive is never whole in memory. It reads the two layouts of
-- a header that archives of today have: the one of POSIX (@ustar@),
-- where a long path is cut in a prefix and a name, and the one of GNU
-- tar, where the path is the name alone. It does not check the sums of
-- the headers: the indexer walks an archive only after its SHA-256 was
-- found right.
--
-- A path of more than 100 bytes in an archive of GNU tar is written in a
-- header of its own, which 'tarFile' passes over as a file of another
-- path: such a file is not found. The path of @bitcoind@ has 25 bytes in
-- the archives of Bitcoin Core 32.1, and 34 in those of Bitcoin Cash Node
-- 29.2.0, which GNU tar wrote.
module Haskoin.Indexer.Managed.Archive
  ( tarFile,
  )
where

import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Char (isOctDigit)
import Data.Int (Int64)

-- | The bytes of the file at a path of a tar archive, or why there are
-- none: the archive has no such file, or it ends inside a header or a
-- file.
tarFile :: FilePath -> L.ByteString -> Either String L.ByteString
tarFile wanted = go
  where
    go archive
      | BS.length header < blockSize = Left ("the archive has no file " <> wanted)
      -- Two empty blocks end an archive: one is enough to stop
      | BS.all (== 0) header = Left ("the archive has no file " <> wanted)
      | otherwise = do
          size <- maybe (Left "a header of the archive gives no size") Right (octal (field 124 12))
          let content = L.take size rest
              padded = (size + fromIntegral blockSize - 1) `div` fromIntegral blockSize * fromIntegral blockSize
          if path == C.pack wanted && isFile
            then if L.length content == size then Right content else Left "the archive ends inside the file"
            else go (L.drop padded rest)
      where
        (start, rest) = L.splitAt (fromIntegral blockSize) archive
        header = L.toStrict start
        field at size = BS.takeWhile (/= 0) (BS.take size (BS.drop at header))
        -- The layout of POSIX has the bytes "ustar", a zero, then "00"
        posix = BS.take 6 (BS.drop 257 header) == "ustar\0"
        prefix = if posix then field 345 155 else ""
        path = if BS.null prefix then field 0 100 else prefix <> "/" <> field 0 100
        -- A file has the type "0", or a zero in the oldest archives
        isFile = BS.take 1 (BS.drop 156 header) `elem` ["0", "\0"]

-- | The size of a block of a tar archive.
blockSize :: Int
blockSize = 512

-- | A number in octal digits, with spaces around it, as a header writes
-- its numbers.
octal :: BS.ByteString -> Maybe Int64
octal text
  | C.null digits || not (C.all isOctDigit digits) = Nothing
  | otherwise = Just (C.foldl' (\total digit -> total * 8 + fromIntegral (fromEnum digit - fromEnum '0')) 0 digits)
  where
    digits = C.filter (/= ' ') text
