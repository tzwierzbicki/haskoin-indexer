{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The scan of the whole main chain of the regtest folder, and of copies
-- of the folder with damaged blocks, against the totals of @chain.json@.
--
-- The totals were computed from @chain.json@ with Python, with no code of
-- the indexer: for @c = json.load(open("chain.json"))@ and @txs@ the
-- transactions of all its blocks, each comment names the expression.
module Haskoin.Indexer.Scan.ChainSpec (spec) where

import Data.ByteString qualified as BS
import Data.Bits (xor)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (sort)
import Haskoin.Indexer.Kernel.Scan (Refusal (..), ScanError (..))
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.BlocksFolder
import Haskoin.Indexer.Node.ChainMap
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.Scan.Chain
import Haskoin.Indexer.Scan.Plan
import Haskoin.Indexer.Scan.Totals
import Haskoin.Network.Constants (btcRegTest)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = describe "scanChain" $ do
  it "gives the totals of chain.json with one worker" $ do
    scan <- scanFolder 1 blocksFolder =<< filesOf blocksFolder
    scan.totals `shouldBe` chainTotals
  it "gives the totals of chain.json with eight workers" $ do
    scan <- scanFolder 8 blocksFolder =<< filesOf blocksFolder
    scan.totals `shouldBe` chainTotals
  it "reads the 239,090 bytes of the five files up to the end of their last block of the chain" $ do
    scan <- scanFolder 4 blocksFolder =<< filesOf blocksFolder
    -- files.json: 55,567 + 49,358 + 65,451 + 65,288 + 3,426
    scan.cost.bytesRead `shouldBe` 239090
  it "tells each of the five files once, as it is done" $ do
    files <- filesOf blocksFolder
    folder <- openBlocksFolder btcRegTest blocksFolder
    told <- newIORef []
    _ <- scanChain 4 folder files (\number _ -> atomicModifyIORef' told (\numbers -> (number : numbers, ())))
    sort <$> readIORef told `shouldReturn` [0, 1, 2, 3, 4]

  it "reports block 121, whose input has a byte changed, as a block whose merkle root differs, and counts the others" $
    withFolderOf regtestFiles $ \copy -> do
      -- Block 121 is 575 bytes at offset 33,035 of blk00000.dat
      -- (files.json). Its coinbase has 87 bytes (chain.json), so tx 1
      -- starts at byte 80 + 1 + 87 = 168 of the block, and its first
      -- outpoint after the version and the count of inputs, at byte 168
      -- + 4 + 1 = 173: byte 33,035 + 173 = 33,208 of the file.
      changeByte (copy </> "blk00000.dat") 33208
      scan <- scanFolder 4 copy =<< filesOf copy
      scan.totals
        `shouldBe` Totals
          { files = 5,
            -- 241 - 1
            blocks = 240,
            -- 530 - 2
            txs = 528,
            -- Block 121 has no witness: 386
            witnessTxs = 386,
            -- 1,077 - 2
            inputs = 1075,
            -- 1,343 - 7
            outputs = 1336,
            -- 232,973 - 575
            bytes = 232398,
            -- 190,608 - 575
            baseBytes = 190033,
            -- 1,213,453,426,824 - 9,999,990,000
            amount = 1203453436824,
            failed =
              [ FailedBlock
                  { height = 121,
                    hash = "31eaea562cc5b03e88c3affcff3496e46ac2532e026ebe5e3fa1fcc4aa7db0ac",
                    place = Place 0 33035 575,
                    -- With Python's hashlib: the double SHA-256 of the
                    -- ids of the coinbase and of tx 1 with the byte
                    -- changed, in the byte order of the hash
                    failure = RootDiffers "9b166b3542581427b18490f3241e00972a5403813a3a3d9d0e8a238080bb171f"
                  }
              ]
          }

  it "reports block 240, cut short at the end of blk00004.dat, as refused, and counts the others" $ do
    -- The map of the whole folder, and a copy of the folder in which
    -- blk00004.dat ends at byte 3,300, inside block 240: 252 bytes at
    -- offset 3,174 (files.json)
    files <- filesOf blocksFolder
    withFolderOf regtestFiles $ \copy -> do
      cutFile (copy </> "blk00004.dat") 3300
      scan <- scanFolder 4 copy files
      scan.totals
        `shouldBe` withoutBlock240
          { failed =
              [ FailedBlock
                  { height = 240,
                    hash = "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0",
                    place = Place 4 3174 252,
                    failure = Refused (ScanError OutsideBuffer 0)
                  }
              ]
          }

  it "reports block 240, whose last 126 bytes the node has not written yet, as failed, and counts the others" $
    -- The node reserves space ahead with zero bytes, which it does not
    -- mask: so bytes 3,300 to 3,425 of blk00004.dat are set to zero
    withFolderOf regtestFiles $ \copy -> do
      zeroBytes (copy </> "blk00004.dat") 3300 3426
      scan <- scanFolder 4 copy =<< filesOf copy
      (scan.totals {failed = []}, map (.height) scan.totals.failed) `shouldBe` (withoutBlock240, [240])

-- | The totals of the 241 blocks of @chain.json@, heights 0 to 240.
chainTotals :: Totals
chainTotals =
  Totals
    { files = 5,
      -- len(c)
      blocks = 241,
      -- len(txs)
      txs = 530,
      -- sum(t["txid"] != t["wtxid"] for t in txs), and as many with
      -- t["weight"] != 4 * t["size"]
      witnessTxs = 386,
      -- sum(len(t["inputs"]) for t in txs): 836, and the 241 of the
      -- coinbases
      inputs = 1077,
      -- sum(len(t["outputs"]) for t in txs)
      outputs = 1343,
      -- sum(b["size"] for b in c)
      bytes = 232973,
      -- sum((b["weight"] - b["size"]) // 3 for b in c)
      baseBytes = 190608,
      -- sum(o["amount"] for t in txs for o in t["outputs"])
      amount = 1213453426824,
      failed = []
    }

-- | The totals of @chain.json@ without block 240: a coinbase with a
-- witness, one input and two outputs, of 252 bytes and a weight of 900,
-- which pays 2,500,000,000 satoshis.
withoutBlock240 :: Totals
withoutBlock240 =
  Totals
    { files = 5,
      blocks = 240,
      txs = 529,
      witnessTxs = 385,
      inputs = 1076,
      outputs = 1341,
      -- 232,973 - 252
      bytes = 232721,
      -- 190,608 - (900 - 252) / 3 = 190,608 - 216
      baseBytes = 190392,
      -- 1,213,453,426,824 - 2,500,000,000
      amount = 1210953426824,
      failed = []
    }

-- | The files of the regtest folder that a scan reads.
regtestFiles :: [FilePath]
regtestFiles = "xor.dat" : [fileName kind n | kind <- [BlockFile, UndoFile], n <- [0 .. 4]]

-- | The blocks of the main chain of a folder of the regtest network, by
-- file.
filesOf :: FilePath -> IO [FileBlocks]
filesOf path = do
  survey <- either (fail . show) pure =<< surveyFolder 4 =<< openBlocksFolder btcRegTest path
  pure (filesOfChain (bestChain survey.tree survey.pairing).chain)

-- | The scan of these files of a folder of the regtest network.
scanFolder :: Int -> FilePath -> [FileBlocks] -> IO FileScan
scanFolder workers path files = do
  folder <- openBlocksFolder btcRegTest path
  scanChain workers folder files (\_ _ -> pure ())

-- | Changes one bit of the byte at this offset of a file.
changeByte :: FilePath -> Int -> IO ()
changeByte path at = do
  bytes <- BS.readFile path
  BS.writeFile path (BS.take at bytes <> BS.singleton (BS.index bytes at `xor` 1) <> BS.drop (at + 1) bytes)

-- | Cuts a file to this size.
cutFile :: FilePath -> Int -> IO ()
cutFile path size = BS.writeFile path . BS.take size =<< BS.readFile path

-- | Sets the bytes of a file from an offset to the one before another to
-- zero.
zeroBytes :: FilePath -> Int -> Int -> IO ()
zeroBytes path from to = do
  bytes <- BS.readFile path
  BS.writeFile path (BS.take from bytes <> BS.replicate (to - from) 0 <> BS.drop to bytes)
