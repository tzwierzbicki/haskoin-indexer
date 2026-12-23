{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The chain of the test data of Bitcoin Cash (@test\/data\/bch-regtest@),
-- step by step, whose README lists the same cases: the trial makes it, and
-- so does the generator of the data ("Trial.Cash.TestData"). Outputs of every kind of script, tokens of every kind on
-- each kind of script, outputs whose script starts with 0xef before the
-- tokens came, blocks whose transactions spend a later transaction of the
-- same block, stale blocks and blocks received out of order.
--
-- Each step makes the same transactions and blocks at each run, in the
-- same order: the files of the test data are the same, byte for byte. A
-- change that moves one hash changes the test data.
module Trial.Cash.Scenario
  ( runScenario,
    Output,
    plain,
    tokens,
    fungible,
    withNft,
    categoryOf,
  )
where

import Control.Monad (forM_, replicateM, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise.Json (Value (..))
import Data.IORef (readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import Haskoin.Block.Common (Block (..))
import Haskoin.Script.CashToken (NFToken (..), TokenAmount (..), TokenCapability (..), TokenData (..), maxTokenAmount)
import Haskoin.Transaction.Common (TxHash, hexToTxHash)
import Haskoin.Util (encodeHex)
import Trial.Cash.Chain
import Trial.Cash.Kit
import Trial.Cash.Tx
import Trial.Rpc (callNode, firstOf, shown, text)

-- | An output to make: its amount, its lock and maybe tokens.
type Output = (Integer, Lock, Maybe TokenData)

-- | An output of an amount and a lock, with no tokens.
plain :: Integer -> Lock -> Output
plain amount lock = (amount, lock, Nothing)

-- | An output with tokens.
tokens :: Integer -> Lock -> TokenData -> Output
tokens amount lock token = (amount, lock, Just token)

-- | Fungible tokens of a category.
fungible :: TxHash -> Word64 -> TokenData
fungible category amount = TokenData {category, amount = TokenAmount amount, nft = Nothing}

-- | Fungible tokens, maybe none, beside a non-fungible token of a
-- capability and a commitment.
withNft :: TxHash -> Word64 -> TokenCapability -> ByteString -> TokenData
withNft category amount capability commitment =
  TokenData {category, amount = TokenAmount amount, nft = Just NFToken {capability, commitment}}

-- | The category of the tokens that a transaction creates, from its id.
categoryOf :: Text -> TxHash
categoryOf t = fromMaybe (error ("not a txid: " <> T.unpack t)) (hexToTxHash t)

-- | The category of the tokens of a coin that holds some.
categoryHeld :: Coin -> TxHash
categoryHeld c = maybe (error "a coin with no tokens") (.category) c.token

-- | One for each path of the amount compression of the undo data, and more.
specialAmounts :: [Integer]
specialAmounts =
  0
    : [10 ^ e | e <- [0 .. 9 :: Int]]
      <> [2, 9, 99, 546, 2 * coinSatoshis, 25 * coinSatoshis `div` 10, 25 * coinSatoshis, 123456789, 100000001, 99999999, 12345678, 87654321, 0xffffffff, 0x100000000]

-- | An OP_RETURN output of data.
dataLock :: ByteString -> Lock
dataLock payload = anyone "OP_RETURN data" (opReturn <> push payload)

-- | In a block, the first transaction comes before the second, whose
-- output it spends.
firstSpendsLater :: CashTx -> CashTx -> Bool
firstSpendsLater child parent = txid child < txid parent

-- | A transaction that spends coins to one lock, its fee 'fee', in the
-- place among the others of its block that a test asks.
spender :: Kit -> [Coin] -> Lock -> (CashTx -> Bool) -> IO (CashTx, [Coin])
spender k coins lock = ordered k coins [plain (total coins - fee) lock]

-- | The outputs that a later step spends, by name.
type Kept = Map Text Coin

-- | A kept output.
keptAs :: Kept -> Text -> Coin
keptAs kept name = fromMaybe (error ("no output kept as " <> T.unpack name)) (Map.lookup name kept)

-- | The whole chain of the test data, up to block 130.
runScenario :: Chain -> IO ()
runScenario chain = do
  coinbaseOfEveryKind chain -- heights 1 to 13
  earlyDisorderAndStaleBlocks chain -- heights 30 to 65
  fillTo chain 110 -- the coinbases of the first step are mature
  kinds <- beforeTokens chain -- heights 111 to 115
  kept <- tokenGenesis chain -- height 116
  spendsOfALaterTransaction chain -- height 117
  tokenSpendsFromTheMempool chain kinds kept -- height 118
  largeBlock chain -- height 119
  staleBlocksWithTokens chain kept -- heights 120 to 122
  lateDisorder chain -- heights 123 to 126
  fillTo chain 130

-- | A coinbase to each kind of script.
coinbaseOfEveryKind :: Chain -> IO ()
coinbaseOfEveryKind chain = forM_ chain.kit.coinbaseKinds $ \lock -> extend chain (Just lock) [] >>= noteCase chain ("coinbase pays: " <> lock.kind) . pure

-- | Blocks with a coinbase only: out of order, replaced, never connected.
earlyDisorderAndStaleBlocks :: Chain -> IO ()
earlyDisorderAndStaleBlocks chain = do
  let k = chain.kit
      mineMain = mine chain Nothing [] True
  fillTo chain 29
  group <- replicateM 3 mineMain
  announce chain group
  deliver chain (reverse group)
  noteCase chain "blocks received in the order 32, 31, 30" group
  fillTo chain 39
  fork <- tipOf chain
  first <- extend chain (Just k.pkhA) []
  checkout chain fork
  rivals <- replicateM 2 (mine chain (Just k.pkhB) [] False)
  deliver chain rivals -- depth 1: the rivals replace `first`
  checkout chain first
  back <- replicateM 2 (mine chain (Just k.pkhA) [] True)
  -- Depth 2: the node parks each block of `back` as it comes, because the
  -- branch leaves the best chain more than one block below its tip
  -- (-parkdeepreorg). It unparks the branch at once when the second block
  -- gives it more work, and `first` is connected a second time.
  deliver chain back
  noteCase chain "stale blocks that replaced block 40 (reorganisation of depth 1), then were replaced" rivals
  noteCase chain "block connected, replaced, then connected again: it has one undo record" [first]
  noteCase chain "blocks that replaced the stale blocks 40 and 41 (reorganisation of depth 2)" back
  fillTo chain 52
  mainTip <- tipOf chain
  at49 <- text <$> callNode chain.recorder "getblockhash" [Number 49]
  blocks <- readIORef chain.blocks
  checkout chain (blocks Map.! at49)
  unused <- replicateM 2 (mine chain (Just k.pkhB) [] False)
  deliver chain unused -- less work than the best chain: stored only
  checkout chain mainTip
  noteCase chain "stale blocks received and never connected, coinbase only" unused
  fillTo chain 59
  group' <- replicateM 6 mineMain
  announce chain group'
  deliver chain [group' !! i | i <- [1, 0, 5, 3, 4, 2]]
  noteCase chain "blocks received in the order 61, 60, 65, 63, 64, 62" group'

-- | Spends of each kind of coinbase, and outputs that only the rules from
-- before CashTokens allow: a script field that starts with 0xef. Gives
-- the output that a later step spends for its fee.
beforeTokens :: Chain -> IO Coin
beforeTokens chain = do
  let k = chain.kit
      cb = mature chain
      -- a category shown as the hash, as a transaction id is
      earlyToken = fungible (categoryOf (encodeHex (B.reverse (sha256Bytes "haskoin-indexer: a category before tokens")))) 1
  funds <- mapM cb [1, 2, 3]
  let cases =
        [ plain 1000 k.badPrefixShort,
          plain 1000 k.badPrefixAlone,
          tokens 1000 k.pkhA earlyToken,
          plain 1000 k.wpkhForm,
          plain 1000 k.wshForm,
          plain 1000 k.trForm,
          plain 0 (dataLock "haskoin-indexer")
        ]
      change = total funds - sum [a | (a, _, _) <- cases] - fee
  (t1, _) <- pay k funds (cases <> [plain change k.pkhA])
  block <- extend chain Nothing [t1]
  noteCase chain "spends coinbases: p2pkh, p2pkh of an uncompressed key, p2sh multisig" [block]
  noteCase
    chain
    "outputs whose script field starts with 0xef: a prefix cut short (ef00), 0xef alone, and a \
    \valid token prefix (made before CashTokens: never spendable)"
    [block]
  noteCase chain "outputs of the forms of P2WPKH, P2WSH and P2TR, and an OP_RETURN output" [block]
  -- Version 3 is allowed only before the upgrade of May 2023 (bad-txns-version after).
  c45 <- mapM cb [4, 5]
  (v3, _) <- payWith k TxShape {version = 3, locktime = 0, sequence = 0xffffffff} c45 [plain (100 * coinSatoshis - fee) k.pkhB]
  c6 <- cb 6
  (t2, _) <- pay k [c6] [plain (50 * coinSatoshis - fee) k.pkLongOdd]
  c7 <- cb 7
  (t3, _) <- pay k [c7] [plain (50 * coinSatoshis - fee) k.pkLongEven]
  c8to11 <- mapM cb [8, 9, 10, 11]
  (t4, made) <- pay k c8to11 [plain (200 * coinSatoshis - fee) k.pkhA]
  block' <- extend chain Nothing [v3, t2, t3, t4]
  noteCase
    chain
    "spends coinbases: p2pk with keys 02 and 03 (one transaction, version 3), uncompressed \
    \y even, y odd; bare multisig of 71 and of 267 bytes, OP_TRUE, empty script"
    [block']
  fillTo chain upgrade9Height
  firstOf "no output for the fees" made

-- | Two categories of tokens, with every kind of token on every kind of
-- script. Gives the token outputs that later steps spend, by name.
tokenGenesis :: Chain -> IO Kept
tokenGenesis chain = do
  let k = chain.kit
  genesis <- mature chain 13 -- its id becomes the category
  let a = categoryOf genesis.txid
      -- the category then holds the most it can
      huge = maxTokenAmount.get - (1000 + 2 ^ (32 :: Int) + 1 + 7 + 5)
      outputs =
        [ tokens 10000 k.pkhA (fungible a 1000),
          tokens 10000 k.pkhB (withNft a 0 NoCapability "\xc0\xff\xee"),
          tokens 10000 k.shMulti (withNft a (2 ^ (32 :: Int)) MutableCapability "\x01"),
          tokens 10000 k.sh32Multi (withNft a 0 MintingCapability ""),
          tokens 10000 k.pkhLong (withNft a 1 NoCapability ""),
          tokens 10000 k.pkEven (fungible a 7),
          tokens 10000 k.opTrueLock (withNft a 0 NoCapability (B.pack [0 .. 39])),
          tokens 10000 k.multisig (fungible a 5),
          tokens 10000 k.pkhA (withNft a 0 MutableCapability (B.pack [0 .. 127])),
          tokens 10000 k.pkhB (fungible a huge)
        ]
      change = genesis.amount - sum [x | (x, _, _) <- outputs] - fee
  (g1, aCoins) <- pay k [genesis] (outputs <> [plain change k.pkhA])
  let names = ["ft", "nft", "both p2sh", "minting p2sh32", "both no commitment", "p2pk", "op_true", "bare multisig", "128 bytes", "huge"]
  -- a P2SH32 coinbase, spent with its redeem script
  c12 <- mature chain 12
  let b = categoryOf c12.txid
  (g2, bCoins) <- pay k [c12] [tokens 10000 k.pkhA (withNft b 0 MintingCapability "\xb0"), tokens 10000 k.sh32Multi (fungible b 300), plain (c12.amount - 20000 - fee) k.pkhB]
  block <- extend chain Nothing [g1, g2]
  noteCase
    chain
    "token genesis of two categories: fungible, immutable, mutable and minting tokens, with and \
    \without commitment, on p2pkh, p2sh, p2sh32, p2pk, bare multisig and OP_TRUE; commitments \
    \of 40 and 128 bytes; fungible amounts of 2^32 and of nearly 2^63"
    [block]
  noteCase chain "spends a p2sh32 coinbase" [block]
  pure (Map.fromList ([("A " <> n, c) | (n, c) <- zip names aCoins] <> zip ["B minting", "B ft"] bCoins))

-- | Chains of transactions in one block, which orders them by id: a
-- transaction may spend an output of one that comes after it.
spendsOfALaterTransaction :: Chain -> IO ()
spendsOfALaterTransaction chain = do
  let k = chain.kit
      parentOf height = do
        c <- mature chain height
        pay k [c] [plain (10 * coinSatoshis) k.opTrueLock, plain (10 * coinSatoshis) k.opTrueLock, plain (c.amount - 20 * coinSatoshis - fee) k.pkhA]
  (p1, o1) <- parentOf 14
  (p2, o2) <- parentOf 15
  (p3, o3) <- parentOf 16
  (c1, _) <- spender k [o1 !! 0] k.pkhB (`firstSpendsLater` p1)
  (c2, _) <- spender k [o2 !! 0] k.pkhB (not . (`firstSpendsLater` p2))
  (d3, d3Made) <- spender k [o3 !! 0] k.dropTrue (not . (`firstSpendsLater` p3))
  (e3, _) <- spender k d3Made k.pkhB (\tx -> txid tx < txid p3 && txid p3 < txid d3)
  let (low, high) = if txid p1 < txid p2 then (p1, p2) else (p2, p1)
  (w, _) <- spender k [o1 !! 1, o2 !! 1] k.pkhA (\tx -> txid low < txid tx && txid tx < txid high)
  block <- extend chain Nothing [p1, p2, p3, c1, c2, d3, e3, w]
  let named = Map.fromList [(txid tx, n) | (tx, n) <- [(p1, "P1"), (p2, "P2"), (p3, "P3"), (c1, "C1"), (c2, "C2"), (d3, "D3"), (e3, "E3"), (w, "W")]]
      order = [named Map.! txid tx | tx <- drop 1 (parseBlock block.raw).txs]
  noteCase
    chain
    ("transactions that spend outputs of transactions after them, and before them, in the same block (order of the block: " <> T.intercalate ", " order <> ")")
    [block]

-- | Spends of token outputs of each kind of script, so that the undo data
-- holds tokens. The miner builds the block from its mempool.
tokenSpendsFromTheMempool :: Chain -> Coin -> Kept -> IO ()
tokenSpendsFromTheMempool chain feeCoin kept = do
  let k = chain.kit
      coin = keptAs kept
      a = categoryHeld (coin "A ft")
      b = categoryHeld (coin "B ft")
  (s1, s1Made) <- pay k [coin "A ft", coin "A nft"] [tokens 6000 k.pkhB (fungible a 600), tokens 6000 k.sh32Multi (fungible a 400), tokens 3000 k.pkhA (withNft a 0 NoCapability "\xc0\xff\xee")]
  (s2, _) <- pay k [coin "A minting p2sh32", feeCoin] [tokens 10000 k.sh32Multi (withNft a 0 MintingCapability ""), tokens 10000 k.pkhB (withNft a 0 NoCapability "\x02"), plain (feeCoin.amount - 10000 - fee) k.pkhA]
  (s3, _) <- pay k [coin "A op_true"] [(10000 - fee `div` 2, k.pkhA, (coin "A op_true").token)]
  (s4, _) <- pay k [coin "A both p2sh"] [tokens (10000 - fee `div` 2) k.pkhA (withNft a (2 ^ (32 :: Int)) MutableCapability "\x01\x02")]
  (s5, _) <- pay k [coin "B minting", coin "B ft"] [tokens 8000 k.pkhB (fungible b 300), tokens 7000 k.pkhA (withNft b 0 MintingCapability "\xb0")]
  s1Ft <- firstOf "no output of tokens" s1Made
  (s6, _) <- pay k [s1Ft] [tokens 4000 k.pkhA (fungible a 600)]
  block <- mineFromMempool chain k.pkhA [s1, s2, s3, s4, s5, s6]
  deliver chain [block]
  let first = if firstSpendsLater s6 s1 then "S6, the spender," else "S1, the spent,"
  noteCase
    chain
    ("spends of token outputs on p2pkh, p2sh, p2sh32 and OP_TRUE, and a token output spent in its own block (" <> first <> " comes first); a block from the mempool, whose coinbase claims the fees")
    [block]

-- | A block of 258 transactions: one with 256 outputs, 255 that each spend
-- one of them, and one with 255 inputs that spends theirs, in the order of
-- their ids, so that many spends point forwards and many backwards.
largeBlock :: Chain -> IO ()
largeBlock chain = do
  let k = chain.kit
  funds <- mapM (mature chain) [17, 18, 19]
  let amounts = specialAmounts <> [1000 + (n * 7919) `mod` 1999000 | n <- [0 .. 255 - toInteger (length specialAmounts) - 1]]
      change = total funds - sum amounts - fee
  (fanOut, fanned) <- pay k funds ([plain amount k.opTrueLock | amount <- amounts] <> [plain change k.pkhA])
  children <- mapM (\c -> pay k [c] [plain c.amount k.dropTrue]) (take 255 fanned)
  let made = concatMap snd children
  (fanIn, _) <- pay k made [plain (total made) k.pkhB]
  block <- extend chain Nothing ([fanOut] <> map fst children <> [fanIn])
  let txids = map txid (parseBlock block.raw).txs
      place = Map.fromList (zip txids [0 :: Int ..])
      at tx = place Map.! txid tx
      later = length [() | (tx, _) <- children, at tx < at fanOut] + length [() | (tx, _) <- children, at fanIn < at tx]
  noteCase
    chain
    ( "block of "
        <> shown (length txids)
        <> " transactions: one with 256 outputs of every special amount, 255 that spend one each, one with 255 inputs; "
        <> shown later
        <> " spends of a transaction later in the block, "
        <> shown (2 * 255 - later)
        <> " of an earlier one"
    )
    [block]

-- | A stale block that spends a token output, connected then replaced, and
-- one received and never connected.
staleBlocksWithTokens :: Chain -> Kept -> IO ()
staleBlocksWithTokens chain kept = do
  let k = chain.kit
      bare = keptAs kept "A bare multisig"
      bothNone = keptAs kept "A both no commitment"
  fork <- tipOf chain
  (x, _) <- pay k [bare] [tokens (10000 - fee `div` 2) k.pkhA (fungible (categoryHeld bare) 5)]
  stale <- mine chain (Just k.pkhB) [x] False
  deliver chain [stale]
  checkout chain fork
  first <- mine chain Nothing [] True
  second <- mine chain Nothing [] True
  deliver chain [first, second] -- depth 1: the stale block is connected, then replaced
  noteCase
    chain
    "stale block that spends a token output on a bare multisig script, connected then replaced \
    \(reorganisation of depth 1): the main chain never spends that output"
    [stale]
  noteCase chain "blocks that replaced it" [first, second]
  (y, _) <- pay k [bothNone] [(10000 - fee `div` 2, k.pkhB, bothNone.token)]
  checkout chain first
  unused <- mine chain (Just k.pkhB) [y] False
  deliver chain [unused] -- less work than the best chain: stored only
  checkout chain second
  noteCase chain "stale block with a token spend, received and never connected" [unused]
  void (extend chain Nothing [])

-- | Blocks received out of order.
lateDisorder :: Chain -> IO ()
lateDisorder chain = do
  group <- replicateM 4 (mine chain Nothing [] True)
  announce chain group
  deliver chain [group !! i | i <- [3, 1, 2, 0]]
  noteCase chain "blocks received in the order 126, 124, 125, 123" group
