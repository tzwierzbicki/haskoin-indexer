{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The regtest data of @test\/data\/regtest@, for the tests of the code
-- that reads the files of a node: the JSON files, which are the node's own
-- description of its chain, and the bytes of its block and undo files.
--
-- This module only loads. It uses nothing of the code under test, and
-- decodes nothing: a hash, a header or a script stays the hex text that
-- the node gave. The one thing it does to the bytes of a file is to take
-- the mask off, with a few lines of its own. It also copies files of the
-- folder to a new folder, for a test that changes them.
-- @test\/data\/regtest\/README.md@ says what each field holds and where
-- each case is.
module Haskoin.Indexer.RegtestData
  ( -- * The files of the node
    blocksFolder,
    loadXorKey,
    loadBlockFile,
    loadUndoFile,
    loadUnmaskedBlockFile,
    loadBlocks,
    withFolderOf,

    -- * The node's description of its chain
    NodeBlock (..),
    NodeTx (..),
    NodeInput (..),
    NodePrevout (..),
    NodeOutput (..),
    loadChain,
    loadStale,

    -- * Where each block and each undo record is
    NodeFiles (..),
    NodeBlockFile (..),
    PlacedBlock (..),
    NodeUndoFile (..),
    PlacedUndo (..),
    loadFiles,
  )
where

import Control.Exception (bracket)
import Control.Monad (forM_)
import Data.Aeson (FromJSON (..), Options (..), camelTo2, defaultOptions, eitherDecodeFileStrict, genericParseJSON)
import Data.Bits (xor)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Word (Word64)
import GHC.Generics (Generic)
import System.Directory (copyFile, getTemporaryDirectory, removeDirectoryRecursive)
import System.FilePath ((</>))
import System.Posix.Temp (mkdtemp)
import Text.Printf (printf)

-- | The folder of the regtest data, from the root of the package, where
-- the tests run.
dataFolder :: FilePath
dataFolder = "test/data/regtest/"

-- | The @blocks@ folder of the regtest node: @xor.dat@, 5 block files and
-- 5 undo files. The last undo file is cut: see the README.
blocksFolder :: FilePath
blocksFolder = dataFolder <> "blocks"

-- | The 8 bytes of @xor.dat@, the key that masks the block and undo files.
loadXorKey :: IO ByteString
loadXorKey = BS.readFile (blocksFolder <> "/xor.dat")

-- | The bytes of the block file with this number, 0 to 4, as they are on
-- disk: masked.
loadBlockFile :: Int -> IO ByteString
loadBlockFile = BS.readFile . printf "%s/blk%05d.dat" blocksFolder

-- | The bytes of the undo file with this number, 0 to 4, as they are on
-- disk: masked.
loadUndoFile :: Int -> IO ByteString
loadUndoFile = BS.readFile . printf "%s/rev%05d.dat" blocksFolder

-- | The bytes of the block file with this number, 0 to 4, with the mask
-- taken off: byte N of the file is combined by exclusive or with byte N
-- modulo 8 of the key. The zero bytes that the node reserved at the end of
-- @blk00004.dat@ then read as the key, repeated.
loadUnmaskedBlockFile :: Int -> IO ByteString
loadUnmaskedBlockFile number = do
  key <- loadXorKey
  BS.pack . zipWith xor (cycle (BS.unpack key)) . BS.unpack <$> loadBlockFile number

-- | The bytes of each of the 250 blocks of the block files, unmasked, by
-- the hash of the block as @files.json@ has it.
loadBlocks :: IO (Map Text ByteString)
loadBlocks = do
  files <- loadFiles
  Map.unions <$> mapM blocksOf (zip [0 ..] files.blockFiles)
  where
    blocksOf :: (Int, NodeBlockFile) -> IO (Map Text ByteString)
    blocksOf (number, file) = do
      bytes <- loadUnmaskedBlockFile number
      pure (Map.fromList [(b.hash, BS.take b.size (BS.drop b.offset bytes)) | b <- file.blocks])

-- | Runs an action on a new folder that holds copies of these files of
-- the regtest folder, such as @blk00000.dat@, then removes it.
withFolderOf :: [FilePath] -> (FilePath -> IO a) -> IO a
withFolderOf names action =
  bracket (getTemporaryDirectory >>= \tmp -> mkdtemp (tmp </> "haskoin-indexer-blocks")) removeDirectoryRecursive $ \path -> do
    forM_ names (\name -> copyFile (blocksFolder </> name) (path </> name))
    action path

-- | A block of @chain.json@ or of @stale.json@.
data NodeBlock = NodeBlock
  { height :: Int,
    hash :: Text,
    -- | 'Nothing' at height 0
    previous :: Maybe Text,
    -- | the 80 bytes of the header
    header :: Text,
    txCount :: Int,
    size :: Int,
    weight :: Int,
    transactions :: [NodeTx],
    -- | In @stale.json@ only: whether the node connected the block before
    -- it left it.
    connected :: Maybe Bool
  }
  deriving (Eq, Show, Generic)

-- | A transaction of a block.
data NodeTx = NodeTx
  { txid :: Text,
    wtxid :: Text,
    size :: Int,
    weight :: Int,
    -- | 'Nothing' for a coinbase, and in a block that was never connected
    fee :: Maybe Word64,
    inputs :: [NodeInput],
    outputs :: [NodeOutput]
  }
  deriving (Eq, Show, Generic)

-- | An input. The input of a coinbase has only the first field.
data NodeInput = NodeInput
  { coinbase :: Bool,
    txid :: Maybe Text,
    vout :: Maybe Int,
    -- | The output that the input spends, as the node has it in its undo
    -- data. 'Nothing' in a block that was never connected.
    prevout :: Maybe NodePrevout
  }
  deriving (Eq, Show, Generic)

-- | A spent output.
data NodePrevout = NodePrevout
  { height :: Int,
    fromCoinbase :: Bool,
    -- | in satoshis
    amount :: Word64,
    script :: Text
  }
  deriving (Eq, Show, Generic)

-- | An output.
data NodeOutput = NodeOutput
  { -- | in satoshis
    amount :: Word64,
    script :: Text,
    -- | the node's name for the kind of script: @type@ in the JSON
    kind :: Text,
    address :: Maybe Text
  }
  deriving (Eq, Show, Generic)

-- | @files.json@.
data NodeFiles = NodeFiles
  { -- | the 8 bytes of @xor.dat@
    xorKey :: Text,
    blockFiles :: [NodeBlockFile],
    undoFiles :: [NodeUndoFile]
  }
  deriving (Eq, Show, Generic)

-- | A block file.
data NodeBlockFile = NodeBlockFile
  { file :: Text,
    fileSize :: Int,
    -- | where the last record ends
    recordsEnd :: Int,
    -- | in the order of the file
    blocks :: [PlacedBlock]
  }
  deriving (Eq, Show, Generic)

-- | The place of a block in its file.
data PlacedBlock = PlacedBlock
  { offset :: Int,
    size :: Int,
    hash :: Text
  }
  deriving (Eq, Show, Generic)

-- | An undo file.
data NodeUndoFile = NodeUndoFile
  { file :: Text,
    fileSize :: Int,
    recordsEnd :: Int,
    -- | zero bytes that were removed from the end of the node's file
    zerosCut :: Int,
    -- | in the order of the file
    records :: [PlacedUndo]
  }
  deriving (Eq, Show, Generic)

-- | The place of the undo data of a block in its file.
data PlacedUndo = PlacedUndo
  { offset :: Int,
    -- | without the checksum
    size :: Int,
    checksum :: Text,
    -- | the hash of the block that the record belongs to
    block :: Text
  }
  deriving (Eq, Show, Generic)

-- | A field of the JSON files from the name of its field here: @tx_count@
-- for @txCount@, and @type@, which Haskell does not allow, for @kind@.
jsonField :: String -> String
jsonField "kind" = "type"
jsonField name = camelTo2 '_' name

-- | The JSON files name their fields as 'jsonField' says.
jsonOptions :: Options
jsonOptions = defaultOptions {fieldLabelModifier = jsonField}

instance FromJSON NodeBlock where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeTx where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeInput where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodePrevout where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeOutput where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeFiles where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeBlockFile where parseJSON = genericParseJSON jsonOptions

instance FromJSON PlacedBlock where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeUndoFile where parseJSON = genericParseJSON jsonOptions

instance FromJSON PlacedUndo where parseJSON = genericParseJSON jsonOptions

-- | The 241 blocks of the main chain, heights 0 to 240.
loadChain :: IO [NodeBlock]
loadChain = loadJson "chain.json"

-- | The 9 blocks that are in the block files and not in the main chain.
loadStale :: IO [NodeBlock]
loadStale = loadJson "stale.json"

-- | Where each block and each undo record is in the files.
loadFiles :: IO NodeFiles
loadFiles = loadJson "files.json"

-- | A JSON file of the regtest data. A file that does not decode stops
-- the test.
loadJson :: (FromJSON a) => FilePath -> IO a
loadJson name = either (fail . ((name <> ": ") <>)) pure =<< eitherDecodeFileStrict (dataFolder <> name)
