{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | Blocks made in the test, for the cases of wallet mode that the
-- regtest fixtures do not hold: a payment past the window, a key that the
-- seen set holds, a reorganisation below a fold. A block is made of
-- transactions that pay names: a name stands for an address, whose
-- script is a pay to public key hash of the first 20 bytes of the
-- SHA-256 of the name. The block comes with the spent outputs that the
-- REST interface of a node would give for it, and is checked as wallet
-- mode checks the answers of a node.
module Haskoin.Indexer.Wallet.MadeChain
  ( -- * Names
    scriptOf,
    keyOfName,
    addressOfName,
    tokenPrefix,

    -- * Transactions
    coinbaseOf,
    spending,
    outpointsOf,
    Coin,
    paymentBlocks,

    -- * Blocks
    Made (..),
    madeBlock,
    madeChain,
    genesisPrev,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Serialize (encode, putWord32le, putWord64le, runPut)
import Data.Serialize qualified
import Data.Word (Word32, Word64)
import Control.Monad (replicateM)
import Haskoin.Address (Address, scriptToAddressBS)
import Haskoin.Block.Common (Block (..), BlockHash, BlockHeader (..), headerHash)
import Haskoin.Block.Merkle (buildMerkleRoot)
import Haskoin.Crypto.Hash (sha256)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, outputKey)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock, checkBlock, describeBlockFailure)
import Haskoin.Network.Common (VarInt (..))
import Haskoin.Network.Data (Network)
import Test.QuickCheck (Gen, chooseInt, elements)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxIn (..), TxOut (..), txHash)

-- | The script of a name: a pay to public key hash.
scriptOf :: String -> ByteString
scriptOf name = BS.concat [BS.pack [0x76, 0xa9, 0x14], BS.take 20 (encode (sha256 (BC.pack name))), BS.pack [0x88, 0xac]]

-- | The address key of a name.
keyOfName :: AddressKinds -> String -> AddressKey
keyOfName kinds name = maybe (error ("no key for " <> name)) fst (outputKey kinds (scriptOf name))

-- | The address of a name.
addressOfName :: Network -> String -> Address
addressOfName network name = either error id (scriptToAddressBS network (scriptOf name))

-- | The token prefix of Bitcoin Cash of 1 fungible token of the category
-- 11...11, for the script field of an output with tokens: the byte @ef@,
-- the 32 bytes of the category, the bit field @10@ (an amount, no NFT),
-- and the amount 1 in one byte.
tokenPrefix :: ByteString
tokenPrefix = BS.pack ([0xef] <> replicate 32 0x11 <> [0x10, 0x01])

-- | The coinbase of a block at a height, with a tag, which pays a name:
-- the height and the tag in its script make each one its own, also in
-- a rival block at the same height.
coinbaseOf :: Int -> Word32 -> String -> Word64 -> Tx
coinbaseOf height tag name value =
  Tx
    { version = 1,
      inputs = [TxIn {outpoint = OutPoint {hash = nullHash, index = maxBound}, script = runPut (putWord64le (fromIntegral height) >> putWord32le tag), sequence = maxBound}],
      outputs = [TxOut {value, script = scriptOf name}],
      witness = [],
      locktime = 0
    }
  where
    nullHash = either error id (Data.Serialize.decode (BS.replicate 32 0))

-- | A transaction that spends outputs and pays names.
spending :: [OutPoint] -> [(String, Word64)] -> Tx
spending outpoints paid =
  Tx
    { version = 2,
      inputs = [TxIn {outpoint, script = BS.empty, sequence = maxBound} | outpoint <- outpoints],
      outputs = [TxOut {value, script = scriptOf name} | (name, value) <- paid],
      witness = [],
      locktime = 0
    }

-- | The outputs of transactions, by their outpoints.
outpointsOf :: [Tx] -> Map OutPoint TxOut
outpointsOf txs = Map.fromList [(OutPoint {hash = txHash tx, index}, output) | tx <- txs, (index, output) <- zip [0 ..] tx.outputs]

-- | A block made in the test: its hash, and the block checked as wallet
-- mode checks what a node sends.
data Made = Made
  { hash :: BlockHash,
    checked :: CheckedBlock
  }

-- | The parent of the first block of a made chain.
genesisPrev :: BlockHash
genesisPrev = either error id (Data.Serialize.decode (BS.replicate 32 0))

-- | A block on a parent, with a number of its own (which makes rival
-- blocks differ) and its transactions, the coinbase first, given the
-- outputs that its inputs spend.
madeBlock :: AddressKinds -> Map OutPoint TxOut -> BlockHash -> Word32 -> [Tx] -> Made
madeBlock kinds spendable prev nonce txs =
  Made {hash, checked = either (error . describeBlockFailure) id (checkBlock kinds hash bytes spent)}
  where
    header = BlockHeader {version = 0x20000000, prev, merkle = either error id (buildMerkleRoot (map txHash txs)), timestamp = 1700000000 + nonce, bits = 0x207fffff, nonce}
    hash = headerHash header
    bytes = encode Block {header, txs}
    -- The spent outputs: none for the coinbase
    spent = runPut $ do
      putVarInt (length txs)
      putVarInt 0
      mapM_ (\tx -> putVarInt (length tx.inputs) >> mapM_ (spentOutput . (.outpoint)) tx.inputs) (drop 1 txs)
    spentOutput outpoint = Data.Serialize.put (fromMaybe (error ("no output " <> show outpoint)) (Map.lookup outpoint spendable))
    putVarInt = Data.Serialize.put . VarInt . fromIntegral

-- | Blocks on a parent, one after the other from a height, each with a
-- number of its own: each block may spend the outputs of the blocks
-- before it and of the transactions before it in the block, and those of
-- a map of outputs.
madeChain :: AddressKinds -> Map OutPoint TxOut -> BlockHash -> Int -> Word32 -> [[Tx]] -> [Made]
madeChain kinds before prev height salt blocks = go prev (zip [height ..] blocks)
  where
    spendable = outpointsOf (concat blocks) <> before
    go _ [] = []
    go parent ((h, txs) : rest) =
      let made = madeBlock kinds spendable parent (fromIntegral h * 1000 + salt) txs
       in made : go made.hash rest

-- | An output that a block may spend, with its amount.
type Coin = (OutPoint, Word64)

-- | Blocks from a height, each with a coinbase of 50 coins to one of the
-- names and up to two transactions that spend one or two coins of the
-- blocks before or of the transaction before, and pay one to three of
-- the names: the blocks, and the coins after them. The tag goes into
-- each coinbase, so that rival blocks differ.
paymentBlocks :: [String] -> Word32 -> Int -> [Coin] -> Int -> Gen ([[Tx]], [Coin])
paymentBlocks names tag height coins count
  | count <= 0 = pure ([], coins)
  | otherwise = do
      paid <- elements names
      let coinbase = coinbaseOf height tag paid 5000000000
      spends <- chooseInt (0, 2)
      (txs, coins') <- spendsFrom spends coins []
      (rest, final) <- paymentBlocks names tag (height + 1) (coins' <> coinsOf coinbase) (count - 1)
      pure ((coinbase : txs) : rest, final)
  where
    spendsFrom :: Int -> [Coin] -> [Tx] -> Gen ([Tx], [Coin])
    spendsFrom 0 left made = pure (reverse made, left)
    spendsFrom n left made
      | null left = pure (reverse made, left)
      | otherwise = do
          inputs <- chooseInt (1, min 2 (length left))
          picks <- pickFrom inputs left
          outputs <- chooseInt (1, 3)
          payees <- replicateM outputs (elements names)
          let total = sum (map snd picks) - 1000
              share = total `div` fromIntegral outputs
              tx = spending (map fst picks) [(payee, share) | payee <- payees]
              left' = [coin | coin <- left, fst coin `notElem` map fst picks] <> coinsOf tx
          spendsFrom (n - 1) left' (tx : made)
    pickFrom :: Int -> [Coin] -> Gen [Coin]
    pickFrom 0 _ = pure []
    pickFrom n left = do
      at <- chooseInt (0, length left - 1)
      case splitAt at left of
        (before, picked : after) -> (picked :) <$> pickFrom (n - 1) (before <> after)
        _ -> pure []
    coinsOf tx = [(outpoint, output.value) | (outpoint, output) <- Map.toList (outpointsOf [tx])]
