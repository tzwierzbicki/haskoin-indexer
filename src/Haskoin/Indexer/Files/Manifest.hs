{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Files.Manifest
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The manifest: the one small file that says which files are the index
-- now, and up to which block.
--
-- == The problem
--
-- A fold writes new sorted files and adds records at the end of the flat
-- files. If the indexer stops in the middle, the files on disk are a mix
-- of two states. The index has no log to undo that. It has one commit
-- point instead: the manifest, which is replaced in one rename when all
-- the files of the new state are complete. Before the rename, the old
-- manifest names files that are complete, and holds counts that leave out
-- every record that was added since.
--
-- == The format
--
-- The manifest is text, in ASCII, so that a person can read it and no
-- byte order is in question. Each line is a name, then its values, with
-- one space between them. A number is in decimal. The hash of the block
-- is hex as the node prints it.
--
-- > haskoin-indexer-manifest 1
-- > height 978060
-- > block 00000000000000000001a0b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f6
-- > transactions 1489211034
-- > outputs 4038170522
-- > blocks blocks.dat minted
-- > txs txs.dat
-- > ids ids.dat
-- > spenders spenders.dat 6
-- > undo-groups undo-groups.dat 16 93765432
-- > txids-base txids.1 txids.1.keys 17870532408 41c0f8e2b7d3956a 9be07713a5c2d84f
-- > txids-recent txids.2 txids.2.keys 20740512 0d52ae99c7613fb8 e6f1048b3d7a25c0
-- > addresses-base addresses.1 addresses.1.keys 52204117730 73b8d60f1ea4c925 2a95e3c47f08b16d
-- > addresses-recent addresses.2 addresses.2.keys 80112997 c81f5a720b96ed34 5f3d0ae6918c47b2
-- > end
--
-- The first line names the format and its version, which is the version
-- of the format of all the files of the index. Until the first release,
-- a change of format keeps the number; after it, each change of format
-- changes it. An index of another version is refused with a reason that
-- asks to build it again. The lines of the recent files are there when
-- the files are. The last line is @end@: a manifest that was cut short,
-- which a rename without a sync to disk can leave after a loss of power,
-- is refused, and not read as a shorter one. A line that this version
-- does not know is refused too.
--
-- A sorted file has five values: the name of the file of its records,
-- the name of the file of its table of first keys
-- ("Sediment.Run"), the size of its records in bytes, the checksum of
-- the file of its records, and the checksum of its table. A checksum is
-- XXH64 of the whole file, 16 digits of lower-case hex
-- ("Sediment.Checksum"). The manifest of an index of before the
-- checksums does not decode, and the index is built again.
-- A flat file has its name only: what counts in it is the first
-- @height + 1@ blocks, the transactions and the outputs of the lines
-- above. The table of blocks has one more value, the word @minted@: its
-- records hold what each coinbase pays since 2026-12-24
-- ("Haskoin.Indexer.Files.Blocks"), in bytes of the same record that were
-- zeros before, so the manifest of an index of before then must not
-- decode, and the index is built again. The file of spenders has one more value too, the bytes of its
-- record, which is 6 since the record holds the input of the spender
-- ("Haskoin.Indexer.Files.Spenders"): the manifest of an index of before
-- then, whose line has the name only, does not decode, and the index is
-- built again, as an index of before @ids.dat@ is. The file of undo
-- groups has two more values: the count of undo entries of a group, and
-- the count of its groups that count ("Haskoin.Indexer.Files.UndoGroups").
--
-- == The checksums
--
-- The files of a sorted file never change once they are written, so each
-- has a checksum: the step of the first build, the fold or the join that
-- writes a file computes it, and the manifest holds it. A fold and a
-- join compare the files that they read with their checksums first
-- ("Haskoin.Indexer.Follow.Fold"), and so does the command
-- @--check-database@ ("Haskoin.Indexer.CheckDatabase"). The start and
-- the answers do not: the files of mainnet hold 70 GB.
--
-- The flat files have none, because they change: every fold adds records
-- at their end, and the file of spenders also changes in place. A
-- checksum of the whole file would cost a read of all of it at each
-- fold.
--
-- == The names
--
-- A name is the name of a file in the folder of the index: it has no
-- folder in it, and no space. t'FileName' holds such names only, so that
-- every manifest that is written can be read.
--
-- This module gives the bytes and reads them, and the name of the file
-- in the folder of the index ('manifestPath'), with those of the files
-- beside it that no manifest names ('journalPath', 'isFollowerFile'). The rename, and the sync
-- before it, are for whoever writes the file.
module Haskoin.Indexer.Files.Manifest
  ( Manifest (..),
    manifestPath,
    journalPath,
    GroupsFile (..),
    SortedFiles (..),
    SortedFile (..),
    sortedFiles,
    checksums,
    isFollowerFile,
    FileName,
    fileName,
    fileNameText,
    encodeManifest,
    decodeManifest,
    otherVersion,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.Foldable (toList)
import Data.List (isPrefixOf)
import Data.Text.Encoding (decodeLatin1, encodeUtf8)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight, blockHashToHex, hexToBlockHash)
import Haskoin.Indexer.Files.Spenders (spenderSize)
import Sediment.Checksum (Checksum, checksumFromHex, checksumHex)
import Sediment.Manifest (FileName, LinesFailure (..), checkLabels, decodeLines, encodeLines, fileName, fileNameBytes, fileNameText, lineOf, number, oneValue, versionOf)
import System.FilePath ((</>))

-- | What the manifest says: the last settled block, the counts of the
-- flat files, and the name of each file of the index.
data Manifest = Manifest
  { -- | the height of the last settled block: the table of blocks counts
    -- this many records, plus 1
    height :: !BlockHeight,
    -- | The hash of the last settled block. At a start, the indexer
    -- checks that the node still has this block at this height.
    hash :: !BlockHash,
    -- | the count of the settled transactions: the records of the file of
    -- transactions
    txCount :: !Word32,
    -- | the count of the settled outputs: the records of the file of
    -- spenders
    outputCount :: !Word64,
    -- | the table of blocks
    blocks :: !FileName,
    -- | the file of transactions
    txs :: !FileName,
    -- | the table of ids
    ids :: !FileName,
    -- | the file of spenders
    spenders :: !FileName,
    -- | the file of undo groups
    undoGroups :: !GroupsFile,
    -- | the files of transaction ids
    txids :: !SortedFiles,
    -- | the address files
    addresses :: !SortedFiles
  }
  deriving (Eq, Show)

-- | The manifest of the index in a folder: its file @manifest@.
manifestPath :: FilePath -> FilePath
manifestPath index = index </> "manifest"

-- | The journal of a fold ("Haskoin.Indexer.Follow.Fold"), in the folder
-- of an index.
journalPath :: FilePath -> FilePath
journalPath index = index </> "fold-journal"

-- | The file of undo groups, and what counts in it.
data GroupsFile = GroupsFile
  { name :: !FileName,
    -- | the count of undo entries of a group, 1 or more
    groupSize :: !Int,
    -- | the count of the settled groups: the records of the file
    groups :: !Word32
  }
  deriving (Eq, Show)

-- | The two files of one sorted file: the large base, and the recent
-- file, which holds what changed since the base was written. An index
-- that the first build just wrote has no recent file.
data SortedFiles = SortedFiles
  { base :: !SortedFile,
    recent :: !(Maybe SortedFile)
  }
  deriving (Eq, Show)

-- | One sorted file on disk.
data SortedFile = SortedFile
  { -- | the file of its records
    records :: !FileName,
    -- | the file of its table of first keys
    keys :: !FileName,
    -- | the size of its records, in bytes
    size :: !Int,
    -- | the checksum of the file of its records
    checksum :: !Checksum,
    -- | the checksum of the file of its table
    keysChecksum :: !Checksum
  }
  deriving (Eq, Show)

-- | The sorted files that a manifest names: the base file of ids, its
-- recent file when there is one, then those of the addresses.
sortedFiles :: Manifest -> [SortedFile]
sortedFiles manifest = [file | files <- [manifest.txids, manifest.addresses], file <- files.base : toList files.recent]

-- | The two files of a sorted file, its records and its table, each with
-- its checksum.
checksums :: SortedFile -> [(FileName, Checksum)]
checksums file = [(file.records, file.checksum), (file.keys, file.keysChecksum)]

-- | Whether a name is the one of a base or a recent file that the
-- follower wrote, such as @txids-base-900000@ or
-- @addresses-recent-900144.keys@, or the temporary name of its write.
isFollowerFile :: FilePath -> Bool
isFollowerFile name = or [(kind <> part) `isPrefixOf` name | kind <- ["txids", "addresses"], part <- ["-base-", "-recent-"]]

-- | The name of the format, the first word of the first line.
formatName :: ByteString
formatName = "haskoin-indexer-manifest"

-- | The version of the format of the index that this version of the
-- indexer reads and writes. Until the first release, a change of format
-- keeps this number; after it, each change of format changes it.
version :: Int
version = 1

-- | Why the bytes of a manifest of another version of the format are
-- refused, or 'Nothing' for bytes that are not such a manifest. The
-- first build leaves such an index as it is: it does not build over it.
otherVersion :: ByteString -> Maybe String
otherVersion bytes = case versionOf formatName bytes of
  Just other | other /= version -> Just (refusal other)
  _ -> Nothing

-- | Why a manifest of another version of the format is refused.
refusal :: Int -> String
refusal other = "the index is in version " <> show other <> " of the format of its files, and this indexer reads version " <> show version <> " only. Build the index again."

-- | The word of the line of the table of blocks that says that its
-- records hold what each coinbase pays.
mintedField :: ByteString
mintedField = "minted"

-- | The bytes of a manifest.
encodeManifest :: Manifest -> ByteString
encodeManifest manifest =
  encodeLines formatName version $
    [ ["height", decimal manifest.height],
      ["block", encodeUtf8 (blockHashToHex manifest.hash)],
      ["transactions", decimal manifest.txCount],
      ["outputs", decimal manifest.outputCount],
      ["blocks", name manifest.blocks, mintedField],
      ["txs", name manifest.txs],
      ["ids", name manifest.ids],
      ["spenders", name manifest.spenders, decimal spenderSize],
      ["undo-groups", name manifest.undoGroups.name, decimal manifest.undoGroups.groupSize, decimal manifest.undoGroups.groups]
    ]
      <> sorted "txids" manifest.txids
      <> sorted "addresses" manifest.addresses
  where
    decimal :: (Show a) => a -> ByteString
    decimal = BC.pack . show
    name = fileNameBytes
    sorted label files = (label <> "-base") `line` Just files.base <> (label <> "-recent") `line` files.recent
    line label = maybe [] (\file -> [[label, name file.records, name file.keys, decimal file.size, checksumHex file.checksum, checksumHex file.keysChecksum]])

-- | A manifest from its bytes. Refused: another first line, a manifest
-- that does not end with its last line, a line that is there twice, that
-- is missing or that this version does not know, and a value that is not
-- what its line holds. A manifest of another version of the format is
-- refused with the reason of 'otherVersion'.
decodeManifest :: ByteString -> Either String Manifest
decodeManifest bytes = do
  values <- case decodeLines formatName version bytes of
    Left (OtherVersion other) -> Left (refusal other)
    Left (Malformed why) -> Left why
    Right values -> Right values
  let labels = [label | label : _ <- values]
      known = ["height", "block", "transactions", "outputs", "blocks", "txs", "ids", "spenders", "undo-groups", "txids-base", "txids-recent", "addresses-base", "addresses-recent"]
      the = lineOf values
      one :: (ByteString -> Maybe a) -> ByteString -> Either String a
      one parse = oneValue parse values
      sorted label = do
        base <- sortedFile (label <> "-base") =<< the (label <> "-base")
        recent <-
          if (label <> "-recent") `elem` labels
            then fmap Just (sortedFile (label <> "-recent") =<< the (label <> "-recent"))
            else pure Nothing
        pure SortedFiles {base, recent}
  checkLabels known values
  height <- one number "height"
  hash <- one (hexToBlockHash . decodeLatin1) "block"
  txCount <- one number "transactions"
  outputCount <- one number "outputs"
  blocks <- blocksFile =<< the "blocks"
  txs <- one parseName "txs"
  ids <- one parseName "ids"
  spenders <- spendersFile =<< the "spenders"
  undoGroups <- undoGroupsFile =<< the "undo-groups"
  txids <- sorted "txids"
  addresses <- sorted "addresses"
  pure Manifest {height, hash, txCount, outputCount, blocks, txs, ids, spenders, undoGroups, txids, addresses}
  where
    parseName = fileName . BC.unpack
    -- A table of before what its coinbases pay is not one that this
    -- version reads
    blocksFile = \case
      [name, field] | Just parsed <- parseName name, field == mintedField -> Right parsed
      _ -> Left "the manifest has a wrong line blocks"
    -- A record of another size is not one that this version reads
    spendersFile = \case
      [name, size] | Just parsed <- parseName name, number size == Just spenderSize -> Right parsed
      _ -> Left "the manifest has a wrong line spenders"
    -- A group size of 0 would put every entry in no group
    undoGroupsFile = \case
      [name, size, count]
        | Just parsed <- parseName name,
          Just groupSize <- number size,
          groupSize >= (1 :: Word32),
          Just groups <- number count ->
            Right GroupsFile {name = parsed, groupSize = fromIntegral groupSize, groups}
      _ -> Left "the manifest has a wrong line undo-groups"
    sortedFile label = \case
      [records, keys, size, recordsSum, keysSum]
        | Just recordsName <- parseName records,
          Just keysName <- parseName keys,
          Just bytesCount <- number size,
          Just checksum <- checksumFromHex recordsSum,
          Just keysChecksum <- checksumFromHex keysSum ->
            Right SortedFile {records = recordsName, keys = keysName, size = bytesCount, checksum, keysChecksum}
      _ -> Left ("the manifest has a wrong line " <> BC.unpack label)
