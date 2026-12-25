{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | What a scan with records of the blocks of the regtest node must give,
-- whoever scans: the reference in Haskell and the kernel in C each run
-- these cases, so that neither stands on the other.
--
-- Every expected value is the node's own, from @chain.json@ and
-- @stale.json@, or is written out here from those files. The address key
-- of a script is the start of its SHA-256 by crypton, which is not the
-- hash of the kernel, and the node says which scripts have an address.
-- The groups of undo entries, of 'recordGroupSize' entries, are written
-- out from a walk of the undo files in Python, with a CRC-32C computed
-- bit by bit, which share no code with the indexer.
-- @test\/data\/regtest\/README.md@ says where each case is.
module Haskoin.Indexer.Scan.RecordCases
  ( Asked (..),
    atIndex,
    RecordScanner,
    recordGroupSize,
    recordsAgainstTheNode,
    tokensAgainstTheNode,
    loadAsked,
    loadAskedFrom,
    askedAt,
    referenceRecords,
    kernelRecords,
    keyOf,
  )
where

import Control.Monad (forM_)
import Crypto.Hash (SHA256 (..), hashWith)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (toShort)
import Data.Function ((&))
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Crypto.Hash (Hash256)
import Haskoin.Indexer.Hex (blockHash, hex)
import Haskoin.Indexer.Kernel.Scan (BlockPlace (..), ScanError)
import Haskoin.Indexer.Kernel.ScanRecords (BlockJob (..), UndoPlace (..), addressKinds, scanBlockRecords)
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Scan.BuildRecord
import Haskoin.Indexer.Scan.Reference (scanRecords)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Network)
import Test.Hspec

-- | What a scan with records is asked: a block, its undo record, and what
-- the map of the chain says of the block.
data Asked = Asked
  { -- | the count of transactions that the block must have
    expectedTxs :: Int,
    blockHeight :: BlockHeight,
    -- | the number of the first transaction of the block
    firstNumber :: Int,
    -- | the hash of the block before
    parentHash :: BlockHash,
    -- | the merkle root of the header of the block
    headerRoot :: Hash256,
    -- | the bytes of the block
    blockBytes :: ByteString,
    -- | the undo data and its checksum, for a block that has an undo
    -- record
    undoRecord :: Maybe ByteString
  }
  deriving (Show)

-- | A scan with records on the regtest network, or 'Nothing' when the
-- scanner refuses the block.
type RecordScanner = Asked -> Maybe BlockRecords

-- | The count of undo entries of a group in the scans of these cases: 3,
-- so that the 255 entries of block 131 make many groups, and its last
-- group has fewer.
recordGroupSize :: Int
recordGroupSize = 3

-- | The scan of the reference in Haskell, on a network.
referenceRecords :: (KnownNetwork n) => Network n -> Asked -> Either String BlockRecords
referenceRecords network asked =
  scanRecords network recordGroupSize asked.expectedTxs asked.blockHeight asked.firstNumber asked.parentHash asked.headerRoot asked.blockBytes asked.undoRecord

-- | The scan of the kernel in C, on a network: of the block and of the
-- undo record alone, each from its first byte. The undo data is the
-- record without the 32 bytes of its checksum.
kernelRecords :: Network n -> Asked -> Either ScanError BlockRecords
kernelRecords network asked =
  scanBlockRecords (addressKinds network) recordGroupSize job asked.blockBytes (fromMaybe BS.empty asked.undoRecord)
  where
    job =
      BlockJob
        { block = BlockPlace 0 (BS.length asked.blockBytes) asked.expectedTxs,
          undo = (\record -> UndoPlace 0 (BS.length record - 32)) <$> asked.undoRecord,
          height = asked.blockHeight,
          firstTx = asked.firstNumber,
          previous = asked.parentHash,
          merkleRoot = asked.headerRoot
        }

-- | The cases of the regtest data, for one scanner.
recordsAgainstTheNode :: RecordScanner -> Spec
recordsAgainstTheNode scan = do
  describe "on each of the 247 blocks of the regtest node that are, or were, in the chain" $ do
    it "starts the first transaction after the header and the count, and each other one where the one before ends" $
      everyBlock scan $ \node _ scanned ->
        -- The count of transactions takes 1 byte below 253, and 3 bytes
        -- for the 256 of block 131
        let first = 80 + (if node.txCount < 253 then 1 else 3)
         in map (.offset) (VS.toList scanned.txPlaces)
              `shouldBe` map fromIntegral (init (scanl (+) first (map (.size) node.transactions)))
    it "gives each transaction the count of the outputs of the block before it" $
      everyBlock scan $ \node _ scanned ->
        map (.firstOutput) (VS.toList scanned.txPlaces)
          `shouldBe` map fromIntegral (init (scanl (+) 0 (map (length . (.outputs)) node.transactions)))
    it "gives each transaction the first 8 bytes of the id that the node gives" $
      everyBlock scan $ \node _ scanned ->
        VS.toList scanned.txIds `shouldBe` map (idPrefix . (.txid)) node.transactions
    it "gives each transaction the whole id that the node gives, in the reverse order of the bytes that the node prints" $
      everyBlock scan $ \node _ scanned ->
        VS.toList scanned.wholeIds `shouldBe` map (WholeId . toShort . BS.reverse . hex . (.txid)) node.transactions
    it "gives each input but the one of the coinbase a spend record: the output that it spends, the height that the node gives for that output, the number of the transaction and the index of the input" $
      everyBlock scan $ \node asked scanned ->
        VS.toList scanned.spends
          `shouldBe` [ SpendRecord (idPrefix txid) (fromIntegral spent.height) (fromIntegral vout) number input
                     | (number, tx) <- numbered asked node,
                       (input, NodeInput {txid = Just txid, vout = Just vout, prevout = Just spent}) <- zip [0 ..] tx.inputs
                     ]
    it "gives a funding record to each output that the node gives an address, and to no other, with its rank among the outputs of its block, and its index in its transaction in its amount" $
      everyBlock scan $ \node asked scanned ->
        VS.toList scanned.fundings
          `shouldBe` [ FundingRecord (keyOf output.script) number position (output.amount & atIndex index)
                     | (position, (number, index, output)) <- zip [0 ..] [(number, index, output) | (number, tx) <- numbered asked node, (index, output) <- zip [0 ..] tx.outputs],
                       Just _ <- [output.address]
                     ]
    it "gives a transaction a history record for each address that it spends from, as the node gives them, in the order of its inputs, and for no other" $ do
      outputs <- loadOutputs
      everyBlock scan $ \node asked scanned ->
        -- An address that comes back after many others has another record
        nub (VS.toList scanned.histories)
          `shouldBe` nub
            [ HistoryRecord (keyOf spent.script) number
            | (number, tx) <- numbered asked node,
              NodeInput {txid = Just txid, vout = Just vout} <- tx.inputs,
              let spent = outputs Map.! (txid, vout),
              Just _ <- [spent.address]
            ]
    it "never gives a transaction a history record that is one of the 8 before it" $
      everyBlock scan $ \_ _ scanned -> do
        let histories = VS.toList scanned.histories
        [history | (rank, history) <- zip [0 ..] histories, history `elem` take 8 (drop (rank - 8) (take rank histories))] `shouldBe` []
    it "gives each block the sum of the fees that the node gives for its transactions" $
      everyBlock scan $ \node _ scanned ->
        scanned.totals.fees `shouldBe` sum [fee | NodeTx {fee = Just fee} <- node.transactions]
    it "gives each block the sum of the amounts of its outputs" $
      everyBlock scan $ \node _ scanned ->
        scanned.totals.amount `shouldBe` sum [output.amount | tx <- node.transactions, output <- tx.outputs]
    it "gives each block the weight that the node gives: three times its size without the witness, plus its size" $
      everyBlock scan $ \node asked scanned ->
        Just (3 * scanned.totals.baseSize + BS.length asked.blockBytes) `shouldBe` node.weight
    it "counts the transactions of each block, and those whose two ids differ: they have a witness" $
      everyBlock scan $ \node _ scanned ->
        (scanned.totals.txCount, scanned.totals.witnessTxCount)
          `shouldBe` (length node.transactions, length [() | tx <- node.transactions, Just tx.txid /= tx.wtxid])
    it "counts the inputs and the outputs of each block" $
      everyBlock scan $ \node _ scanned ->
        (scanned.totals.inputCount, scanned.totals.outputCount)
          `shouldBe` (sum (map (length . (.inputs)) node.transactions), sum (map (length . (.outputs)) node.transactions))
    it "counts the records of each kind that it gives for each block" $
      everyBlock scan $ \_ _ scanned ->
        (scanned.totals.spendCount, scanned.totals.fundingCount, scanned.totals.historyCount)
          `shouldBe` (VS.length scanned.spends, VS.length scanned.fundings, VS.length scanned.histories)
    it "gives each block a group of undo entries for every 3 transactions but the coinbase, and one for those left" $
      everyBlock scan $ \node _ scanned ->
        VS.length scanned.undoGroups `shouldBe` (length node.transactions - 1 + 2) `div` 3

  describe "on the cases of the regtest data" $ do
    it "gives the first block of regtest, which has no undo record, one transaction and no other record: its output pays to a public key" $ do
      asked <- askedAt 0
      scan asked
        `shouldBe` Just
          BlockRecords
            { -- 80 bytes of header, 1 of count, 204 of transaction
              totals = BlockResult {amount = 5000000000, fees = 0, baseSize = 285, txCount = 1, witnessTxCount = 0, inputCount = 1, outputCount = 1, spendCount = 0, fundingCount = 0, historyCount = 0, minted = 5000000000},
              txPlaces = VS.fromList [TxPlace 81 0],
              -- The id is 4a5e1e4b...4b1e5e4a as the node prints it,
              -- which is the reverse of its bytes
              txIds = VS.fromList ["3ba3edfd7a7b12b2"],
              wholeIds = VS.fromList ["3ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4a"],
              spends = VS.empty,
              fundings = VS.empty,
              histories = VS.empty,
              undoGroups = VS.empty
            }
    it "gives block 121 the records of its two transactions, numbers 121 and 122 of the chain" $ do
      asked <- askedAt 121
      scan asked
        `shouldBe` Just
          BlockRecords
            { -- The amount is 50 coins of the coinbase, and 50 coins less
              -- a fee of 10,000. The size is 81 + 87 + 407.
              totals = BlockResult {amount = 9999990000, fees = 10000, baseSize = 575, txCount = 2, witnessTxCount = 0, inputCount = 2, outputCount = 7, spendCount = 1, fundingCount = 4, historyCount = 1, minted = 5000000000},
              -- The coinbase has 87 bytes and one output
              txPlaces = VS.fromList [TxPlace 81 0, TxPlace 168 1],
              txIds = VS.fromList ["e2338321079e23a5", "81ddd31c3061f5ff"],
              -- The ids 7ac5da97...218333e2 and 97f612f2...1cd3dd81 as the
              -- node prints them (chain.json), reversed
              wholeIds =
                VS.fromList
                  [ "e2338321079e23a5786c4827c153114c16b795510650d807d996d13a97dac57a",
                    "81ddd31c3061f5ff5b8e9a80eb698a2515aa1fbbfbeca155606a1bbef212f697"
                  ],
              -- Output 0 of the coinbase of block 1
              spends = VS.fromList [SpendRecord "a91df09c9aacb4d6" 1 0 122 0],
              -- Outputs 1, 2 and 3 of transaction 122 pay to a public
              -- key, to nobody and to a bare multisig script. The
              -- coinbase has one output, at position 0 of the block, so
              -- outputs 0, 4 and 5 of transaction 122 are at positions
              -- 1, 5 and 6.
              fundings =
                VS.fromList
                  [ FundingRecord "25789d94d149e1744e764691" 121 0 (5000000000 & atIndex 0),
                    FundingRecord "046351c919a81ecf8b96ffc8" 122 1 (1000000000 & atIndex 0),
                    FundingRecord "baf3e6018197507338ce2272" 122 5 (200000000 & atIndex 4),
                    FundingRecord "25789d94d149e1744e764691" 122 6 (3549990000 & atIndex 5)
                  ],
              histories = VS.fromList [HistoryRecord "25789d94d149e1744e764691" 122],
              -- Its one entry, after the count of 1 byte, to the end of
              -- the 26 bytes of undo data
              undoGroups = VS.fromList [UndoGroup 1 0x00a4f14d]
            }
    it "gives an output that its own block made the height of that block: three of the four that block 127 spends" $ do
      -- Transactions 141 to 144 of the chain. Transaction 143 spends
      -- output 0 of transaction 142, and transaction 144 spends output 0
      -- of 143 by its input 0 and output 1 of 142 by its input 1.
      Just scanned <- scan <$> askedAt 127
      VS.toList scanned.spends
        `shouldBe` [ SpendRecord "99ffe6fd59565bfe" 21 0 142 0,
                     SpendRecord "f697acc97c05d5b2" 127 0 143 0,
                     SpendRecord "ee8f04151c41ae6b" 127 0 144 0,
                     SpendRecord "f697acc97c05d5b2" 127 1 144 1
                   ]
    it "gives no history record to the input of block 127 that spends an output that pays to a public key" $ do
      -- The first input of transaction 144
      Just scanned <- scan <$> askedAt 127
      VS.toList scanned.histories
        `shouldBe` [ HistoryRecord "208bacab984bfad4563a3242" 142,
                     HistoryRecord "81b2b2708d8abf16b0fb9ac7" 143,
                     HistoryRecord "25789d94d149e1744e764691" 144
                   ]
    it "cuts the 255 undo entries of block 131 into 85 groups of 3, each from where the one before ends, the first after the count of 3 bytes" $ do
      Just scanned <- scan <$> askedAt 131
      -- 255 = 85 × 3. The last group ends with the 7,649 bytes of the
      -- undo data.
      (take 4 (VS.toList scanned.undoGroups), VS.last scanned.undoGroups, VS.length scanned.undoGroups)
        `shouldBe` ([UndoGroup 3 0x2283f51f, UndoGroup 91 0x4b549b79, UndoGroup 180 0xd8effa92, UndoGroup 271 0xb38f9d7e], UndoGroup 7558 0xc58a1c28, 85)
    it "sums the fees of the three transactions of block 127 that pay 10,000 satoshis each" $ do
      Just scanned <- scan <$> askedAt 127
      scanned.totals.fees `shouldBe` 30000
    it "gives one history record for the four inputs of tx 1 of block 204: three spend an output that pays to a public key, which the undo data has in forms 2, 4 and 5" $ do
      Just scanned <- scan <$> askedAt 204
      (VS.toList scanned.spends, VS.toList scanned.histories)
        `shouldBe` ( [ SpendRecord "f6de415fd3def450" 70 0 483 0,
                       SpendRecord "dfcdac8a3dd27d39" 71 0 483 1,
                       SpendRecord "b398b00a9f0af7af" 123 0 483 2,
                       SpendRecord "cd1c7d254ec0328e" 123 0 483 3
                     ],
                     [HistoryRecord "d348adb1a5aab5aa8c20b815" 483]
                   )
    it "gives a funding record to 11 of the first 19 outputs of tx 1 of block 126, one of each kind of script: those that have an address" $ do
      -- Transaction 140 of the chain. Outputs 4 to 7 pay to a public key,
      -- 11 and 13 are bare multisig scripts, and 12 and 16 are not
      -- standard. Output 14 is a pay-to-anchor script and output 15 a
      -- witness program of version 2: both have an address. The coinbase
      -- of the block has two outputs, so output N is at position N + 2
      -- of the block, and the first 19 outputs end before position 21.
      Just scanned <- scan <$> askedAt 126
      [funding | funding <- VS.toList scanned.fundings, funding.tx == 140, funding.position < 21]
        `shouldBe` [ FundingRecord "25789d94d149e1744e764691" 140 2 (0 & atIndex 0),
                     FundingRecord "7958612b3d0f7ce16857014c" 140 3 (1 & atIndex 1),
                     FundingRecord "baf3e6018197507338ce2272" 140 4 (10 & atIndex 2),
                     FundingRecord "208bacab984bfad4563a3242" 140 5 (100 & atIndex 3),
                     FundingRecord "81b2b2708d8abf16b0fb9ac7" 140 10 (10000000 & atIndex 8),
                     FundingRecord "d348adb1a5aab5aa8c20b815" 140 11 (100000000 & atIndex 9),
                     FundingRecord "5d323a2d04f7e73e5df2df98" 140 12 (1000000000 & atIndex 10),
                     FundingRecord "a6fe0f77b8f1ea889782e640" 140 16 (546 & atIndex 14),
                     FundingRecord "a1ef8cda689170360426a97d" 140 17 (200000000 & atIndex 15),
                     FundingRecord "4a2b680cbe48804e84277348" 140 19 (2500000000 & atIndex 17),
                     FundingRecord "eb0aa8f67bbe40a743e0ece8" 140 20 (123456789 & atIndex 18)
                   ]
    it "gives 161 history records for the 280 inputs of tx 1 of block 130, which spend from 11 addresses in turn, and its fee of 54,321 satoshis" $ do
      Just scanned <- scan <$> askedAt 130
      (scanned.totals.spendCount, scanned.totals.historyCount, scanned.totals.fees) `shouldBe` (280, 161, 54321)
    it "gives one history record for the 255 inputs of tx 1 of block 209, which spend from one address" $ do
      Just scanned <- scan <$> askedAt 209
      (scanned.totals.spendCount, scanned.totals.historyCount) `shouldBe` (255, 1)
    it "gives the last of the 280 inputs of tx 1 of block 130, transaction 149, the index 279, past what 1 byte holds" $ do
      -- It spends output 280 of fd2fe552...8fd87402, of block 126
      Just scanned <- scan <$> askedAt 130
      VS.last scanned.spends `shouldBe` SpendRecord "0274d88f73655112" 126 280 149 279

-- | The transactions of a block with their numbers in the chain.
numbered :: Asked -> NodeBlock -> [(Word32, NodeTx)]
numbered asked node = zip [fromIntegral asked.firstNumber ..] node.transactions

-- | The first 8 bytes of an id, from the id as the node prints it: the
-- bytes of the hash in the reverse order.
idPrefix :: Text -> IdPrefix
idPrefix = IdPrefix . toShort . BS.take 8 . BS.reverse . hex

-- | The cases of the tokens of the Bitcoin Cash regtest data, for one
-- scanner on its network. @test\/data\/bch-regtest\/README.md@ says
-- where each case is. The node gives the kind of each locking script,
-- after the token prefix of the field when it holds tokens: a key hash
-- and a script hash of 20 or 32 bytes have an address, and no other kind.
tokensAgainstTheNode :: RecordScanner -> Spec
tokensAgainstTheNode scan = do
  describe "on each of the 134 blocks of the Bitcoin Cash regtest node that are, or were, in the chain" $ do
    it "gives a funding record to each output whose locking script pays to a key hash or to a script hash, with tokens or without, and to no other, with the key of the locking script, with its index in its transaction in its amount, and with the mark of bit 62 there when it holds tokens" $
      everyCashBlock scan $ \node asked scanned ->
        VS.toList scanned.fundings
          `shouldBe` [ FundingRecord (keyOf output.script) number position (maybe output.amount (const (output.amount + tokenMark)) output.tokenPrefix & atIndex index)
                     | (position, (number, index, output)) <- zip [0 ..] [(number, index, output) | (number, tx) <- numbered asked node, (index, output) <- zip [0 ..] tx.outputs],
                       hasAddress output.kind
                     ]
    it "gives a transaction a history record for each locking script that it spends from and that pays to a key hash or to a script hash, with tokens or without, and for no other" $ do
      outputs <- loadOutputsFrom cashRegtest
      everyCashBlock scan $ \node asked scanned ->
        nub (VS.toList scanned.histories)
          `shouldBe` nub
            [ HistoryRecord (keyOf spent.script) number
            | (number, tx) <- numbered asked node,
              NodeInput {txid = Just txid, vout = Just vout} <- tx.inputs,
              let spent = outputs Map.! (txid, vout),
              hasAddress spent.kind
            ]
  describe "on the cases of the tokens" $ do
    it "gives tx 1 of block 111, transaction 112, a marked funding record for its output of 1 token on a key hash, one for its change, and none for the fields ef00 and ef, nor for the forms of witness programs" $ do
      -- Block 111 has 111 blocks of one transaction below it. Its
      -- coinbase has one output, so output N of tx 1 is at position N + 1.
      -- Output 2 holds 1,000 satoshis and the token, output 7 is the
      -- change, and both pay to the key hash 78b86310...40bfee10.
      Just scanned <- scan . snd . (!! 111) <$> loadAskedFrom cashRegtest
      [funding | funding <- VS.toList scanned.fundings, funding.tx == 112]
        `shouldBe` [ -- 1,000 + 2^62 = 1,000 + 4,611,686,018,427,387,904
                     FundingRecord "3d66ea2c9b71fd4d3261e519" 112 3 (4611686018427388904 & atIndex 2),
                     FundingRecord "3d66ea2c9b71fd4d3261e519" 112 8 (14999984000 & atIndex 7)
                   ]
    it "gives block 118 the history records of the locking scripts of the outputs of tokens that it spends, on key hashes, on a script hash and on P2SH32 scripts, and none for the one on OP_TRUE" $ do
      -- Transactions 134 to 139. Every input of the block spends an
      -- output of tokens but input 1 of tx 1, transaction 134, which
      -- spends 199.9999 coins on the key hash 78b86310.... Tx 1 and input
      -- 1 of tx 6 spend the P2SH32 script aa20 2e279821...; the other key
      -- hash is ca8060...; tx 3 spends the script hash 3471010f..., and
      -- tx 5, transaction 138, the token output on OP_TRUE.
      Just scanned <- scan . snd . (!! 118) <$> loadAskedFrom cashRegtest
      VS.toList scanned.histories
        `shouldBe` [ HistoryRecord "d909e191c98289c31abffe9e" 134,
                     HistoryRecord "3d66ea2c9b71fd4d3261e519" 134,
                     HistoryRecord "68e77f5f0b3aefde76765c92" 135,
                     HistoryRecord "669266d265776f1553da8f72" 136,
                     HistoryRecord "3d66ea2c9b71fd4d3261e519" 137,
                     HistoryRecord "68e77f5f0b3aefde76765c92" 137,
                     HistoryRecord "3d66ea2c9b71fd4d3261e519" 139,
                     HistoryRecord "d909e191c98289c31abffe9e" 139
                   ]
  where
    hasAddress kind = kind `elem` ["pubkeyhash", "scripthash"]
    -- The mark of an output with tokens in the amount of its funding
    -- record: bit 62, 2^62
    tokenMark = 4611686018427387904

-- | The amount of a record of an output, from the amount and the index of
-- the output in its transaction, which is below 2,047: the index plus one
-- is in bits 51 to 61, and 2^51 = 2,251,799,813,685,248.
atIndex :: Word32 -> Word64 -> Word64
atIndex index amount = amount + (fromIntegral index + 1) * 2251799813685248

-- | The address key of a script from its hex: the first 12 bytes of its
-- SHA-256 by crypton, which shows a digest as its hex.
keyOf :: Text -> AddressKey
keyOf script = fromString (take 24 (show (hashWith SHA256 (hex script))))

-- | Every output of the blocks of @chain.json@ and of @stale.json@, by
-- the id of its transaction and its index.
loadOutputs :: IO (Map (Text, Int) NodeOutput)
loadOutputs = loadOutputsFrom bitcoinRegtest

-- | 'loadOutputs' of the data of a node.
loadOutputsFrom :: Fixture n -> IO (Map (Text, Int) NodeOutput)
loadOutputsFrom fixture = do
  described <- loadChainAndStaleFrom fixture
  pure (Map.fromList [((tx.txid, index), output) | node <- described, tx <- node.transactions, (index, output) <- zip [0 ..] tx.outputs])

-- | What a scan is asked for each block of the main chain, and for each
-- of the 6 stale blocks that the node connected, which have an undo
-- record: 247 blocks, each with what the node says of it.
--
-- The number of the first transaction of a block is the count of the
-- transactions of the main chain below its height.
loadAsked :: IO [(NodeBlock, Asked)]
loadAsked = loadAskedFrom bitcoinRegtest

-- | 'loadAsked' of the data of a node.
loadAskedFrom :: Fixture n -> IO [(NodeBlock, Asked)]
loadAskedFrom fixture = do
  chain <- loadChainFrom fixture
  stale <- loadStaleFrom fixture
  blocks <- loadBlocksFrom fixture
  undo <- loadUndoRecordsFrom fixture
  let firstTxs = scanl (+) 0 (map (.txCount) chain)
      asked node =
        Asked
          { expectedTxs = node.txCount,
            blockHeight = fromIntegral node.height,
            firstNumber = firstTxs !! node.height,
            parentHash = blockHash (fromMaybe (T.replicate 64 "0") node.previous),
            -- The root is bytes 36 to 67 of the 80 bytes of the header
            headerRoot = fromString (T.unpack (T.take 64 (T.drop 72 node.header))),
            blockBytes = blocks Map.! node.hash,
            undoRecord = Map.lookup node.hash undo
          }
  pure [(node, asked node) | node <- chain <> [node | node <- stale, Map.member node.hash undo]]

-- | What a scan is asked for the block of the main chain at this height.
askedAt :: Int -> IO Asked
askedAt height = do
  asked <- loadAsked
  pure (snd (asked !! height))

-- | Runs a check on each block of 'loadAsked': what the node says of the
-- block, what the scan is asked, and its records.
everyBlock :: RecordScanner -> (NodeBlock -> Asked -> BlockRecords -> Expectation) -> Expectation
everyBlock = everyBlockOf bitcoinRegtest 247

-- | 'everyBlock' on the Bitcoin Cash regtest data: the 131 blocks of its
-- chain and the 3 stale blocks that the node connected.
everyCashBlock :: RecordScanner -> (NodeBlock -> Asked -> BlockRecords -> Expectation) -> Expectation
everyCashBlock = everyBlockOf cashRegtest 134

-- | 'everyBlock' on the data of a node, which has so many blocks to scan.
everyBlockOf :: Fixture n -> Int -> RecordScanner -> (NodeBlock -> Asked -> BlockRecords -> Expectation) -> Expectation
everyBlockOf fixture count scan check = do
  asked <- loadAskedFrom fixture
  length asked `shouldBe` count
  forM_ asked $ \(node, one) ->
    case scan one of
      Just scanned -> check node one scanned
      Nothing -> expectationFailure ("the block " <> show node.hash <> " is refused")
