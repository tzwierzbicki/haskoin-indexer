{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The transactions and blocks of Bitcoin Cash that a trial builds
-- itself, on haskoin-core's types: Bitcoin Cash Node has no
-- @generateblock@, so the trial puts in each block the transactions that
-- it asks for, in the order of their ids after the coinbase, as Bitcoin
-- Cash demands, and finds the proof of work of regtest.
--
-- The generator of the test data ("Trial.Cash.TestData") builds its
-- blocks with it too: a change here that moves one byte changes the test
-- data.
module Trial.Cash.Tx
  ( -- * Rules of the chain
    upgrade9Height,
    coinSatoshis,
    firstBlockTime,
    blockInterval,
    coinbaseMaturity,
    fee,

    -- * Scripts
    push,
    multisigScript,
    opTrue,
    opReturn,
    opDrop,
    opChecksig,

    -- * Tokens
    tokenPrefix,
    tokenJson,
    sha256Bytes,

    -- * Transactions and blocks
    CashTx,
    CashBlock,
    txid,
    txHex,
    txSize,
    parseTx,
    parseBlock,
    blockBytes,
    blockId,
    previousId,
    buildBlock,
  )
where

import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (decode, encode)
import Data.Bytewise.Json (Value (..), object, (.=))
import Data.List (find, sortOn)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word8)
import Haskoin.Block.Common (Block (..), BlockHash (..), BlockHeader (..), blockHashToHex, headerHash, hexToBlockHash)
import Haskoin.Block.Merkle (buildMerkleRoot)
import Haskoin.Crypto.Hash (sha256)
import Haskoin.Network.Data (Net (..))
import Haskoin.Script.CashToken (NFToken (..), TokenCapability (..), TokenData (..), encodeTokenPrefix)
import Haskoin.Transaction.Common
  ( OutPoint (..),
    Satoshi (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    decodeLegacyTx,
    finalSequence,
    noLockTime,
    txHash,
    txHashToHex,
  )
import Haskoin.Util (bsToInteger, encodeHex)

-- | The last block of the rules from before CashTokens; the next one is
-- the first with tokens and P2SH32 (@-upgrade9activationheight@).
upgrade9Height :: Int
upgrade9Height = 115

-- | The satoshis of a coin.
coinSatoshis :: Integer
coinSatoshis = 100000000

-- | The clock of the chain of the test data starts here.
firstBlockTime :: Integer
firstBlockTime = 1750000000

-- | The seconds between two blocks of the test data.
blockInterval :: Integer
blockInterval = 600

-- | The blocks after which a coinbase may be spent.
coinbaseMaturity :: Int
coinbaseMaturity = 100

-- | What a transaction of the test data leaves to its block, in satoshis.
fee :: Integer
fee = 10000

-- | The blocks between two halvings of the subsidy on regtest.
halvingInterval :: Int
halvingInterval = 150

-- | The smallest transaction that the node takes before CashTokens.
minTxSize :: Int
minTxSize = 100

-- | The target of the proof of work of @nBits@ 0x207fffff.
regtestTarget :: Integer
regtestTarget = 0x7fffff * 2 ^ (8 * (0x20 - 3) :: Int)

-- | Opcodes.
opTrue, opReturn, opDrop, opChecksig, opCheckmultisig :: ByteString
opTrue = "\x51"
opReturn = "\x6a"
opDrop = "\x75"
opChecksig = "\xac"
opCheckmultisig = "\xae"

-- | The script that pushes data on the stack.
push :: ByteString -> ByteString
push bytes
  | n < 0x4c = B.cons (fromIntegral n) bytes
  | n <= 0xff = B.pack [0x4c, fromIntegral n] <> bytes
  | otherwise = B.pack [0x4d, fromIntegral n, fromIntegral (n `shiftR` 8)] <> bytes
  where
    n = B.length bytes

-- | OP_1 to OP_16.
smallNumber :: Int -> ByteString
smallNumber n = B.singleton (0x50 + fromIntegral n)

-- | A script of a multisig of so many keys needed of these.
multisigScript :: Int -> [ByteString] -> ByteString
multisigScript needed keys = smallNumber needed <> B.concat (map push keys) <> smallNumber (length keys) <> opCheckmultisig

-- | The bytes that come before the locking script in the script field of an
-- output with tokens.
tokenPrefix :: TokenData -> ByteString
tokenPrefix token = fromMaybe (error ("tokens that no output may hold: " <> show token)) (encodeTokenPrefix token)

-- | Tokens as the node describes them, for @signrawtransactionwithkey@.
tokenJson :: TokenData -> Value
tokenJson token =
  object $
    ["category" .= txHashToHex token.category, "amount" .= T.pack (show token.amount)]
      <> [ "nft" .= object ["capability" .= capabilityName nft.capability, "commitment" .= encodeHex nft.commitment]
         | Just nft <- [token.nft]
         ]
  where
    capabilityName = \case
      NoCapability -> "none" :: Text
      MutableCapability -> "mutable"
      MintingCapability -> "minting"

-- | A transaction of the chain of a trial: regtest of Bitcoin Cash.
type CashTx = Tx 'BchRegTest

-- | A block of the chain of a trial: regtest of Bitcoin Cash.
type CashBlock = Block 'BchRegTest

-- | The SHA-256 of bytes, as bytes.
sha256Bytes :: ByteString -> ByteString
sha256Bytes = encode . sha256

-- | The id of a transaction, as the node prints it.
txid :: CashTx -> Text
txid = txHashToHex . txHash

-- | A transaction in hex, as the RPC takes it.
txHex :: CashTx -> Text
txHex = encodeHex . encode

-- | The size of a transaction, in bytes.
txSize :: CashTx -> Integer
txSize = toInteger . B.length . encode

-- | A transaction of Bitcoin Cash from its bytes.
parseTx :: ByteString -> CashTx
parseTx = either (error . ("not a transaction: " <>)) id . decodeLegacyTx

-- | A block from its bytes.
parseBlock :: ByteString -> CashBlock
parseBlock = either (error . ("not a block: " <>)) id . decode

-- | The bytes of a block.
blockBytes :: CashBlock -> ByteString
blockBytes = encode

-- | The hash of a block, as the node prints it.
blockId :: CashBlock -> Text
blockId block = blockHashToHex (headerHash block.header)

-- | The hash of the block before a block.
previousId :: CashBlock -> Text
previousId block = blockHashToHex block.header.prev

-- | The coinbase of a block at a height that pays the subsidy to a
-- script. Its input script names the height, as BIP 34 asks (regtest does
-- not), so that no two coinbases have the same id, and it is padded to
-- the smallest size of a transaction that the node takes.
coinbaseTx :: Int -> ByteString -> CashTx
coinbaseTx height script = if short > 0 then withSig (base <> push (B.replicate (max (short - 1) 1) 0)) else plain
  where
    subsidy = (50 * coinSatoshis) `div` (2 ^ (height `div` halvingInterval))
    base = push (encode32 (fromIntegral height)) <> push "haskoin-indexer"
    withSig sig =
      Tx
        { version = 1,
          inputs =
            [ TxIn
                { outpoint = OutPoint {hash = TxHash (zeroHash), index = 0xffffffff},
                  script = sig,
                  sequence = finalSequence
                }
            ],
          outputs = [TxOut {value = Satoshi (fromInteger subsidy), script}],
          witness = [],
          locktime = noLockTime
        }
    plain = withSig base
    short = minTxSize - B.length (encode plain)
    zeroHash = either error id (decode (B.replicate 32 0))
    encode32 :: Word32 -> ByteString
    encode32 w = B.pack [fromIntegral (w `shiftR` s) :: Word8 | s <- [0, 8, 16, 24]]

-- | A block on a previous one, at a height and a time, whose coinbase
-- pays a script, with these transactions after it in the order of their
-- ids, and the first nonce that meets the target of regtest.
buildBlock :: Text -> Int -> Integer -> ByteString -> [CashTx] -> CashBlock
buildBlock previous height time coinbaseScript txs = Block {header = mined, txs = ordered}
  where
    ordered = coinbaseTx height coinbaseScript : sortOn txid txs
    root = either error id (buildMerkleRoot (map txHash ordered))
    prev = fromMaybe (error ("not a block hash: " <> T.unpack previous)) (hexToBlockHash previous)
    header nonce = BlockHeader {version = 0x20000000, prev, merkle = root, timestamp = fromInteger time, bits = 0x207fffff, nonce}
    mined = fromMaybe (error "no nonce meets the target") (find ((<= regtestTarget) . work) (map header [0 ..]))
    work h = bsToInteger (B.reverse (encode (headerHash h).get))
