{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Store.Manifest
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The manifest of a wallet store: the one file that says which files of
-- the folder of a generation hold the folded blocks, and how much of
-- each. A fold, the undo of a folded block and a step of a merge of the
-- seen set each end with a new manifest, written whole under another
-- name, on the drive with every file that it names, and renamed: that
-- rename is the commit, and a start reads the store that the manifest
-- names, whatever a stop left around it. A fold syncs the manifest
-- together with its files ("Haskoin.Indexer.Wallet.Store", "A fold on
-- the drive"); the others write it by
-- 'Sediment.Drive.writeDurably'.
--
-- == The bytes
--
-- Text, one field to a line, then the manifest of the seen set
-- ("Haskoin.Indexer.Wallet.Seen.State"), whole, after a line @seen@:
--
-- > haskoin-indexer-wallet-store 1
-- > commit 12
-- > blocks 241
-- > records 18215 30 17980
-- > txids 12 26 5b2f0c9e7a1d4836
-- > spenders 12 9 e07c41d89b36f25a
-- > addresses 12 2013 38a6d5f01c7e9b42
-- > journal 12 4410 94e1b7302fd8c65d
-- > seen
-- > haskoin-indexer-seen 1
-- > ...
--
-- @commit@ counts the commits: the files that a commit writes anew have
-- its number in their names. @blocks@ is the count of lines of
-- @blocks.dat@, the folded height plus one. @records@ gives the bytes of
-- @records.dat@, of its table @records-keys.dat@, and the offset of the
-- last block of that table, which the next fold goes on from. Each of
-- @txids@, @spenders@, @addresses@ and @journal@ gives the number of its
-- file (@txids-12.dat@), its count of records, or of bytes for the
-- address file and the journal, and its checksum ("Sediment.Checksum"),
-- in 16 hexadecimal digits. Bytes of @blocks.dat@, @records.dat@ and
-- @records-keys.dat@ past their counts are what a fold that did not
-- commit appended, or the blocks that an undo left there for the readers
-- of the store before it.
--
-- == The checksums
--
-- Each file that never changes once written has one: the four files
-- with a number, and every file of the seen set. It is computed when the
-- file is written, before its sync, and compared when the file is read
-- to write new ones ("Haskoin.Indexer.Wallet.Store", "The checksums"),
-- and by a check of the whole folder
-- ('Haskoin.Indexer.Wallet.Store.checkStore'). @blocks.dat@,
-- @records.dat@ and @records-keys.dat@ have none: each fold appends to
-- them and a start cuts them, so a checksum would cost a read of the
-- whole file at each commit. The first line stays the same until the
-- first release: a manifest from before the checksums has four lines of
-- two counts in their place ('writtenBeforeChecksums'). It is refused,
-- and the index must be built again.
module Haskoin.Indexer.Wallet.Store.Manifest
  ( StoreManifest (..),
    Numbered (..),
    emptyManifest,
    manifestOfSeen,
    checkedManifest,
    encodeStoreManifest,
    decodeStoreManifest,
    writtenBeforeChecksums,
    storeManifestPath,
    numberedName,
    numberedNames,
    numberedSums,
    seenSums,
  )
where

import Control.Monad (guard)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.Foldable (toList)
import Haskoin.Indexer.Files.Manifest (fileNameText)
import Haskoin.Indexer.Wallet.Seen.Coder (Width)
import Haskoin.Indexer.Wallet.Seen.State (Run (..), RunFile (..), SeenState (..), checkState, decodeState, emptyState, encodeState)
import Sediment.Checksum (Checksum (..), checksumFromHex, checksumHex)
import System.FilePath ((</>))
import Text.Read (readMaybe)

-- | The manifest of a wallet store: see the head of the module.
data StoreManifest = StoreManifest
  { commit :: !Int,
    blocks :: !Int,
    recordsEnd :: !Int,
    keysEnd :: !Int,
    lastBlock :: !Int,
    txidsFile :: !Int,
    txidsCount :: !Int,
    spendersFile :: !Int,
    spendersCount :: !Int,
    addressesFile :: !Int,
    addressesBytes :: !Int,
    journalFile :: !Int,
    journalBytes :: !Int,
    -- | the checksums of the four files with a number
    checksums :: !(Numbered Checksum),
    seen :: !SeenState
  }
  deriving (Eq, Show)

-- | One value for each of the four files that a fold or an undo writes
-- anew, under the number of its commit.
data Numbered a = Numbered
  { txids :: !a,
    spenders :: !a,
    addresses :: !a,
    journal :: !a
  }
  deriving (Eq, Show, Functor, Foldable, Traversable)

-- | The manifest of a store that has folded no block, with a seen set
-- of a width.
emptyManifest :: Width -> StoreManifest
emptyManifest width = manifestOfSeen (emptyState width)

-- | The manifest of a store that has folded no block, with the files of
-- a seen set: those of a new first sync, linked from the generation
-- before.
manifestOfSeen :: SeenState -> StoreManifest
manifestOfSeen seen =
  StoreManifest
    { commit = 0,
      blocks = 0,
      recordsEnd = 0,
      keysEnd = 0,
      lastBlock = 0,
      txidsFile = 0,
      txidsCount = 0,
      spendersFile = 0,
      spendersCount = 0,
      addressesFile = 0,
      addressesBytes = 0,
      journalFile = 0,
      journalBytes = 0,
      checksums = Numbered {txids = noBytes, spenders = noBytes, addresses = noBytes, journal = noBytes},
      seen
    }
  where
    -- The checksum of an empty file: XXH64 of no bytes
    noBytes = Checksum 0xef46db3751d8e999

-- | The path of the manifest in the folder of a generation.
storeManifestPath :: FilePath -> FilePath
storeManifestPath folder = folder </> "manifest"

-- | The name of a file of a store that a commit wrote: its kind, then
-- the number of the commit (@txids-12.dat@).
numberedName :: String -> Int -> FilePath
numberedName kind number = kind <> "-" <> show number <> ".dat"

-- | The names of the four files with a number that a manifest names.
numberedNames :: StoreManifest -> Numbered FilePath
numberedNames m =
  Numbered
    { txids = numberedName "txids" m.txidsFile,
      spenders = numberedName "spenders" m.spendersFile,
      addresses = numberedName "addresses" m.addressesFile,
      journal = numberedName "journal" m.journalFile
    }

-- | The paths of the four files with a number that a manifest in a folder
-- names, with their checksums.
numberedSums :: FilePath -> StoreManifest -> [(FilePath, Checksum)]
numberedSums folder m = zip (map (folder </>) (toList (numberedNames m))) (toList m.checksums)

-- | The paths of the files of the seen set that a manifest in a folder
-- names, with their checksums.
seenSums :: FilePath -> StoreManifest -> [(FilePath, Checksum)]
seenSums folder m = [(folder </> fileNameText file.name, file.checksum) | run <- m.seen.runs, file <- run.files]

-- | The first line.
firstLine :: ByteString
firstLine = "haskoin-indexer-wallet-store 1"

-- | The bytes of a manifest to commit, once its seen set passes the
-- checks of a start ('Haskoin.Indexer.Wallet.Seen.State.checkState'); else
-- why not, a defect of the caller. The only way of the store to the bytes
-- that it commits: a manifest that a start refuses is never written, and
-- the check cannot be left out alone.
checkedManifest :: StoreManifest -> Either String ByteString
checkedManifest m = case checkState m.seen of
  Left why -> Left ("the wallet store would commit a seen set that a start refuses: " <> why)
  Right () -> Right (encodeStoreManifest m)

-- | The bytes of a manifest.
encodeStoreManifest :: StoreManifest -> ByteString
encodeStoreManifest m =
  BC.unlines
    [ firstLine,
      field "commit" [m.commit],
      field "blocks" [m.blocks],
      field "records" [m.recordsEnd, m.keysEnd, m.lastBlock],
      summed "txids" [m.txidsFile, m.txidsCount] m.checksums.txids,
      summed "spenders" [m.spendersFile, m.spendersCount] m.checksums.spenders,
      summed "addresses" [m.addressesFile, m.addressesBytes] m.checksums.addresses,
      summed "journal" [m.journalFile, m.journalBytes] m.checksums.journal,
      "seen"
    ]
    <> encodeState m.seen
  where
    field name values = BC.unwords (name : map (BC.pack . show) values)
    summed name values checksum = field name values <> " " <> checksumHex checksum

-- | A manifest from its bytes. Refused, with the reason: another format,
-- a field missing, out of its order, not a count or without its
-- checksum, and a seen set that does not decode.
decodeStoreManifest :: ByteString -> Either String StoreManifest
decodeStoreManifest bytes = case BC.lines bytes of
  _ | writtenBeforeChecksums bytes -> Left "the manifest of the wallet store has no checksums: an indexer from before them wrote it"
  first : commitLine : blocksLine : recordsLine : txidsLine : spendersLine : addressesLine : journalLine : "seen" : _
    | first == firstLine -> do
        commit <- one "commit" commitLine
        blocks <- one "blocks" blocksLine
        (recordsEnd, keysEnd, lastBlock) <- three "records" recordsLine
        (txidsFile, txidsCount, txids) <- summed "txids" txidsLine
        (spendersFile, spendersCount, spenders) <- summed "spenders" spendersLine
        (addressesFile, addressesBytes, addresses) <- summed "addresses" addressesLine
        (journalFile, journalBytes, journal) <- summed "journal" journalLine
        seen <- decodeState (snd (BC.breakSubstring "\nseen\n" bytes) `dropping` 6)
        pure StoreManifest {commit, blocks, recordsEnd, keysEnd, lastBlock, txidsFile, txidsCount, spendersFile, spendersCount, addressesFile, addressesBytes, journalFile, journalBytes, checksums = Numbered {txids, spenders, addresses, journal}, seen}
  _ -> Left "not a manifest of a wallet store of this version"
  where
    dropping text count = BC.drop count text
    one name line =
      field name 1 line >>= \case
        [a] -> Right a
        _ -> Left "a field of one count"
    three name line =
      field name 3 line >>= \case
        [a, b, c] -> Right (a, b, c)
        _ -> Left "a field of three counts"
    summed name line = case BC.words line of
      [word, a, b, digits]
        | word == name,
          Just [number, size] <- counts [a, b],
          Just checksum <- checksumFromHex digits ->
            Right (number, size, checksum)
      _ -> Left ("the field " <> BC.unpack name <> " of the manifest of the wallet store is not 2 counts and a checksum")
    field :: ByteString -> Int -> ByteString -> Either String [Int]
    field name count line = case BC.words line of
      word : values
        | word == name,
          length values == count,
          Just numbers <- counts values ->
            Right numbers
      _ -> Left ("the field " <> BC.unpack name <> " of the manifest of the wallet store is not " <> show count <> " counts")

-- | Counts from their digits, 'Nothing' when one is not a count.
counts :: [ByteString] -> Maybe [Int]
counts values = do
  numbers <- mapM (readMaybe . BC.unpack) values
  guard (all (>= 0) numbers)
  pure numbers

-- | Whether the bytes are a manifest that an indexer from before the
-- checksums wrote: each of the four files with a number has its two
-- counts, and no checksum.
writtenBeforeChecksums :: ByteString -> Bool
writtenBeforeChecksums bytes = case BC.lines bytes of
  first : _commit : _blocks : _records : files
    | first == firstLine -> map noSum (take 4 files) == map Just ["txids", "spenders", "addresses", "journal"]
  _ -> False
  where
    noSum line = case BC.words line of
      [name, a, b] | Just _ <- counts [a, b] -> Just name
      _ -> Nothing
