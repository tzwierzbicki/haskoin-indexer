{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | Generated values of the answers, of the types of haskoin-store-data,
-- for the properties that compare the encoders of the indexer
-- ("Haskoin.Indexer.Web.Json") with those of haskoin-store-data on the
-- same values.
--
-- The values cover the cases that the JSON writes apart: a coinbase, an
-- output without an address, an output of @OP_RETURN@, a spent and an
-- unspent output, a witness and none, the largest amounts, a transaction
-- in the mempool, replaceable or not, and empty lists. An address is one
-- that the network has a text for, as the answers give: the address of a
-- script, or none.
module Haskoin.Indexer.StoreValues
  ( networks,
    transactionOf,
    unspentOf,
    txRefOf,
    balanceOf,
    blockDataOf,
    leadingZeros,
    fewOf,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Maybe (fromMaybe)
import Data.Serialize (decode, encode)
import Data.Word (Word32, Word64)
import Haskoin.Address (Address, scriptToAddressBS)
import Haskoin.Crypto.Hash (Hash160)
import Haskoin.Network.Constants (allNets)
import Haskoin.Network.Data (Network)
import Haskoin.Script.CashToken (encodeTokenPrefix)
import Haskoin.Script.Standard (encodeOutput)
import Haskoin.Store.Data (Balance (..), BlockData (..), BlockRef (..), Spender (..), StoreInput (..), StoreOutput (..), Transaction (..), TxRef (..), Unspent (..))
import Haskoin.Transaction.Common (OutPoint (..))
import Haskoin.Util (eitherToMaybe)
import Haskoin.Util.Arbitrary.Address (arbitraryAddress)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHeader)
import Haskoin.Util.Arbitrary.Script (arbitraryScriptOutput, arbitraryTokenData)
import Haskoin.Util.Arbitrary.Transaction (arbitraryOutPoint, arbitraryTxHash)
import Test.QuickCheck

-- | The networks of haskoin-core: those of Bitcoin, and those of Bitcoin
-- Cash, whose outputs have a field of tokens and whose addresses are
-- CashAddr.
networks :: [Network]
networks = allNets

-- | A transaction of the answers on a network.
transactionOf :: Network -> Gen Transaction
transactionOf network = do
  coinbase <- frequency [(1, pure True), (4, pure False)]
  inputs <- if coinbase then (: []) <$> coinbaseOf else fewOf (inputOf network)
  outputs <- fewOf (outputOf network)
  block <- blockRefOf
  version <- arbitrary
  locktime <- arbitrary
  deleted <- arbitrary
  rbf <- arbitrary
  timestamp <- arbitrary
  txid <- arbitraryTxHash
  size <- arbitrary
  weight <- arbitrary
  fee <- amount
  pure Transaction {block, version, locktime, inputs, outputs, deleted, rbf, timestamp, txid, size, weight, fee}

-- | The input of a coinbase: it spends no output.
coinbaseOf :: Gen StoreInput
coinbaseOf = do
  outpoint <- arbitraryOutPoint
  number <- arbitrary
  script <- bytes
  stack <- witnessOf
  pure StoreCoinbase {outpoint, sequence = number, script, witness = stack}

-- | An input, with the output that it spends.
inputOf :: Network -> Gen StoreInput
inputOf network = do
  outpoint <- arbitraryOutPoint
  number <- arbitrary
  script <- bytes
  (pkscript, address) <- scriptOf network
  value <- amount
  stack <- witnessOf
  pure StoreInput {outpoint, sequence = number, script, pkscript, value, witness = stack, address}

-- | An output, spent or not.
outputOf :: Network -> Gen StoreOutput
outputOf network = do
  (script, address) <- scriptOf network
  value <- amount
  spender <- oneof [pure Nothing, Just <$> (Spender <$> arbitraryTxHash <*> arbitrary)]
  pure StoreOutput {value, script, spender, address}

-- | An unspent output of the answers on a network.
unspentOf :: Network -> Gen Unspent
unspentOf network = do
  block <- blockRefOf
  outpoint <- arbitraryOutPoint
  value <- amount
  (script, address) <- scriptOf network
  pure Unspent {block, outpoint = OutPoint {hash = outpoint.hash, index = outpoint.index}, value, script, address}

-- | A transaction of an address, in a block or in the mempool.
txRefOf :: Gen TxRef
txRefOf = TxRef <$> blockRefOf <*> arbitraryTxHash

-- | The balance of an address of a network.
balanceOf :: Network -> Gen Balance
balanceOf network = Balance <$> arbitraryAddress network <*> amount <*> amount <*> count <*> count <*> amount
  where
    count = oneof [pure 0, arbitrary]

-- | A block, with the ids of its transactions or of its coinbase only.
blockDataOf :: Gen BlockData
blockDataOf = do
  height <- arbitrary
  main <- arbitrary
  -- The work of the chain needs more than 64 bits
  work <- oneof [chooseInteger (0, 2 ^ (64 :: Int)), chooseInteger (0, 2 ^ (256 :: Int))]
  header <- arbitraryBlockHeader
  size <- arbitrary
  weight <- arbitrary
  txs <- fewOf arbitraryTxHash
  outputs <- amount
  fee <- amount
  subsidy <- amount
  pure BlockData {height, main, work, header, size, weight, txs, outputs, fee, subsidy}

-- | A place in a block, or a second in the mempool.
blockRefOf :: Gen BlockRef
blockRefOf =
  oneof
    [ BlockRef <$> arbitrary <*> arbitrary,
      MemRef <$> arbitrary
    ]

-- | An output script and its address on a network: one of each kind that
-- haskoin-core writes, @OP_RETURN@ and a public key without an address
-- among them, or bytes that are no script at all. Or the script field
-- of an output that holds tokens: a valid token prefix before such a
-- script, or the same field with other flags, most often no valid
-- prefix. On Bitcoin, such a field is a script like any other.
scriptOf :: Network -> Gen (ByteString, Maybe Address)
scriptOf network = do
  field <- frequency [(3, script), (1, (<>) <$> prefix <*> script), (1, (<>) <$> (withFlags <$> prefix <*> arbitrary) <*> script)]
  pure (field, eitherToMaybe (scriptToAddressBS network field))
  where
    script = oneof [either (const B.empty) encode . encodeOutput <$> arbitraryScriptOutput network, bytes]
    prefix = fromMaybe B.empty . encodeTokenPrefix <$> arbitraryTokenData
    -- The byte after 0xef and the category of 32 bytes holds the flags
    withFlags field flags = B.take 33 field <> B.singleton flags <> B.drop 34 field

-- | A witness: no item, or some, empty ones among them.
witnessOf :: Gen [ByteString]
witnessOf = oneof [pure [], fewOf bytes]

-- | None to 6 values: enough for each case of a list, and small enough
-- for many cases of lists of lists.
fewOf :: Gen a -> Gen [a]
fewOf value = chooseInt (0, 6) >>= flip vectorOf value

-- | Bytes of a script or of a witness, up to 100.
bytes :: Gen ByteString
bytes = B.pack <$> (chooseInt (0, 100) >>= vector)

-- | An amount in satoshis: none, the largest, or any.
amount :: Gen Word64
amount = oneof [pure 0, pure maxBound, arbitrary, fromIntegral <$> (arbitrary :: Gen Word32)]

-- | A hash of 20 bytes that starts with up to 20 zero bytes, which Base58
-- writes as so many @1@ after the version: decoded from its bytes, as a
-- hash has no constructor.
leadingZeros :: Gen Hash160
leadingZeros = do
  zeros <- chooseInt (0, 20)
  rest <- vector (20 - zeros)
  either error pure (decode (B.replicate zeros 0 <> B.pack rest))
