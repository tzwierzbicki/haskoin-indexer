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
-- the same bytes as the encoders of haskoin-core
-- (@Haskoin.Store.Data@), in less time.
--
-- == The problem
--
-- The interface is the one of haskoin-store (decision 1 of
-- @docs\/design\/decisions.md@), so an answer must be the bytes that haskoin-store
-- gives: the same keys in the same order, the same numbers, @null@ and
-- absent fields, hex and addresses. The encoders of haskoin-core
-- give them, through the 'Data.Bytewise.Json.Encoding' of bytewise. On
-- mainnet they took as long as the reads of the large answers: 50 ms for
-- the 7 to 8 MB of the transactions of a block, and 0.46 s for 200,000
-- unspent outputs, most of it for the text of the addresses. The encoders
-- of this module take 8 ms and 84 ms, and 23 ms for the unspent outputs
-- since 2026-12-05 (@docs\/design\/http.md@, "Through HTTP"). The text of
-- an address is written by haskoin-core 5 ('addrJson'), which took the
-- encoder that this package had.
--
-- == The design
--
-- Each answer is a 'Builder' of the bytes of its JSON. The keys are
-- copied as bytes, with their quotes, colons and commas, from literals
-- of 'ByteString', not of 'Builder', which bytestring writes one byte at
-- a time. The strings of the large answers are not escaped: they are
-- hex, ids and addresses, whose characters are letters, digits and the
-- colon of CashAddr, which JSON writes as they are. The numbers are the
-- decimal writers of bytestring, which bytewise uses too. An id is written
-- in hex from its bytes, in reverse, as haskoin-core writes it; a script
-- in hex as bytestring writes it. The unspent outputs of one address in
-- a row share the string of their address, made once ('unspentsJson').
--
-- The transactions and the unspent outputs of an address, up to 200,000
-- rows, are written by a kernel in C, from the bytes of the files and not
-- from values ('txRefsPage', 'unspentsPage', "Haskoin.Indexer.Kernel.Rows").
-- The encoders of lists here write the same rows of the mempool, of
-- wallet mode, and of the outputs that hold tokens.
--
-- Each field is a step of the 'Builder', which checks the room left in
-- the buffer. The fields of an object written as one step instead, after
-- one check of the room for them all, were tried for the transactions
-- and rejected (2026-12-05): they allocated 14% less but took 10 to 20%
-- longer. A transaction of testnet4 took 3.0 µs, of which 1.1 µs for the
-- text of its addresses.
--
-- The confirmed transactions are written by a kernel in C from the bytes
-- of the node's files, and not here ("Haskoin.Indexer.Web.TxsJson"). The
-- encoder of a transaction here writes those of the mempool and of wallet
-- mode, and the rare ones that the kernel leaves, and is the definition
-- that the tests hold the kernel to.
--
-- == The report of @\/health@
--
-- The report is small, but a monitor or a load balancer may ask for it
-- many times a second, so it is written here too ('healthJson'), so that
-- every answer of a route that the indexer builds is written alike.
-- The encoding alone, on a healthy report of 1,052 bytes (@-O2@, one
-- core, 2026-12-15): 1.04 µs and 16.0 kB allocated, against 2.68 µs and
-- 35.9 kB for @toEncoding@ of haskoin-core.
--
-- Its texts are sentences, and some carry the words of a failure from
-- the node, so each is escaped by bytewise's own writer of a string
-- (@textJson@). Each part measured alone, with a builder of its own: the
-- texts of that report took 0.32 µs so, and 0.22 µs copied with no
-- escape at all, so a writer of our own could gain 0.1 µs at most. The
-- time of the check @service@ comes from the calendar of the library
-- @time@ ('toGregorian'), as in haskoin-core: its date took 0.27 µs. A
-- calendar written here took half the time of that one on 2026-12-13:
-- too little a gain for a second calendar to keep right. Bytewise
-- also writes what the indexer does not shape itself: the data of a
-- check of another type (the check @wallet@ of wallet mode, a 'Data.Bytewise.Json.Value'
-- whose keys bytewise sorts), and of the checks that the indexer never
-- makes (@database@, @fleet@, @prices@).
--
-- == What keeps the encoders of haskoin-core
--
-- The errors (@encodeError@ of haskoin-core, through
-- "Haskoin.Indexer.Web.Application") and the answer of a publication of
-- a transaction. They are small, rare, and their bytes are those of
-- haskoin-store by construction; a copy here would be a second layout to
-- keep right for no gain that a client sees. The tokens of an output of
-- Bitcoin Cash are rare too, and are left to bytewise (@tokenJson@).
--
-- The tests compare each encoder with the encoder of haskoin-core
-- on generated values, the report of @\/health@ on reports of every
-- check type in each state and on the reports of every stage of the
-- node at 2,011 times, and the routes with a real haskoin-store
-- (the trial @store-compare@ of @bench\/trials@).
module Haskoin.Indexer.Web.Json
  ( blockJson,
    blocksJson,
    transactionsJson,
    balancesJson,
    txRefsJson,
    txRefsPage,
    unspentsJson,
    unspentsPart,
    unspentsPage,
    rawTxsJson,
    healthJson,

    -- * For "Haskoin.Indexer.Web.TxsJson" and the application
    transactionJson,
    rendered,
  )
where

import Control.Monad ((>=>))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (Builder, byteString, byteStringHex, char7, int64Dec, intDec, integerDec, word32Dec, word64Dec)
import Data.ByteString.Builder.Extra (defaultChunkSize)
import Data.ByteString.Builder.Internal (bufferSize, customStrategy, newBuffer, toLazyByteStringWith)
import Data.ByteString.Builder.Prim qualified as P
import Data.ByteString.Builder.Prim.Internal qualified as PI
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Lazy qualified as L
import Data.ByteString.Short (ShortByteString)
import Data.ByteString.Short qualified as SBS
import Data.ByteString.Unsafe qualified as BU
import Data.Bytewise.Json (ToJSON, fromEncoding, toEncoding)
import Data.Bytewise.Json qualified as Json (text)
import Data.IntMap.Strict qualified as IntMap
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text.Encoding (encodeUtf8)
import Data.Time.Calendar (Day (ModifiedJulianDay), toGregorian)
import Data.Vector qualified as V
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, plusPtr)
import Foreign.Storable (pokeByteOff)
import GHC.ForeignPtr (unsafeWithForeignPtr)
import Haskoin.Address (Address, addrJson, addrJsonBytes)
import Haskoin.Block.Common (BlockHash (..), BlockHeader (..))
import Haskoin.Indexer.Answers (Listed (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Kernel.BytesHex (bytesHex)
import Haskoin.Indexer.Kernel.Hex (hashesHexSize, pokeHashHex, pokeHashesHex)
import Haskoin.Indexer.Kernel.Rows (ownerTexts, unspentRowsJson)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Settled.Blocks (ChainBlock (..))
import Haskoin.Indexer.Settled.Rows (OutputRows (..), Owner (..), unspentValues)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Network)
import Haskoin.Store.Data (Balance (..), BlockRef (..), BlocksHealth (..), Check (..), Detail (..), Health (..), MempoolHealth (..), NodeHealth (..), PreparationHealth (..), PreparePhase (..), ServiceHealth (..), Spender (..), StoreInput (..), StoreOutput (..), Transaction (..), TxRef (..), Unspent (..), blocksLag, checkType, following, scriptTokens)
import Haskoin.Transaction.Common (LockTime (..), OutPoint (..), Satoshi (..), Sequence (..), TxHash (..))

-- | A block, as @\/block\/best@ gives it: its weight only on a network
-- with SegWit. It is written in three steps, one for all before its work,
-- its ids included, so that the list of the ids of a large block is
-- written in place by one call of a kernel ("Haskoin.Indexer.Kernel.Hex").
-- The work has no bound of its own in the type.
blockJson :: Network n -> ChainBlock -> Builder
blockJson network b =
  pokes
    (640 + hashesHexSize (BS.length b.ids `div` 32))
    ( pokeLit "{\"hash\":"
        >=> pokeHashHex b.hash.get.get
        >=> pokeLit ",\"height\":"
        >=> pokeW32 b.height
        >=> pokeLit ",\"mainchain\":true,\"previous\":"
        >=> pokeHashHex header.prev.get.get
        >=> pokeLit ",\"time\":"
        >=> pokeW32 header.timestamp
        >=> pokeLit ",\"version\":"
        >=> pokeW32 header.version
        >=> pokeLit ",\"bits\":"
        >=> pokeW32 header.bits
        >=> pokeLit ",\"nonce\":"
        >=> pokeW32 header.nonce
        >=> pokeLit ",\"size\":"
        >=> pokeW32 (fromIntegral b.entry.block.size)
        >=> pokeLit ",\"tx\":["
        >=> pokeHashesHex b.ids
        >=> pokeLit "],\"merkle\":"
        >=> pokeHashHex header.merkle.get
        >=> pokeLit ",\"subsidy\":"
        >=> pokeW64 b.subsidy
        >=> pokeLit ",\"fees\":"
        >=> pokeW64 b.entry.fees
        >=> pokeLit ",\"outputs\":"
        >=> pokeW64 b.outputs
        >=> pokeLit ",\"work\":"
    )
    <> integerDec b.entry.work
    <> (if network.segWit then lit ",\"weight\":" <> word32Dec b.entry.weight else mempty)
    <> lit "}"
  where
    header = b.entry.header

-- | Raw transactions, as @\/transactions\/raw@ gives them: the hex of
-- the bytes of each. haskoin-core writes each transaction again
-- from a decoded value (@RawResultList@); these are the bytes that the
-- node holds, which are the same.
rawTxsJson :: [ByteString] -> Builder
rawTxsJson = listJson hexJson

-- | Blocks, as @\/block\/heights@ and @\/block\/latest@ give them.
blocksJson :: Network n -> [ChainBlock] -> Builder
blocksJson network = listJson (blockJson network)

-- | Transactions, as @\/transactions@ and @\/transactions\/block\/HASH@
-- give them.
transactionsJson :: (KnownNetwork n) => Network n -> [Transaction n] -> Builder
transactionsJson network = listJson (transactionJson network)
{-# INLINEABLE transactionsJson #-}

-- | A transaction with what the indexer knows of it. The fixed fields
-- around the lists are written each run in one step (@pokes@).
transactionJson :: (KnownNetwork n) => Network n -> Transaction n -> Builder
transactionJson network t =
  pokes 192 (pokeLit "{\"txid\":" >=> pokeHash t.txid.get.get >=> pokeLit ",\"size\":" >=> pokeW32 t.size >=> pokeLit ",\"version\":" >=> pokeW32 t.version >=> pokeLit ",\"locktime\":" >=> pokeW32 t.locktime.get >=> pokeLit ",\"fee\":" >=> pokeW64 t.fee.get >=> pokeLit ",\"inputs\":")
    <> listJson (inputJson network) t.inputs
    <> lit ",\"outputs\":"
    <> listJson (outputJson network) t.outputs
    <> pokes 160 (pokeLit ",\"block\":" >=> pokeBlockRef t.block >=> pokeLit ",\"deleted\":" >=> pokeBool t.deleted >=> pokeLit ",\"time\":" >=> pokeW64 t.timestamp >=> pokeLit ",\"rbf\":" >=> pokeBool t.rbf >=> pokeLit ",\"weight\":" >=> pokeW32 t.weight >=> pokeLit "}")
{-# INLINEABLE transactionJson #-}

-- | An input, with the output that it spends; a coinbase has none, and
-- @null@ in its place.
inputJson :: (KnownNetwork n) => Network n -> StoreInput n -> Builder
inputJson network = \case
  i@StoreInput {} ->
    pokes 160 (pokeLit "{\"coinbase\":false,\"txid\":" >=> pokeHash i.outpoint.hash.get.get >=> pokeLit ",\"output\":" >=> pokeW32 i.outpoint.index >=> pokeLit ",\"sigscript\":\"")
      <> byteStringHex i.script
      <> pokes 64 (pokeLit "\",\"sequence\":" >=> pokeW32 i.sequence.get >=> pokeLit ",\"pkscript\":\"")
      <> byteStringHex i.pkscript
      <> pokes 64 (pokeLit "\",\"value\":" >=> pokeW64 i.value.get >=> pokeLit ",\"address\":")
      <> maybeAddressJson i.address
      <> lit ",\"witness\":"
      <> listJson hexJson i.witness
      <> tokenJson network i.pkscript
      <> lit "}"
  i@StoreCoinbase {} ->
    pokes 160 (pokeLit "{\"coinbase\":true,\"txid\":" >=> pokeHash i.outpoint.hash.get.get >=> pokeLit ",\"output\":" >=> pokeW32 i.outpoint.index >=> pokeLit ",\"sigscript\":\"")
      <> byteStringHex i.script
      <> pokes 96 (pokeLit "\",\"sequence\":" >=> pokeW32 i.sequence.get >=> pokeLit ",\"pkscript\":null,\"value\":null,\"address\":null,\"witness\":")
      <> listJson hexJson i.witness
      <> tokenJson network mempty
      <> lit "}"
{-# INLINEABLE inputJson #-}

-- | An output, with the input that spends it, or @null@.
outputJson :: (KnownNetwork n) => Network n -> StoreOutput n -> Builder
outputJson network o =
  lit "{\"address\":"
    <> maybeAddressJson o.address
    <> lit ",\"pkscript\":\""
    <> byteStringHex o.script
    <> pokes 192 (pokeLit "\",\"value\":" >=> pokeW64 o.value.get >=> pokeLit ",\"spent\":" >=> pokeBool (isJust o.spender) >=> pokeLit ",\"spender\":" >=> pokeSpender o.spender)
    <> tokenJson network o.script
    <> lit "}"
  where
    pokeSpender = \case
      Nothing -> pokeLit "null"
      Just sp -> pokeLit "{\"txid\":" >=> pokeHash sp.txid.get.get >=> pokeLit ",\"input\":" >=> pokeW32 sp.index >=> pokeLit "}"
{-# INLINEABLE outputJson #-}

-- | Balances, as @\/address\/balances@ gives them, each with the text of
-- its address, which the request gave ("Haskoin.Indexer.Web.AddressText").
-- The text is one that haskoin-core writes: it needs no escape.
balancesJson :: [(Text, Balance n)] -> Builder
balancesJson = listJson $ \(address, b) ->
  let text = encodeUtf8 address
   in pokes (192 + BS.length text) $
        pokeLit "{\"address\":\"" >=> pokeLit text >=> pokeLit "\",\"confirmed\":" >=> pokeW64 b.confirmed.get >=> pokeLit ",\"unconfirmed\":" >=> pokeW64 b.unconfirmed.get >=> pokeLit ",\"utxo\":" >=> pokeW64 b.utxo >=> pokeLit ",\"txs\":" >=> pokeW64 b.txs >=> pokeLit ",\"received\":" >=> pokeW64 b.received.get >=> pokeLit "}"

-- | The transactions of an address, as
-- @\/address\/ADDRESS\/transactions@ lists them.
txRefsJson :: [TxRef] -> Builder
txRefsJson = primListJson txRefPrim

-- | A reference to a transaction, written in one step after one check of
-- the room: at most 128 bytes. A 'Builder' of a step for each field
-- allocated 450 bytes a reference, for pages of 200,000 of them.
txRefPrim :: PI.BoundedPrim TxRef
txRefPrim = PI.boundedPrim 128 $ \r place ->
  pokeLit "{\"txid\":" place >>= pokeHash r.txid.get.get >>= pokeLit ",\"block\":" >>= pokeBlockRef r.block >>= pokeLit "}"

-- | Where a transaction is (a place in a block, or the second it entered
-- the mempool) as JSON: at most 43 bytes.
pokeBlockRef :: BlockRef -> Ptr Word8 -> IO (Ptr Word8)
pokeBlockRef = \case
  BlockRef {height, position} -> pokeLit "{\"height\":" >=> pokeW32 height >=> pokeLit ",\"position\":" >=> pokeW32 position >=> pokeLit "}"
  MemRef {timestamp} -> pokeLit "{\"mempool\":" >=> pokeW64 timestamp >=> pokeLit "}"

-- | Bytes that a function writes at a place, at most so many, in one
-- step of a 'Builder': one check of the room, and no closure for each
-- field.
pokes :: Int -> (Ptr Word8 -> IO (Ptr Word8)) -> Builder
pokes most write = P.primBounded (PI.boundedPrim most (const write)) ()
{-# INLINE pokes #-}

-- | Numbers in decimal, and booleans, at a place.
pokeW32 :: Word32 -> Ptr Word8 -> IO (Ptr Word8)
pokeW32 = PI.runB P.word32Dec
{-# INLINE pokeW32 #-}

pokeW64 :: Word64 -> Ptr Word8 -> IO (Ptr Word8)
pokeW64 = PI.runB P.word64Dec
{-# INLINE pokeW64 #-}

pokeBool :: Bool -> Ptr Word8 -> IO (Ptr Word8)
pokeBool b = pokeLit (if b then "true" else "false")
{-# INLINE pokeBool #-}

-- | A list of items that a primitive writes, each after one check of the
-- room.
primListJson :: PI.BoundedPrim a -> [a] -> Builder
primListJson prim = \case
  [] -> lit "[]"
  first : rest -> lit "[" <> P.primBounded prim first <> P.primMapListBounded afterComma rest <> lit "]"
  where
    afterComma = PI.boundedPrim (1 + PI.sizeBound prim) $ \a place ->
      pokeByteOff place 0 (0x2c :: Word8) >> PI.runB prim a (place `plusPtr` 1)
{-# INLINE primListJson #-}

-- | The bytes of a literal at a place, and the place after them.
pokeLit :: ByteString -> Ptr Word8 -> IO (Ptr Word8)
pokeLit (BI.BS bytes count) place = do
  unsafeWithForeignPtr bytes (\from -> copyBytes place from count)
  pure (place `plusPtr` count)
{-# INLINE pokeLit #-}

-- | A hash between quotes, in hex, last byte first, as Bitcoin shows
-- it: at most 66 bytes (a hash has at most 32).
pokeHash :: ShortByteString -> Ptr Word8 -> IO (Ptr Word8)
pokeHash hash place = do
  pokeByteOff place 0 quote
  go 0
  pokeByteOff place (1 + 2 * count) quote
  pure (place `plusPtr` (2 + 2 * count))
  where
    quote = 0x22 :: Word8
    count = min 32 (SBS.length hash)
    go i
      | i >= count = pure ()
      | otherwise = PI.runF P.word8HexFixed (SBS.index hash (count - 1 - i)) (place `plusPtr` (1 + 2 * i)) >> go (i + 1)

-- | Unspent outputs, as @\/address\/unspent@ gives them.
--
-- The outputs come by block, so that those of one address are often in
-- a row, and a page of one address is one row. The string of the address
-- of a row is made once ('addrJsonBytes') and copied into each of its
-- outputs: the text of an address took 0.23 µs in Bech32 and 0.36 µs in
-- Base58, more than half the time of a page of one address before. An
-- output whose next output has another address writes its address
-- straight into the buffer, as before: a page of many addresses pays
-- only the comparison of each address with the next.
--
-- Rejected on 2026-12-05, as slower on a page of many addresses
-- (@docs\/design\/http.md@, "The JSON of the indexer"): a grouping of the list
-- into rows (@groupWith@), which allocated for each output, and a cache
-- of the previous address alone, which made the bytes of every new one.
unspentsJson :: (KnownNetwork n) => Network n -> [Unspent n] -> Builder
unspentsJson network = listJson id . outputs
  where
    outputs = \case
      [] -> []
      u : rest
        | sameAsNext u rest -> row (madeOnce u.address) u.address (u : rest)
        | otherwise -> unspentJson network (maybeAddressJson u.address) u : outputs rest
    sameAsNext u = \case
      v : _ -> v.address == u.address
      [] -> False
    -- The outputs of a row, with the string of their address made once
    row made address = \case
      u : rest | u.address == address -> unspentJson network made u : row made address rest
      others -> outputs others
    madeOnce = maybeJson (\a -> let bytes = addrJsonBytes a in byteString bytes)
{-# INLINEABLE unspentsJson #-}

-- | A page of the transactions of an address: those of the mempool, then
-- the parts of the chain, which the row kernel wrote
-- ('Haskoin.Indexer.Kernel.Rows.txRowsJson').
txRefsPage :: Listed TxRef ByteString -> Builder
txRefsPage = pageJson (P.primBounded txRefPrim)

-- | A page of unspent outputs: those of the mempool, then the parts of the
-- chain, each written by 'unspentsPart'.
unspentsPage :: (KnownNetwork n) => Network n -> Listed (Unspent n) ByteString -> Builder
unspentsPage network = pageJson (\u -> unspentJson network (maybeAddressJson u.address) u)
{-# INLINEABLE unspentsPage #-}

-- | A page whose parts are written, each entry of a part with a comma
-- before it: the first comma of the page is left out.
pageJson :: (a -> Builder) -> Listed a ByteString -> Builder
pageJson item page = case page.pooled of
  first : rest -> lit "[" <> item first <> foldMap (\x -> lit "," <> item x) rest <> foldMap byteString page.chain <> lit "]"
  [] -> case page.chain of
    first : rest -> lit "[" <> byteString (BU.unsafeDrop 1 first) <> foldMap byteString rest <> lit "]"
    [] -> lit "[]"

-- | The unspent outputs of the chain of a part of a page, each with a
-- comma before it, given the owners of the outputs: the bytes that
-- 'unspentsJson' writes for the same outputs, by the row kernel.
--
-- The address and the hex of the script of each owner, and what follows
-- an amount, are written once for the question. A part with an output that
-- holds tokens, on Bitcoin Cash, has a script field and a token member
-- that no other output has: it is written by the encoder of a list.
unspentsPart :: (KnownNetwork n) => Network n -> V.Vector (Owner n) -> OutputRows -> ByteString
unspentsPart network owners = \part ->
  if IntMap.null part.fields
    then unspentRowsJson texts part.rows
    else strict (foldMap (\u -> lit "," <> unspentJson network (maybeAddressJson u.address) u) (unspentValues owners part))
  where
    texts = ownerTexts [(strict (beforeHeight owner), strict (afterIndex owner)) | owner <- V.toList owners] (strict (tokenJson network mempty <> lit "}"))
    beforeHeight owner = lit "{\"address\":" <> maybeAddressJson owner.address <> lit ",\"block\":{\"height\":"
    afterIndex owner = lit ",\"pkscript\":\"" <> byteStringHex owner.script <> lit "\",\"value\":"
    strict = L.toStrict . rendered
{-# INLINEABLE unspentsPart #-}

-- | An unspent output, with the JSON of its address.
unspentJson :: (KnownNetwork n) => Network n -> Builder -> Unspent n -> Builder
unspentJson network address u =
  lit "{\"address\":"
    <> address
    <> pokes 192 (pokeLit ",\"block\":" >=> pokeBlockRef u.block >=> pokeLit ",\"txid\":" >=> pokeHash u.outpoint.hash.get.get >=> pokeLit ",\"index\":" >=> pokeW32 u.outpoint.index >=> pokeLit ",\"pkscript\":\"")
    <> byteStringHex u.script
    <> pokes 48 (pokeLit "\",\"value\":" >=> pokeW64 u.value.get)
    <> tokenJson network u.script
    <> lit "}"
{-# INLINEABLE unspentJson #-}

-- | The report of @\/health@ ("Haskoin.Indexer.Web.Health"): the bytes
-- of @toEncoding@ of haskoin-core, written straight into the buffer.
--
-- A report is small, but a monitor may ask for one many times a second,
-- and the encoder of haskoin-core goes through the pairs of bytewise for
-- every field of every check. Unlike the other answers, a report holds
-- sentences, and some carry the words of a failure from the node: each
-- text is escaped by bytewise (@textJson@).
healthJson :: Health -> Builder
healthJson h =
  lit "{\"ok\":"
    <> boolJson h.ok
    <> lit ",\"degraded\":"
    <> boolJson h.degraded
    <> lit ",\"text\":"
    <> textJson h.text
    <> lit ",\"checks\":"
    <> listJson checkJson h.checks
    <> lit "}"

-- | A check of a report: its type, its state, its text and its data.
checkJson :: Check -> Builder
checkJson c =
  lit "{\"type\":"
    <> kind
    <> lit ",\"ok\":"
    <> boolJson c.ok
    <> lit ",\"degraded\":"
    <> boolJson c.degraded
    <> lit ",\"text\":"
    <> textJson c.text
    <> lit ",\"data\":"
    <> body
    <> lit "}"
  where
    (kind, body) = case c.detail of
      ServiceDetail s -> (lit "\"service\"", serviceJson s)
      PreparationDetail p -> (lit "\"preparation\"", preparationJson p)
      NodeDetail n -> (lit "\"node\"", nodeJson n)
      BlocksDetail b -> (lit "\"blocks\"", blocksHealthJson b)
      MempoolDetail m -> (lit "\"mempool\"", mempoolJson m)
      -- The check of wallet mode: data of its own, which bytewise writes
      OtherDetail named value -> (textJson named, valueJson value)
      -- Checks that the indexer never makes: no fleet and no price service
      other@(FleetDetail f) -> (textJson (checkType other), valueJson f)
      other@(PricesDetail p) -> (textJson (checkType other), valueJson p)

-- | The data of the check @service@.
serviceJson :: ServiceHealth -> Builder
serviceJson s =
  lit "{\"version\":"
    <> textJson s.version
    <> lit ",\"net\":"
    <> textJson s.net
    <> lit ",\"time\":"
    <> isoTimeJson s.time
    <> lit "}"

-- | Seconds since 1970 as an ISO 8601 time in UTC, to the second, between
-- quotes: the text of @isoTime@ of haskoin-core, such as
-- @\"2026-12-15T10:00:00Z\"@, from the same calendar ('toGregorian'). The
-- year needs no padding: no time of a 'Word64' is before 1970. A year
-- past 9999 is written with all its digits, as haskoin-core does.
isoTimeJson :: Word64 -> Builder
isoTimeJson seconds =
  char7 '"'
    <> integerDec year
    <> char7 '-'
    <> twoDigits month
    <> char7 '-'
    <> twoDigits day
    <> char7 'T'
    <> twoDigits (fromIntegral hours)
    <> char7 ':'
    <> twoDigits (fromIntegral (inHour `div` 60))
    <> char7 ':'
    <> twoDigits (fromIntegral (inHour `mod` 60))
    <> lit "Z\""
  where
    (days, inDay) = seconds `divMod` 86400
    (hours, inHour) = inDay `divMod` 3600
    -- 1970-01-01 is the day 40587 of the Modified Julian calendar
    (year, month, day) = toGregorian (ModifiedJulianDay (toInteger days + 40587))

-- | A number from 0 to 99 in two digits.
twoDigits :: Int -> Builder
twoDigits n = char7 (toEnum (48 + n `div` 10)) <> char7 (toEnum (48 + n `mod` 10))

-- | The data of the check @preparation@, of wallet mode.
preparationJson :: PreparationHealth -> Builder
preparationJson p =
  lit "{\"phase\":"
    <> phaseJson p.phase
    <> lit ",\"rpc\":"
    <> boolJson p.rpc
    <> lit ",\"synced\":"
    <> boolJson p.synced
    <> lit ",\"headers\":"
    <> maybeJson word32Dec p.headers
    <> lit ",\"blocks\":"
    <> maybeJson word32Dec p.blocks
    <> lit ",\"index\":"
    <> maybeJson word32Dec p.index
    <> lit ",\"step\":"
    <> maybeJson textJson p.step
    <> lit ",\"problem\":"
    <> maybeJson textJson p.problem
    <> lit ",\"rebuild\":"
    <> maybeJson textJson p.rebuild
    <> lit "}"

-- | The name of a phase of the preparation, as haskoin-core writes it.
phaseJson :: PreparePhase -> Builder
phaseJson = \case
  PrepareStarting -> lit "\"starting\""
  PrepareAsking -> lit "\"asking\""
  PrepareWaitingForNode -> lit "\"waiting-for-node\""
  PrepareWaitingForDownload -> lit "\"waiting-for-download\""
  PrepareWaitingForIndex -> lit "\"waiting-for-index\""
  PrepareBootstrap -> lit "\"bootstrap\""

-- | The data of the check @node@.
nodeJson :: NodeHealth -> Builder
nodeJson n =
  lit "{\"rpc\":"
    <> boolJson n.rpc
    <> lit ",\"zmq\":"
    <> boolJson n.zmq
    <> lit ",\"synced\":"
    <> boolJson n.synced
    <> lit ",\"following\":"
    <> boolJson (following n)
    <> lit ",\"stop\":"
    <> maybeJson textJson n.stop
    <> lit ",\"checking\":"
    <> maybeJson (\(done, total) -> lit "{\"done\":" <> intDec done <> lit ",\"total\":" <> intDec total <> lit "}") n.checking
    <> lit ",\"reorganising\":"
    <> boolJson n.reorganising
    <> lit "}"

-- | The data of the check @blocks@: @-1@ for a @max-age@ of no limit.
blocksHealthJson :: BlocksHealth -> Builder
blocksHealthJson b =
  lit "{\"headers\":"
    <> maybeJson word32Dec b.headers
    <> lit ",\"blocks\":"
    <> word32Dec b.blocks
    <> lit ",\"lag\":"
    <> maybeJson integerDec (blocksLag b)
    <> lit ",\"max-lag\":"
    <> word32Dec b.maxLag
    <> lit ",\"age\":"
    <> int64Dec b.age
    <> lit ",\"max-age\":"
    <> maybe (lit "-1") word64Dec b.maxAge
    <> lit "}"

-- | The data of the check @mempool@.
mempoolJson :: MempoolHealth -> Builder
mempoolJson m =
  lit "{\"synced\":"
    <> boolJson m.synced
    <> lit ",\"primed\":"
    <> boolJson m.primed
    <> lit ",\"restoring\":"
    <> boolJson m.restoring
    <> lit ",\"dirty\":"
    <> boolJson m.dirty
    <> lit ",\"known\":"
    <> word32Dec m.known
    <> lit ",\"held\":"
    <> word32Dec m.held
    <> lit ",\"pending\":"
    <> word32Dec m.pending
    <> lit ",\"max-pending\":"
    <> word32Dec m.maxPending
    <> lit ",\"age\":"
    <> int64Dec m.age
    <> lit ",\"max-age\":"
    <> int64Dec m.maxAge
    <> lit "}"

-- | A text as a string of JSON, escaped as bytewise escapes it: a quote, a
-- backslash and the control characters, with the rest in UTF-8.
textJson :: Text -> Builder
textJson = fromEncoding . Json.text

-- | A value as bytewise writes it, for what this module does not write
-- itself.
valueJson :: (ToJSON a) => a -> Builder
valueJson = fromEncoding . toEncoding

-- | A value that may be absent, or @null@.
maybeJson :: (a -> Builder) -> Maybe a -> Builder
maybeJson = maybe (lit "null")

-- | The address of a script, or @null@ for a script without one.
maybeAddressJson :: (KnownNetwork n) => Maybe (Address n) -> Builder
maybeAddressJson = maybeJson addrJson
{-# INLINEABLE maybeAddressJson #-}

-- | The CashTokens of an output script, on the networks of Bitcoin Cash
-- only, as haskoin-core writes them: rare, and left to bytewise.
tokenJson :: (KnownNetwork n) => Network n -> ByteString -> Builder
tokenJson network script
  | isJust network.cashAddrPrefix = lit ",\"token\":" <> valueJson (scriptTokens network script)
  | otherwise = mempty
{-# INLINEABLE tokenJson #-}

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
hexJson bytes = lit "\"" <> bytesHex bytes <> lit "\""

-- | The bytes of an answer. The first buffer is of 2 kB, under the size
-- (some 3.2 kB) from which the garbage collector takes a buffer of pinned
-- memory under the lock of its storage manager, as the 4 kB of
-- 'Data.ByteString.Builder.toLazyByteString' are; the next one is of 32
-- kB, and each one after it is 8 times the one before, up to 256 kB:
-- Warp sends each buffer with calls of the system of its own. The buffers
-- are not trimmed: the body lives only until it is sent.
rendered :: Builder -> L.ByteString
rendered = toLazyByteStringWith (customStrategy next 2048 (\_ _ -> False)) L.empty
  where
    next = \case
      Nothing -> newBuffer 2048
      Just (buffer, least) -> newBuffer (max least (min (8 * defaultChunkSize) (max defaultChunkSize (8 * bufferSize buffer))))
