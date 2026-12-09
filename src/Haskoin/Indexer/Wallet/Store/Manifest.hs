{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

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
-- name and renamed ('Haskoin.Indexer.Build.Drive.writeDurably'): that
-- rename is the commit, and a start reads the store that the manifest
-- names, whatever a stop left around it.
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
-- > txids 12 26
-- > spenders 12 9
-- > addresses 11 2013
-- > journal 12 4410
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
-- file (@txids-12.dat@) and its count of records, or of bytes for the
-- address file and the journal. Bytes of @blocks.dat@, @records.dat@ and
-- @records-keys.dat@ past their counts are what a fold that did not
-- commit appended, or the blocks that an undo left there for the readers
-- of the store before it.
module Haskoin.Indexer.Wallet.Store.Manifest
  ( StoreManifest (..),
    emptyManifest,
    manifestOfSeen,
    encodeStoreManifest,
    decodeStoreManifest,
    storeManifestPath,
    numberedName,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Haskoin.Indexer.Wallet.Seen.Coder (Width)
import Haskoin.Indexer.Wallet.Seen.State (SeenState, decodeState, emptyState, encodeState)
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
    seen :: !SeenState
  }
  deriving (Eq, Show)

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
      seen
    }

-- | The path of the manifest in the folder of a generation.
storeManifestPath :: FilePath -> FilePath
storeManifestPath folder = folder </> "manifest"

-- | The name of a file of a store that a commit wrote: its kind, then
-- the number of the commit (@txids-12.dat@).
numberedName :: String -> Int -> FilePath
numberedName kind number = kind <> "-" <> show number <> ".dat"

-- | The first line.
firstLine :: ByteString
firstLine = "haskoin-indexer-wallet-store 1"

-- | The bytes of a manifest.
encodeStoreManifest :: StoreManifest -> ByteString
encodeStoreManifest m =
  BC.unlines
    [ firstLine,
      field "commit" [m.commit],
      field "blocks" [m.blocks],
      field "records" [m.recordsEnd, m.keysEnd, m.lastBlock],
      field "txids" [m.txidsFile, m.txidsCount],
      field "spenders" [m.spendersFile, m.spendersCount],
      field "addresses" [m.addressesFile, m.addressesBytes],
      field "journal" [m.journalFile, m.journalBytes],
      "seen"
    ]
    <> encodeState m.seen
  where
    field name values = BC.unwords (name : map (BC.pack . show) values)

-- | A manifest from its bytes. Refused, with the reason: another format,
-- a field missing, out of its order or not a count, and a seen set that
-- does not decode.
decodeStoreManifest :: ByteString -> Either String StoreManifest
decodeStoreManifest bytes = case BC.lines bytes of
  first : commitLine : blocksLine : recordsLine : txidsLine : spendersLine : addressesLine : journalLine : "seen" : _
    | first == firstLine -> do
        commit <- one "commit" commitLine
        blocks <- one "blocks" blocksLine
        (recordsEnd, keysEnd, lastBlock) <- three "records" recordsLine
        (txidsFile, txidsCount) <- two "txids" txidsLine
        (spendersFile, spendersCount) <- two "spenders" spendersLine
        (addressesFile, addressesBytes) <- two "addresses" addressesLine
        (journalFile, journalBytes) <- two "journal" journalLine
        seen <- decodeState (snd (BC.breakSubstring "\nseen\n" bytes) `dropping` 6)
        pure StoreManifest {commit, blocks, recordsEnd, keysEnd, lastBlock, txidsFile, txidsCount, spendersFile, spendersCount, addressesFile, addressesBytes, journalFile, journalBytes, seen}
  _ -> Left "not a manifest of a wallet store of this version"
  where
    dropping text count = BC.drop count text
    one name line = field name 1 line >>= \case
      [a] -> Right a
      _ -> Left "a field of one count"
    two name line = field name 2 line >>= \case
      [a, b] -> Right (a, b)
      _ -> Left "a field of two counts"
    three name line = field name 3 line >>= \case
      [a, b, c] -> Right (a, b, c)
      _ -> Left "a field of three counts"
    field :: ByteString -> Int -> ByteString -> Either String [Int]
    field name count line = case BC.words line of
      word : values
        | word == name,
          length values == count,
          Just numbers <- mapM (readMaybe . BC.unpack) values,
          all (>= 0) numbers ->
            Right numbers
      _ -> Left ("the field " <> BC.unpack name <> " of the manifest of the wallet store is not " <> show count <> " counts")
