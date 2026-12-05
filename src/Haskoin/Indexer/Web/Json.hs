{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Web.Json
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The JSON of the answers of the routes, written straight into bytes:
-- the same bytes as the encoders of haskoin-store-data, in less time.
--
-- == The problem
--
-- The interface is the one of haskoin-store (decision 1 of
-- @architecture.md@), so an answer must be the bytes that haskoin-store
-- gives: the same keys in the same order, the same numbers, @null@ and
-- absent fields, hex and addresses. The encoders of haskoin-store-data
-- give them, through the 'Data.Aeson.Encoding.Encoding' of aeson. On
-- mainnet they took as long as the reads of the large answers: 50 ms for
-- the 7 to 8 MB of the transactions of a block, and 0.46 s for 200,000
-- unspent outputs, most of it for the text of the addresses
-- ("Haskoin.Indexer.Web.AddressText"). The encoders of this module take
-- 8 ms and 84 ms, and 23 ms for the unspent outputs since 2026-12-05
-- (@architecture.md@, "Through HTTP").
--
-- == The design
--
-- Each answer is a 'Builder' of the bytes of its JSON. The keys are
-- copied as bytes, with their quotes, colons and commas, from literals
-- of 'ByteString', not of 'Builder', which bytestring writes one byte at
-- a time. No string is escaped: the strings of these answers are hex,
-- ids and addresses, whose characters are letters, digits and the colon
-- of CashAddr, which JSON writes as they are. The numbers are the decimal writers of bytestring,
-- which aeson uses too. An id is written in hex from its bytes, in
-- reverse, as haskoin-core writes it; a script in hex as bytestring
-- writes it. The unspent outputs of one address in a row share the
-- string of their address, made once ('unspentsJson').
--
-- Each field is a step of the 'Builder', which checks the room left in
-- the buffer. The fields of an object written as one step instead, after
-- one check of the room for them all, were tried for the transactions
-- and rejected (2026-12-05): they allocated 14% less but took 10 to 20%
-- longer. A transaction of testnet4 took 3.0 µs, of which 1.1 µs for the
-- text of its addresses.
--
-- The tests compare each encoder with the encoder of haskoin-store-data
-- on generated values, and the routes with a real haskoin-store
-- (@bench\/check\/store_compare.py@). The other answers, the report of
-- @\/health@ and the errors, are small and keep the encoders of
-- haskoin-store-data.
module Haskoin.Indexer.Web.Json
  ( blockJson,
    blocksJson,
    transactionsJson,
    balancesJson,
    txRefsJson,
    unspentsJson,
    rawTxsJson,
  )
where

import Data.Aeson (toEncoding)
import Data.Aeson.Encoding (fromEncoding)
import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder, byteString, byteStringHex, integerDec, word32Dec, word64Dec)
import Data.ByteString.Short (ShortByteString)
import Data.Maybe (isJust)
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHash (..), BlockHeader (..), headerHash)
import Haskoin.Crypto.Hash (Hash256 (..))
import Haskoin.Indexer.Web.AddressText (addressJson, addressJsonBytes)
import Haskoin.Network.Data (Network (..))
import Haskoin.Store.Data (Balance (..), BlockData (..), BlockRef (..), Spender (..), StoreInput (..), StoreOutput (..), Transaction (..), TxRef (..), Unspent (..), scriptTokens)
import Haskoin.Transaction.Common (OutPoint (..), TxHash (..))
import Haskoin.Util (hexEncodingReversed)

-- | A block, as @\/block\/best@ gives it: its weight only on a network
-- with SegWit.
blockJson :: Network -> BlockData -> Builder
blockJson network b =
  lit "{\"hash\":"
    <> blockHashJson (headerHash b.header)
    <> lit ",\"height\":"
    <> word32Dec b.height
    <> lit ",\"mainchain\":"
    <> boolJson b.main
    <> lit ",\"previous\":"
    <> blockHashJson b.header.prev
    <> lit ",\"time\":"
    <> word32Dec b.header.timestamp
    <> lit ",\"version\":"
    <> word32Dec b.header.version
    <> lit ",\"bits\":"
    <> word32Dec b.header.bits
    <> lit ",\"nonce\":"
    <> word32Dec b.header.nonce
    <> lit ",\"size\":"
    <> word32Dec b.size
    <> lit ",\"tx\":"
    <> listJson txHashJson b.txs
    <> lit ",\"merkle\":"
    <> hashJson b.header.merkle.get
    <> lit ",\"subsidy\":"
    <> word64Dec b.subsidy
    <> lit ",\"fees\":"
    <> word64Dec b.fee
    <> lit ",\"outputs\":"
    <> word64Dec b.outputs
    <> lit ",\"work\":"
    <> integerDec b.work
    <> (if network.segWit then lit ",\"weight\":" <> word32Dec b.weight else mempty)
    <> lit "}"

-- | Raw transactions, as @\/transactions\/raw@ gives them: the hex of
-- the bytes of each. haskoin-store-data writes each transaction again
-- from a decoded value (@RawResultList@); these are the bytes that the
-- node holds, which are the same.
rawTxsJson :: [ByteString] -> Builder
rawTxsJson = listJson hexJson

-- | Blocks, as @\/block\/heights@ and @\/block\/latest@ give them.
blocksJson :: Network -> [BlockData] -> Builder
blocksJson network = listJson (blockJson network)

-- | Transactions, as @\/transactions@ and @\/transactions\/block\/HASH@
-- give them.
transactionsJson :: Network -> [Transaction] -> Builder
transactionsJson network = listJson (transactionJson network)

-- | A transaction with what the indexer knows of it.
transactionJson :: Network -> Transaction -> Builder
transactionJson network t =
  lit "{\"txid\":"
    <> txHashJson t.txid
    <> lit ",\"size\":"
    <> word32Dec t.size
    <> lit ",\"version\":"
    <> word32Dec t.version
    <> lit ",\"locktime\":"
    <> word32Dec t.locktime
    <> lit ",\"fee\":"
    <> word64Dec t.fee
    <> lit ",\"inputs\":"
    <> listJson (inputJson network) t.inputs
    <> lit ",\"outputs\":"
    <> listJson (outputJson network) t.outputs
    <> lit ",\"block\":"
    <> blockRefJson t.block
    <> lit ",\"deleted\":"
    <> boolJson t.deleted
    <> lit ",\"time\":"
    <> word64Dec t.timestamp
    <> lit ",\"rbf\":"
    <> boolJson t.rbf
    <> lit ",\"weight\":"
    <> word32Dec t.weight
    <> lit "}"

-- | An input, with the output that it spends; a coinbase has none, and
-- @null@ in its place.
inputJson :: Network -> StoreInput -> Builder
inputJson network = \case
  i@StoreInput {} ->
    lit "{\"coinbase\":false,\"txid\":"
      <> txHashJson i.outpoint.hash
      <> lit ",\"output\":"
      <> word32Dec i.outpoint.index
      <> lit ",\"sigscript\":"
      <> hexJson i.script
      <> lit ",\"sequence\":"
      <> word32Dec i.sequence
      <> lit ",\"pkscript\":"
      <> hexJson i.pkscript
      <> lit ",\"value\":"
      <> word64Dec i.value
      <> lit ",\"address\":"
      <> maybeAddressJson network i.address
      <> lit ",\"witness\":"
      <> listJson hexJson i.witness
      <> tokenJson network i.pkscript
      <> lit "}"
  i@StoreCoinbase {} ->
    lit "{\"coinbase\":true,\"txid\":"
      <> txHashJson i.outpoint.hash
      <> lit ",\"output\":"
      <> word32Dec i.outpoint.index
      <> lit ",\"sigscript\":"
      <> hexJson i.script
      <> lit ",\"sequence\":"
      <> word32Dec i.sequence
      <> lit ",\"pkscript\":null,\"value\":null,\"address\":null,\"witness\":"
      <> listJson hexJson i.witness
      <> tokenJson network mempty
      <> lit "}"

-- | An output, with the input that spends it, or @null@.
outputJson :: Network -> StoreOutput -> Builder
outputJson network o =
  lit "{\"address\":"
    <> maybeAddressJson network o.address
    <> lit ",\"pkscript\":"
    <> hexJson o.script
    <> lit ",\"value\":"
    <> word64Dec o.value
    <> lit ",\"spent\":"
    <> boolJson (isJust o.spender)
    <> lit ",\"spender\":"
    <> maybe (lit "null") spenderJson o.spender
    <> tokenJson network o.script
    <> lit "}"

-- | The input that spends an output.
spenderJson :: Spender -> Builder
spenderJson s = lit "{\"txid\":" <> txHashJson s.txid <> lit ",\"input\":" <> word32Dec s.index <> lit "}"

-- | Where a transaction is: a place in a block, or the second it entered
-- the mempool.
blockRefJson :: BlockRef -> Builder
blockRefJson = \case
  BlockRef {height, position} -> lit "{\"height\":" <> word32Dec height <> lit ",\"position\":" <> word32Dec position <> lit "}"
  MemRef {timestamp} -> lit "{\"mempool\":" <> word64Dec timestamp <> lit "}"

-- | Balances, as @\/address\/balances@ gives them.
balancesJson :: Network -> [Balance] -> Builder
balancesJson network = listJson $ \b ->
  lit "{\"address\":"
    <> addressJson network b.address
    <> lit ",\"confirmed\":"
    <> word64Dec b.confirmed
    <> lit ",\"unconfirmed\":"
    <> word64Dec b.unconfirmed
    <> lit ",\"utxo\":"
    <> word64Dec b.utxo
    <> lit ",\"txs\":"
    <> word64Dec b.txs
    <> lit ",\"received\":"
    <> word64Dec b.received
    <> lit "}"

-- | The transactions of an address, as
-- @\/address\/ADDRESS\/transactions@ lists them.
txRefsJson :: [TxRef] -> Builder
txRefsJson = listJson $ \r -> lit "{\"txid\":" <> txHashJson r.txid <> lit ",\"block\":" <> blockRefJson r.block <> lit "}"

-- | Unspent outputs, as @\/address\/unspent@ gives them.
--
-- The outputs come by block, so that those of one address are often in
-- a row, and a page of one address is one row. The string of the address
-- of a row is made once ('addressJsonBytes') and copied into each of its
-- outputs: the text of an address takes 0.23 µs in Bech32 and 0.36 µs in
-- Base58, more than half the time of a page of one address before. An
-- output whose next output has another address writes its address
-- straight into the buffer, as before: a page of many addresses pays
-- only the comparison of each address with the next.
--
-- Rejected on 2026-12-05, as slower on a page of many addresses
-- (@architecture.md@, "The JSON of the indexer"): a grouping of the list
-- into rows (@groupWith@), which allocated for each output, and a cache
-- of the previous address alone, which made the bytes of every new one.
unspentsJson :: Network -> [Unspent] -> Builder
unspentsJson network = listJson id . outputs
  where
    outputs = \case
      [] -> []
      u : rest
        | sameAsNext u rest -> row (madeOnce u.address) u.address (u : rest)
        | otherwise -> unspentJson network (maybeAddressJson network u.address) u : outputs rest
    sameAsNext u = \case
      v : _ -> v.address == u.address
      [] -> False
    -- The outputs of a row, with the string of their address made once
    row made address = \case
      u : rest | u.address == address -> unspentJson network made u : row made address rest
      others -> outputs others
    madeOnce = maybe (lit "null") (\a -> let bytes = addressJsonBytes network a in byteString bytes)

-- | An unspent output, with the JSON of its address.
unspentJson :: Network -> Builder -> Unspent -> Builder
unspentJson network address u =
  lit "{\"address\":"
    <> address
    <> lit ",\"block\":"
    <> blockRefJson u.block
    <> lit ",\"txid\":"
    <> txHashJson u.outpoint.hash
    <> lit ",\"index\":"
    <> word32Dec u.outpoint.index
    <> lit ",\"pkscript\":"
    <> hexJson u.script
    <> lit ",\"value\":"
    <> word64Dec u.value
    <> tokenJson network u.script
    <> lit "}"

-- | The address of a script, or @null@ for a script without one.
maybeAddressJson :: Network -> Maybe Address -> Builder
maybeAddressJson network = maybe (lit "null") (addressJson network)

-- | The CashTokens of an output script, on the networks of Bitcoin Cash
-- only, as haskoin-store-data writes them: rare, and left to aeson.
tokenJson :: Network -> ByteString -> Builder
tokenJson network script
  | isJust network.cashAddrPrefix = lit ",\"token\":" <> fromEncoding (toEncoding (scriptTokens network script))
  | otherwise = mempty

-- | A list in JSON, of items each written by a function.
listJson :: (a -> Builder) -> [a] -> Builder
listJson item = \case
  [] -> lit "[]"
  first : rest -> lit "[" <> item first <> foldr (\x more -> lit "," <> item x <> more) (lit "]") rest

-- | Fixed bytes of the JSON, such as a key with its quotes and its colon.
-- A literal of a 'Builder' is written one byte at a time, each byte
-- checked against the end of the buffer (@cstring@ of bytestring); the
-- bytes of a literal of a 'ByteString' are copied at once, which wrote
-- the transactions of an address 2.4 times as fast.
lit :: ByteString -> Builder
lit = byteString

-- | @true@ or @false@.
boolJson :: Bool -> Builder
boolJson b = if b then lit "true" else lit "false"

-- | Bytes in hex, between quotes.
hexJson :: ByteString -> Builder
hexJson bytes = lit "\"" <> byteStringHex bytes <> lit "\""

-- | The id of a transaction, as it is shown.
txHashJson :: TxHash -> Builder
txHashJson (TxHash h) = hashJson h.get

-- | The hash of a block, as it is shown.
blockHashJson :: BlockHash -> Builder
blockHashJson (BlockHash h) = hashJson h.get

-- | The bytes of a hash between quotes, in hex, last byte first, as
-- Bitcoin shows the ids of transactions and the hashes of blocks: the
-- writer of haskoin-core, which puts the 66 bytes of a hash of 32 bytes
-- straight into the buffer.
hashJson :: ShortByteString -> Builder
hashJson = fromEncoding . hexEncodingReversed
