{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The index of the regtest chain, for the specs that read an index:
-- made by the whole first build and opened on the regtest folder; a copy
-- of it with a change, for a spec of a defect; and an index whose reads
-- are noted, for a spec of the cost of a question.
module Haskoin.Indexer.RegtestIndex
  ( Regtest (..),
    withRegtestIndex,
    withChangedCopy,
    Reads (..),
    countedIndex,
  )
where

import Control.Monad (forM_)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Haskoin.Indexer.Build.Runs (builtIndex)
import Haskoin.Indexer.CountedFile (countedReads)
import Haskoin.Indexer.Node.BlockFiles (Place)
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.RegtestData (NodeBlock, blocksFolder, loadChain, regtestFiles, withFolderOf)
import Haskoin.Indexer.Settled.Index
import Haskoin.Network.Constants (btcRegTest)
import System.Directory (copyFile, listDirectory)
import System.FilePath ((</>))

-- | The index of the regtest chain, open, with what a spec compares it
-- with.
data Regtest = Regtest
  { -- | the folder of the build, which holds the index in @index@
    folder :: FilePath,
    index :: Index,
    -- | the main chain as the node describes it
    chain :: [NodeBlock]
  }

-- | Builds the index of the 241 blocks of the regtest folder into a new
-- temporary folder, opens it on the regtest folder, and runs an action
-- with it. For 'Test.Hspec.aroundAll': the build runs once for the specs
-- that share it.
withRegtestIndex :: (Regtest -> IO a) -> IO a
withRegtestIndex action =
  builtIndex id blocksFolder $ \out _ -> do
    node <- openBlocksFolder btcRegTest blocksFolder
    chain <- loadChain
    withIndex (settingsFor (out </> "index")) node (\index -> action Regtest {folder = out, index, chain}) >>= either (fail . describeOpenFailure) pure

-- | Opens a copy of the index of a build on a copy of the regtest folder,
-- after a change to each copy, and runs an action with it: what the
-- action gives, or why the copy does not open. Each change gets the
-- folder of its copy.
withChangedCopy :: FilePath -> (FilePath -> IO ()) -> (FilePath -> IO ()) -> (Index -> IO a) -> IO (Either OpenFailure a)
withChangedCopy out changeIndex changeNode action =
  withFolderOf regtestFiles $ \nodeCopy ->
    withFolderOf [] $ \indexCopy -> do
      names <- listDirectory (out </> "index")
      forM_ names (\name -> copyFile (out </> "index" </> name) (indexCopy </> name))
      changeIndex indexCopy
      changeNode nodeCopy
      node <- openBlocksFolder btcRegTest nodeCopy
      withIndex (settingsFor indexCopy) node action

-- | The reads of an index so far, by file: the offset and the count of
-- bytes of each read of a file of the index, and the place of each read
-- of the node's files. Reads that run at once are noted in any order.
data Reads = Reads
  { txs :: [(Int, Int)],
    spenders :: [(Int, Int)],
    txids :: [(Int, Int)],
    addresses :: [(Int, Int)],
    blocks :: [Place],
    undo :: [Place]
  }
  deriving (Eq, Show)

-- | An index that reads another and notes each of its reads, and the
-- action that gives them.
countedIndex :: Index -> IO (Index, IO Reads)
countedIndex index = do
  (txs, txsReads) <- countedReads index.txs
  (spenders, spendersReads) <- countedReads index.spenders
  (txidFile, txidReads) <- countedReads index.txids.file
  (addressFile, addressReads) <- countedReads index.addresses.file
  (block, blockReads) <- counted index.node.block
  (undo, undoReads) <- counted index.node.undo
  let noted = Reads <$> txsReads <*> spendersReads <*> txidReads <*> addressReads <*> blockReads <*> undoReads
  pure
    ( Index
        { network = index.network,
          manifest = index.manifest,
          blocks = index.blocks,
          txs,
          spenders,
          txids = Sorted {keys = index.txids.keys, file = txidFile},
          addresses = Sorted {keys = index.addresses.keys, file = addressFile},
          node = NodeReads {block, undo},
          readsAtOnce = index.readsAtOnce
        },
      noted
    )
  where
    counted readAt = do
      asked <- newIORef []
      let noted place = atomicModifyIORef' asked (\places -> (place : places, ())) >> readAt place
      pure (noted, reverse <$> readIORef asked)
