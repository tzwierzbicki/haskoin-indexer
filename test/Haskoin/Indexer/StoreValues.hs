{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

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
--
-- The reports of @\/health@ hold checks of every type, in each of their
-- three states, with every field that may be @null@ absent or not, the
-- largest and the smallest numbers, and texts that JSON escapes: a
-- quote, a backslash, control characters, and characters outside ASCII.
module Haskoin.Indexer.StoreValues
  ( networks,
    transactionOf,
    unspentOf,
    txRefOf,
    balanceOf,
    chainBlockOf,
    fewOf,
    healthReportOf,
    checkOf,
    serviceOf,
    preparationOf,
    nodeOf,
    blocksOf,
    mempoolOf,
    walletOf,
    fleetOf,
    pricesOf,
    textOf,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.Bytewise.Json (Value (..), object, (.=))
import Data.Int (Int64)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Haskoin.Address (Address, scriptToAddressBS)
import Haskoin.Network.Constants (KnownNetwork, SomeNetwork, allNets)
import Haskoin.Network.Data (Network)
import Haskoin.Block.Common (headerHash)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Settled.Blocks (ChainBlock (..))
import Haskoin.Script.CashToken (encodeTokenPrefix)
import Haskoin.Script.Standard (encodeOutput)
import Haskoin.Store.Data (Balance (..), BlockRef (..), BlocksHealth (..), Check (..), Detail (..), FleetHealth (..), Health (..), MempoolHealth (..), NodeHealth (..), PreparationHealth (..), PriceHealth (..), PriceService (..), ServiceHealth (..), Spender (..), StoreInput (..), StoreOutput (..), Transaction (..), TxRef (..), Unspent (..))
import Haskoin.Transaction.Common (LockTime (..), OutPoint (..), Satoshi (..), Sequence (..))
import Haskoin.Util (eitherToMaybe)
import Haskoin.Util.Arbitrary.Address (arbitraryAddress)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHeader)
import Haskoin.Util.Arbitrary.Script (arbitraryScriptOutput, arbitraryTokenData)
import Haskoin.Util.Arbitrary.Transaction (arbitraryOutPoint, arbitraryTxHash)
import Test.QuickCheck

-- | The networks of haskoin-core: those of Bitcoin, and those of Bitcoin
-- Cash, whose outputs have a field of tokens and whose addresses are
-- CashAddr.
networks :: [SomeNetwork]
networks = allNets

-- | A transaction of the answers on a network.
transactionOf :: (KnownNetwork n) => Network n -> Gen (Transaction n)
transactionOf network = do
  coinbase <- frequency [(1, pure True), (4, pure False)]
  inputs <- if coinbase then (: []) <$> coinbaseOf else fewOf (inputOf network)
  outputs <- fewOf (outputOf network)
  block <- blockRefOf
  version <- arbitrary
  locktime <- LockTime <$> arbitrary
  deleted <- arbitrary
  rbf <- arbitrary
  timestamp <- arbitrary
  txid <- arbitraryTxHash
  size <- arbitrary
  weight <- arbitrary
  fee <- Satoshi <$> amount
  pure Transaction {block, version, locktime, inputs, outputs, deleted, rbf, timestamp, txid, size, weight, fee}

-- | The input of a coinbase: it spends no output.
coinbaseOf :: Gen (StoreInput n)
coinbaseOf = do
  outpoint <- arbitraryOutPoint
  number <- Sequence <$> arbitrary
  script <- bytes
  stack <- witnessOf
  pure StoreCoinbase {outpoint, sequence = number, script, witness = stack}

-- | An input, with the output that it spends.
inputOf :: (KnownNetwork n) => Network n -> Gen (StoreInput n)
inputOf network = do
  outpoint <- arbitraryOutPoint
  number <- Sequence <$> arbitrary
  script <- bytes
  (pkscript, address) <- scriptOf network
  value <- Satoshi <$> amount
  stack <- witnessOf
  pure StoreInput {outpoint, sequence = number, script, pkscript, value, witness = stack, address}

-- | An output, spent or not.
outputOf :: (KnownNetwork n) => Network n -> Gen (StoreOutput n)
outputOf network = do
  (script, address) <- scriptOf network
  value <- Satoshi <$> amount
  spender <- oneof [pure Nothing, Just <$> (Spender <$> arbitraryTxHash <*> arbitrary)]
  pure StoreOutput {value, script, spender, address}

-- | An unspent output of the answers on a network.
unspentOf :: (KnownNetwork n) => Network n -> Gen (Unspent n)
unspentOf network = do
  block <- blockRefOf
  outpoint <- arbitraryOutPoint
  value <- Satoshi <$> amount
  (script, address) <- scriptOf network
  pure Unspent {block, outpoint = OutPoint {hash = outpoint.hash, index = outpoint.index}, value, script, address}

-- | A transaction of an address, in a block or in the mempool.
txRefOf :: Gen TxRef
txRefOf = TxRef <$> blockRefOf <*> arbitraryTxHash

-- | The balance of an address of a network.
balanceOf :: (KnownNetwork n) => Network n -> Gen (Balance n)
balanceOf _ = Balance <$> arbitraryAddress <*> satoshis <*> satoshis <*> count <*> count <*> satoshis
  where
    satoshis = Satoshi <$> amount
    count = oneof [pure 0, arbitrary]

-- | A block, with the ids of its transactions or of its coinbase only.
chainBlockOf :: Gen ChainBlock
chainBlockOf = do
  height <- arbitrary
  -- The work of the chain needs more than 64 bits
  work <- oneof [chooseInteger (0, 2 ^ (64 :: Int)), chooseInteger (0, 2 ^ (256 :: Int))]
  header <- arbitraryBlockHeader
  size <- arbitrary
  weight <- arbitrary
  ids <- B.concat . map encode <$> fewOf arbitraryTxHash
  outputs <- amount
  fees <- amount
  subsidy <- amount
  let entry = BlockEntry {header, block = Place 0 8 (fromIntegral (size :: Word32)), undo = Nothing, firstTx = 0, txCount = 1, outputCount = 1, inputCount = 1, firstOutput = 0, fees, outputValue = outputs, minted = 0, weight, work}
  pure ChainBlock {height, hash = headerHash header, entry, ids, outputs, subsidy}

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
scriptOf :: (KnownNetwork n) => Network n -> Gen (ByteString, Maybe (Address n))
scriptOf network = do
  field <- frequency [(3, script), (1, (<>) <$> prefix <*> script), (1, (<>) <$> (withFlags <$> prefix <*> arbitrary) <*> script)]
  pure (field, eitherToMaybe (scriptToAddressBS field))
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

-- | A report of @\/health@: a text, and none to 6 checks of any type.
healthReportOf :: Gen Health
healthReportOf = do
  text <- textOf
  checks <- fewOf (checkOf (oneof [serviceOf, preparationOf, nodeOf, blocksOf, mempoolOf, walletOf, fleetOf, pricesOf]))
  pure Health {text, checks}

-- | A check of a type: passing, degraded or failing, with any text.
checkOf :: Gen Detail -> Gen Check
checkOf detail = do
  status <- elements [minBound .. maxBound]
  text <- textOf
  Check status text <$> detail

-- | The data of the check @service@, at any second.
serviceOf :: Gen Detail
serviceOf = do
  version <- textOf
  net <- textOf
  time <- amount
  pure (ServiceDetail ServiceHealth {version, net, time})

-- | The data of the check @preparation@, in any phase.
preparationOf :: Gen Detail
preparationOf = do
  phase <- elements [minBound .. maxBound]
  rpc <- arbitrary
  synced <- arbitrary
  headers <- maybeOf boundedOf
  blocks <- maybeOf boundedOf
  index <- maybeOf boundedOf
  step <- maybeOf textOf
  problem <- maybeOf textOf
  rebuild <- maybeOf textOf
  pure (PreparationDetail PreparationHealth {phase, rpc, synced, headers, blocks, index, step, problem, rebuild})

-- | The data of the check @node@: following, stopped with a reason, or
-- checking its chain.
nodeOf :: Gen Detail
nodeOf = do
  rpc <- arbitrary
  zmq <- arbitrary
  synced <- arbitrary
  stop <- maybeOf textOf
  checking <- maybeOf ((,) <$> boundedOf <*> boundedOf)
  reorganising <- arbitrary
  pure (NodeDetail NodeHealth {rpc, zmq, synced, stop, checking, reorganising})

-- | The data of the check @blocks@: with a best header or none, above or
-- below the best block, and with a limit of its age or none.
blocksOf :: Gen Detail
blocksOf = do
  headers <- maybeOf boundedOf
  blocks <- boundedOf
  maxLag <- boundedOf
  age <- boundedOf
  maxAge <- maybeOf amount
  pure (BlocksDetail BlocksHealth {headers, blocks, maxLag, age, maxAge})

-- | The data of the check @mempool@.
mempoolOf :: Gen Detail
mempoolOf = do
  synced <- arbitrary
  primed <- arbitrary
  restoring <- arbitrary
  dirty <- arbitrary
  known <- boundedOf
  held <- boundedOf
  pending <- boundedOf
  maxPending <- boundedOf
  age <- boundedOf
  maxAge <- boundedOf
  pure (MempoolDetail MempoolHealth {synced, primed, restoring, dirty, known, held, pending, maxPending, age, maxAge})

-- | A check of a type that haskoin-core does not know, as the check
-- @wallet@ of wallet mode: an object of a few fields, some of them
-- objects or lists, with keys in no order.
walletOf :: Gen Detail
walletOf = OtherDetail <$> textOf <*> objectOf (2 :: Int)
  where
    objectOf depth = object <$> fewOf ((.=) <$> textOf <*> valueOf depth)
    valueOf depth =
      oneof $
        [String <$> textOf, Number . fromIntegral <$> (boundedOf :: Gen Int64), Bool <$> arbitrary, pure Null]
          <> [oneof [objectOf (depth - 1), Array <$> fewOf (valueOf (depth - 1))] | depth > 0]

-- | The data of the check @fleet@, which the indexer never makes.
fleetOf :: Gen Detail
fleetOf = FleetDetail <$> (FleetHealth <$> arbitrary <*> arbitrary <*> arbitrary <*> arbitrary)

-- | The data of the check @prices@, which the indexer never makes.
pricesOf :: Gen Detail
pricesOf = PricesDetail <$> (PriceHealth <$> service <*> service)
  where
    service = oneof [pure PriceNotAsked, PriceUp <$> boundedOf, PriceDown <$> maybeOf boundedOf]

-- | A text that JSON may have to escape: letters, a quote, a backslash,
-- control characters from 0 to 31 and 127, characters outside ASCII of
-- two, three and four bytes of UTF-8, and any character.
textOf :: Gen Text
textOf = T.pack <$> listOf (frequency [(4, elements "aZ09 .:/<>&'"), (2, elements "\"\\\n\r\t\b\f\0\31\127"), (2, elements "é€😀\x2028\xfeff"), (1, arbitrary)])

-- | A number of a bounded type: 0, the smallest, the largest, or any.
boundedOf :: (Arbitrary a, Bounded a, Integral a) => Gen a
boundedOf = oneof [pure 0, pure minBound, pure maxBound, arbitrary, arbitraryBoundedIntegral]

-- | A value or none.
maybeOf :: Gen a -> Gen (Maybe a)
maybeOf value = oneof [pure Nothing, Just <$> value]
