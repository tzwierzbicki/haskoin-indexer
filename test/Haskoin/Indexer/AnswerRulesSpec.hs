{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The rules that the answers about an address and its transactions
-- keep, each tested over every way in which the indexer can hold the
-- chain.
--
-- One fact of the chain reaches a client by many paths. A transaction
-- sits in the base files of the settled blocks, in their recent files
-- after a fold, in the tip layer or in the mempool, and often in two of
-- them at once: an output of the base files that a block of the tip
-- spends, an output of the tip that the mempool spends. The whole index
-- answers, or wallet mode, on Bitcoin or on Bitcoin Cash. A fault of the
-- answers is most often a rule that holds on one of these paths and not
-- on its sibling. So this module is the one home of the rules, and each
-- rule is one group of tests, made from a table of paths: a new path is
-- one new row of its table, and it gets every rule.
--
-- The client of these rules is honest, and so is the node, which is the
-- user's own: haskoin-wallet, or a program that asks the routes of
-- @docs\/routes.md@ as they are written. A request that is forged or
-- strange, and a node that lies, are out: no rule here is about them.
-- An honest node still reorganises, and the indexer still stops and
-- starts, folds and joins: those are paths.
--
-- = The rules
--
-- Each rule names where it comes from: the manual (@docs\/@), the design
-- (@docs\/design\/@), or the Haddock of the module that words it.
--
-- 1. The balance of an address counts what the blocks and the mempool pay
--    it and spend of it: what the mempool spends of its confirmed outputs
--    leaves the confirmed amount, and what the mempool pays it and does
--    not spend is unconfirmed. (@docs\/routes.md@, \"Routes\": \"Every
--    answer joins the node's mempool to the chain\";
--    @docs\/design\/layers.md@, the last paragraph.)
-- 2. The balance of an address is its unspent outputs: @confirmed@ is the
--    sum of those of blocks, @unconfirmed@ the sum of those of the
--    mempool, and @utxo@ their count. (@docs\/routes.md@, \"Routes\":
--    \"an output that the mempool spends is no longer unspent\";
--    @docs\/design\/layers.md@, the last paragraph.)
-- 3. The count @txs@ of a balance is the count of the transactions that
--    the list of the address gives. (@docs\/design\/layers.md@: \"the
--    counts of transactions and of unspent outputs include the
--    mempool\".)
-- 4. In a list, the entries of the mempool come first, newest first, then
--    those of the blocks, newest first. (@docs\/routes.md@, \"Routes\":
--    \"an unconfirmed transaction comes first in a list\";
--    "Haskoin.Indexer.Answers", @addressTxs@ and @unspents@.)
-- 5. An output that an input of a block or of the mempool spends is not
--    unspent, and its transaction names that input as its spender.
--    (@docs\/routes.md@, \"Routes\"; "Haskoin.Indexer.Answers", the head:
--    \"each output of a transaction shows the input of the mempool that
--    spends it\".)
-- 6. An unconfirmed transaction is answered with its fee and, for each
--    input, the address and the amount of the output that it spends,
--    wherever the index holds that output.
--    (@docs\/design\/mempool-and-node.md@, the paragraph \"The mempool
--    layer\": \"These outputs are found in the transactions that come
--    with it, then in the mempool layer, then in the tip layer and the
--    settled files\".)
-- 7. A transaction is the same in the transactions of its block and by
--    its id, with the inputs of the mempool that spend its outputs.
--    (@docs\/routes.md@, the routes @\/transactions\/block\/HASH@ and
--    @\/transactions@; @docs\/design\/layers.md@: \"One reader then
--    serves both layers\".)
-- 8. A question about a list of addresses gets the answers of each
--    address: the balances in the order asked, and the unspent outputs in
--    one list, newest first. (@docs\/routes.md@, the parameter
--    @addresses@; "Haskoin.Indexer.Answers", @unspents@.)
-- 9. A page of a list is that part of the whole list: the entries after
--    @offset@ entries, @limit@ of them, at any offset.
--    (@docs\/routes.md@, \"Limits\"; "Haskoin.Indexer.Answers",
--    @Limits@: \"the start is applied first, then the offset, then the
--    limit\".)
-- 10. A list that starts at a transaction is the whole list from that
--    transaction on, and a list that starts at a block is the whole list
--    from the last transaction of that block on, with no unconfirmed
--    entry. An offset counts from the start. The start is named as a
--    client names it: by the id of the transaction, or by the height.
--    (@docs\/routes.md@, the parameter @height@;
--    "Haskoin.Indexer.Answers", @Start@; "Haskoin.Indexer.Web.Answers",
--    @layerStart@.)
--
-- Older specs test these rules over every path, so they have no rows
-- here:
--
-- 11. With no unconfirmed transaction, every answer is the same wherever
--    the blocks sit: after a first build, with a tip layer, after a fold,
--    a join, a restart, a reorganisation and a stop in the middle of a
--    fold or of a join. "Haskoin.Indexer.FollowSpec",
--    "Haskoin.Indexer.Follow.RememberedSpec" and
--    "Haskoin.Indexer.Follow.LoopSpec" on Bitcoin,
--    "Haskoin.Indexer.IdOrderSpec" on Bitcoin Cash: each compares every
--    answer with those of a first build at the best block
--    ("Haskoin.Indexer.RegtestAnswers").
-- 12. Every answer of the settled files is what the node says of its
--    chain (@chain.json@), on both chains: "Haskoin.Indexer.AnswersSpec".
--    So rule 11 pins the other paths to the node too.
-- 13. Wallet mode answers a question about an address of the wallet as
--    the whole index does, byte for byte, or refuses it with a sentence:
--    "Haskoin.Indexer.Wallet.WebSpec" (both chains, at the last block and
--    before a fold, with and without a mempool),
--    "Haskoin.Indexer.Wallet.Follow.WebSpec" (while it follows) and
--    "Haskoin.Indexer.Wallet.RefusalsSpec". They compare with a whole
--    index that holds every block in its settled files, and on Bitcoin
--    Cash their mempool has no transaction with tokens: the rows of
--    wallet mode here get rules 1 to 5 and 8 to 10 too.
-- 14. A transaction that a block confirms, or that a block or the node
--    takes out of the mempool, is counted once or not at all, with its
--    descendants: "Haskoin.Indexer.Layers.MempoolSpec" and
--    "Haskoin.Indexer.FollowSpec" (the whole index),
--    "Haskoin.Indexer.TokensSpec" (Bitcoin Cash, from the mempool to a
--    block, back by a reorganisation, to a fold),
--    "Haskoin.Indexer.Wallet.Follow.PoolSpec" and
--    "Haskoin.Indexer.Wallet.Follow.StopsSpec" (wallet mode).
-- 15. Each answer is the JSON of haskoin-store, byte for byte:
--    "Haskoin.Indexer.Web.JsonSpec", "Haskoin.Indexer.Web.StoreWireSpec"
--    and "Haskoin.Indexer.WebSpec". The rules here read the record that
--    the routes ask ("Haskoin.Indexer.Web.Answers"), which both modes
--    fill.
-- 16. While the answers may lack a transaction of the node's mempool, a
--    check of @\/health@ fails or @restoring@ is true:
--    "Haskoin.Indexer.WebSpec" (every state of the whole index and of
--    wallet mode), and "Haskoin.Indexer.Follow.NodeSpec" (a node that
--    still loads the mempool of its drive, Bitcoin Core and Bitcoin Cash
--    Node).
--
-- The answers are whole only while the follower keeps up with its node.
-- These rules of the follower have the same siblings, the follower of
-- Bitcoin Core, the one of Bitcoin Cash Node and the one of wallet mode,
-- and a review found each of them kept by some and broken by another.
-- Each path has its tests in the spec of its follower:
--
-- 17. A transaction of the node's mempool that was left out, because the
--    index did not have an output that it spends, joins the answers once
--    the index has that output, and the count of the transactions held
--    goes back to 0. "Haskoin.Indexer.Follow.LoopSpec" (Bitcoin Core,
--    beside a node that the test serves: after a read of the whole
--    mempool, after a run of messages, and one read a block at most for a
--    transaction that no block frees), "Haskoin.Indexer.Follow.NodeSpec"
--    (Bitcoin Cash Node: each comparison reads again the transactions of
--    the node's list that the mempool lacks; the parts, not a run),
--    "Haskoin.Indexer.Wallet.Follow.StepsSpec" and
--    "Haskoin.Indexer.Wallet.Follow.PoolSpec" (wallet mode: a pending
--    entry joins at the next change).
-- 18. A node whose best block is below the index's, on the same chain,
--    is waited for: the index does not stop, and has every block again
--    when the node has. "Haskoin.Indexer.FollowSpec",
--    "Haskoin.Indexer.Follow.LoopSpec" and
--    "Haskoin.Indexer.LeftBlocksSpec" (the whole index: a block in
--    memory, a settled block, beside a real node), and
--    "Haskoin.Indexer.Wallet.Follow.CourseSpec" and
--    "Haskoin.Indexer.Wallet.Follow.StepsSpec" (wallet mode).
-- 19. A record of the node's files that the node was writing when the
--    follower first read it is read again once it is whole.
--    "Haskoin.Indexer.FollowSpec" (an undo record, read half at a start
--    and by a later call, and a block without its undo data yet). Wallet
--    mode reads no file of the node.
--
-- One more rule of the answers has rows here. A review found it kept by
-- the whole index and broken by wallet mode, which refused such an id:
-- haskoin-wallet asks for the transactions that its database names, and
-- its sync failed on an id that the index never held, after a change of
-- server.
--
-- 20. An id that the index holds in no block and not in the mempool is
--    left out of the transactions asked by id, and of the raw ones: the
--    answer gives the others, and is no refusal. (@docs\/routes.md@,
--    \"Routes\": \"An id that the indexer does not hold is left out of
--    the answer\"; @docs\/design\/wallet\/answers.md@, \"A transaction
--    id that the index does not hold\".)
--    "Haskoin.Indexer.Wallet.RefusalsSpec" has the id
--    of a confirmed transaction of another wallet, which the whole index
--    holds and wallet mode does not.
--
-- = The tables
--
-- A path has two parts. A t'Holding' is how the index holds the chain: a
-- row of 'holdings'. A t'Case' is what the mempool holds, on a chain at a
-- height: its facts are in 'truth', written by hand from the node's own
-- account of the chain (@chain.json@) and from the unconfirmed
-- transactions of "Haskoin.Indexer.MempoolTxs". A cell is a holding with
-- a case of its chain, and every cell of a case must give the same
-- answers: the expectation is a literal of the case, never of the
-- holding.
--
-- A row leaves out a cell that an older spec has: its @elsewhere@ names
-- the cell, and the comment of the row names the spec. The whole index
-- of Bitcoin Cash that holds block 117 alone in its tip layer is no row:
-- "Haskoin.Indexer.TokensSpec" follows the same transaction there.
--
-- The whole index reads the transactions of a case as the follower of
-- its node reads the node's mempool ('loadMempool'): it finds the outputs
-- that they spend in what it holds. It reads them when it holds the
-- chain as the row says, but in the row whose name says when they came.
-- Wallet mode is given them with their outputs, as its node gives them.
module Haskoin.Indexer.AnswerRulesSpec (spec) where

import Control.Exception (bracket)
import Control.Monad (forM, forM_, void, when)
import Data.ByteString.Short (fromShort)
import Data.List (sort, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Ord (Down (..))
import Data.Word (Word32, Word64)
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Answers (Limits (..), Start)
import Haskoin.Indexer.Build.FirstBuild qualified as FirstBuild
import Haskoin.Indexer.Build.Runs (builtIndex, builtIndexAs)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Follow (FollowSettings (..), Follower, Joining (..), changeMempool, describeFollowFailure, followChain, joinBeside, withFollower, withLayers)
import Haskoin.Indexer.Follow.Node (loadMempool)
import Haskoin.Indexer.Hex (blockHash, txHash)
import Haskoin.Indexer.Layers (Layers (..), setMempool)
import Haskoin.Indexer.Layers.Mempool (Member (..))
import Haskoin.Indexer.Layers.Tip (tipHeight)
import Haskoin.Indexer.MempoolTxs (Pooled (..), child, fan, fanA, fanB, fanC, fanD, fromChainOf, mempoolOn, mh5c, spend, sweep)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder, openBlocksFolder)
import Haskoin.Indexer.RegtestAddresses (named, namedAs)
import Haskoin.Indexer.RegtestAnswers (addressTxsFrom, unspentsFrom)
import Haskoin.Indexer.RegtestData (Fixture (..), bitcoinRegtest, blocksFolder, blocksFolderOf, cashRegtest, grownTo, grownToFrom, hashAt, loadChain, loadChainFrom, loadStale, regtestFiles, stale210, withFolderFrom, withFolderOf)
import Haskoin.Indexer.RegtestIndex (Regtest (..), followerSettings, settledAt, withIndexAt, withIndexCopy, withRegtestIndex)
import Haskoin.Indexer.RestNode (loadRestChain)
import Haskoin.Indexer.Settled.FullTxs (FoundTxs, foundTransactions)
import Haskoin.Indexer.Settled.Index (Failure, Index (..), SortedPair (..))
import Haskoin.Indexer.Wallet.Followed (followedWhere, sourceOfFollowed)
import Haskoin.Indexer.Wallet.Index (closeWallet, newestHeight, walletStore)
import Haskoin.Indexer.Wallet.Store (storeHeight)
import Haskoin.Indexer.Web.Answers (Answers (..), layerAnswers, noNode, withAnswers)
import Haskoin.Indexer.Web.Health (defaultHealthLimits)
import Haskoin.Network.Constants (KnownNetwork, bchRegTest, btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.Data (Balance (..), BlockRef (..), Spender (..), StoreInput (..), StoreOutput (..), Transaction (..), TxRef (..), Unspent (..))
import Haskoin.Store.WebCommon (StartParam (..))
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..), TxHash (..))
import Test.Hspec

spec :: Spec
spec = aroundAll withHoldings $ do
  holdingSpec
  balanceSpec
  unspentSumSpec
  txCountSpec
  newestFirstSpec
  spentSpec
  inputsSpec
  sameTxSpec
  listSpec
  pageSpec
  startSpec
  absentIdSpec

{- The cases -}

-- | The chain of a path, with the type of its network.
data Chain (n :: Net) where
  Bitcoin :: Chain 'BtcRegTest
  BitcoinCash :: Chain 'BchRegTest

deriving instance Eq (Chain n)

deriving instance Show (Chain n)

-- | What the mempool holds, on a chain at a height. The first four are on
-- the regtest chain of Bitcoin Core at block 240, the last one on the
-- regtest chain of Bitcoin Cash Node at block 117.
-- The type of a case is the network of its chain, so that its addresses
-- and its transactions cannot be asked of the other chain.
data Case (n :: Net) where
  -- | 'spend': a payment that spends an output of block 206 and pays
  -- change back to its address
  Payment :: Case 'BtcRegTest
  -- | 'spend' and 'child', which spends that change
  ChangeSpent :: Case 'BtcRegTest
  -- | 'fan' and its four descendants, on the same output of block 206
  Family :: Case 'BtcRegTest
  -- | 'sweep': a payment that spends two outputs of one address, of
  -- blocks 215 and 124, and pays change back to it
  TwoPlaces :: Case 'BtcRegTest
  -- | Transaction 4 of block 118, which spends two outputs with tokens
  -- of block 116 and pays three outputs with tokens
  Tokens :: Case 'BchRegTest

deriving instance Eq (Case n)

deriving instance Ord (Case n)

deriving instance Show (Case n)

-- | The chain of a case.
chainOf :: Case n -> Chain n
chainOf Payment = Bitcoin
chainOf ChangeSpent = Bitcoin
chainOf Family = Bitcoin
chainOf TwoPlaces = Bitcoin
chainOf Tokens = BitcoinCash

-- | The data of the node of a chain.
fixtureOf :: Chain n -> Fixture n
fixtureOf Bitcoin = bitcoinRegtest
fixtureOf BitcoinCash = cashRegtest

-- | A case in the words of a test name.
nameOf :: Case n -> String
nameOf Payment = "a payment with change in the mempool"
nameOf ChangeSpent = "a payment and the spend of its change in the mempool"
nameOf Family = "a family of five transactions in the mempool"
nameOf TwoPlaces = "a payment that spends a new and an old output of one address in the mempool"
nameOf Tokens = "a payment of tokens in the mempool"

-- | The unconfirmed transactions of a case, in the order they came.
txsOf :: Case n -> IO [Pooled n]
txsOf Payment = pure [spend]
txsOf ChangeSpent = pure [spend, child]
txsOf Family = pure [fan, fanA, fanB, fanC, fanD]
txsOf TwoPlaces = pure [sweep]
txsOf Tokens = (: []) <$> fromChainOf cashRegtest 118 4 1750150000

-- | What is true of a case, whatever holds its chain.
data Truth (n :: Net) = Truth
  { -- | the address that the rules ask about
    subject :: Address n,
    balance :: Balance n,
    -- | The balance of another address that the case pays: one that no
    -- block pays, but for the case of Bitcoin Cash.
    other :: Balance n,
    -- | its three newest transactions
    newestTxs :: [TxRef],
    -- | its three newest unspent outputs: where, which, how much
    newestUnspent :: [(BlockRef, OutPoint, Word64)],
    -- | Outputs that the case spends: the address, the output, and the
    -- input that spends it. The first one is an output of a block.
    spent :: [(Address n, OutPoint, Spender)],
    -- | the block of the first of them
    spentIn :: BlockHash,
    -- | An unconfirmed transaction: its id, the address and the amount of
    -- the output that each of its inputs spends, and its fee.
    unconfirmed :: (TxHash, [(Maybe (Address n), Word64)], Word64),
    -- | the addresses of a question about several
    listed :: [Address n],
    -- | the count of their unspent outputs
    listedUnspent :: Int
  }

-- | The facts of each case. Those of the chains are in @chain.json@ of
-- @test\/data\/regtest@ and of @test\/data\/bch-regtest@: at block 240,
-- mqxi has 260 transactions, has received 8,549,861,723 and holds
-- 5,999,989,223 in 4 outputs, of blocks 206, 133, 124 and 121; bcrt1qf8my
-- has 184 transactions, has received 215,524,593,804 and holds
-- 168,220,669,865 in 44 outputs. Those of the transactions are in the
-- head of "Haskoin.Indexer.MempoolTxs".
truth :: Case n -> Truth n
truth Payment =
  Truth
    { subject = mqxi,
      -- 5,999,989,223 - 2,499,990,000 that 'spend' spends = 3,499,999,223;
      -- 1,000,000,000 of change; 4 - 1 + 1 outputs; 260 + 1 transactions;
      -- 8,549,861,723 + 1,000,000,000 received
      balance =
        Balance
          { address = mqxi,
            confirmed = Satoshi 3499999223,
            unconfirmed = Satoshi 1000000000,
            utxo = 4,
            txs = 261,
            received = Satoshi 9549861723
          },
      -- 'spend' pays mh5C 1,499,980,000
      other =
        Balance
          { address = mh5c,
            confirmed = Satoshi 0,
            unconfirmed = Satoshi 1499980000,
            utxo = 1,
            txs = 1,
            received = Satoshi 1499980000
          },
      newestTxs = [TxRef (MemRef 1750150000) spendId, TxRef (BlockRef 209 1) tx209, TxRef (BlockRef 206 1) tx206],
      newestUnspent = [(MemRef 1750150000, OutPoint spendId 0, 1000000000), (BlockRef 133 1, OutPoint tx133 0, 499999223), (BlockRef 124 1, OutPoint tx124 0, 2000000000)],
      spent = [(mqxi, OutPoint tx206 1, Spender spendId 0)],
      spentIn = block206,
      -- 2,499,990,000 - 1,000,000,000 - 1,499,980,000 = 10,000
      unconfirmed = (spendId, [(Just mqxi, 2499990000)], 10000),
      listed = [mqxi, qf8my],
      -- 4 of mqxi and 44 of bcrt1qf8my
      listedUnspent = 48
    }
truth ChangeSpent =
  Truth
    { subject = mqxi,
      -- 'child' spends the change: nothing unconfirmed, 4 - 1 outputs,
      -- 260 + 2 transactions
      balance =
        Balance
          { address = mqxi,
            confirmed = Satoshi 3499999223,
            unconfirmed = Satoshi 0,
            utxo = 3,
            txs = 262,
            received = Satoshi 9549861723
          },
      -- 1,499,980,000 of 'spend' + 999,990,000 of 'child' = 2,499,970,000
      other =
        Balance
          { address = mh5c,
            confirmed = Satoshi 0,
            unconfirmed = Satoshi 2499970000,
            utxo = 2,
            txs = 2,
            received = Satoshi 2499970000
          },
      newestTxs = [TxRef (MemRef 1750150100) childId, TxRef (MemRef 1750150000) spendId, TxRef (BlockRef 209 1) tx209],
      newestUnspent = oldOfMqxi,
      spent = [(mqxi, OutPoint tx206 1, Spender spendId 0), (mqxi, OutPoint spendId 0, Spender childId 0)],
      spentIn = block206,
      -- 1,000,000,000 - 999,990,000 = 10,000
      unconfirmed = (childId, [(Just mqxi, 1000000000)], 10000),
      listed = [mqxi, qf8my],
      -- 3 of mqxi and 44 of bcrt1qf8my
      listedUnspent = 47
    }
truth Family =
  Truth
    { subject = mqxi,
      -- 'fan' spends the 2,499,990,000 and pays mqxi 800,000,000, which
      -- 'fanA' spends: nothing unconfirmed, 4 - 1 outputs, 260 + 2
      -- transactions, 8,549,861,723 + 800,000,000 received
      balance =
        Balance
          { address = mqxi,
            confirmed = Satoshi 3499999223,
            unconfirmed = Satoshi 0,
            utxo = 3,
            txs = 262,
            received = Satoshi 9349861723
          },
      -- The five pay mh5C 700,000,000 + 999,980,000 ('fan') + 799,990,000
      -- ('fanA') + 1,499,980,000 ('fanB') + 999,970,000 ('fanC') +
      -- 999,960,000 ('fanD') = 5,999,880,000. Only the outputs of 'fanB'
      -- and of 'fanD' are not spent: 1,499,980,000 + 999,960,000 =
      -- 2,499,940,000.
      other =
        Balance
          { address = mh5c,
            confirmed = Satoshi 0,
            unconfirmed = Satoshi 2499940000,
            utxo = 2,
            txs = 5,
            received = Satoshi 5999880000
          },
      newestTxs = [TxRef (MemRef 1750150500) fanAId, TxRef (MemRef 1750150400) fanId, TxRef (BlockRef 209 1) tx209],
      newestUnspent = oldOfMqxi,
      spent = [(mqxi, OutPoint tx206 1, Spender fanId 0), (mqxi, OutPoint fanId 1, Spender fanAId 0)],
      spentIn = block206,
      -- 'fanB' spends output 0 of 'fan' and the output of 'fanA':
      -- 700,000,000 + 799,990,000 - 1,499,980,000 = 10,000
      unconfirmed = (txHash "da3657ee94f423a6668930686357dc15bc7956268bd8f4e52e21a1c865d832ee", [(Just mh5c, 700000000), (Just mh5c, 799990000)], 10000),
      listed = [mqxi, qf8my],
      listedUnspent = 47
    }
  where
    fanId = txHash "382824fe754f6445094f16fe3b6b9837fde23306383f69c94a5dc0a87af29f00"
    fanAId = txHash "f069d506b3b19f49cc0844ab64e6ee4ba980f0d6dde41fb52b8bd3a59c3ab259"
truth TwoPlaces =
  Truth
    { subject = qf8my,
      -- 168,220,669,865 - 9,999,970,000 - 2,999,990,000 = 155,220,709,865;
      -- 1,000,000,000 of change; 44 - 2 + 1 outputs; 184 + 1
      -- transactions; 215,524,593,804 + 1,000,000,000 received
      balance =
        Balance
          { address = qf8my,
            confirmed = Satoshi 155220709865,
            unconfirmed = Satoshi 1000000000,
            utxo = 43,
            txs = 185,
            received = Satoshi 216524593804
          },
      -- 'sweep' pays mh5C 11,999,950,000
      other =
        Balance
          { address = mh5c,
            confirmed = Satoshi 0,
            unconfirmed = Satoshi 11999950000,
            utxo = 1,
            txs = 1,
            received = Satoshi 11999950000
          },
      -- The coinbases of blocks 235 and 229 pay bcrt1qf8my 2,500,000,000
      newestTxs = [TxRef (MemRef 1750150900) sweepId, TxRef (BlockRef 235 0) coinbase235, TxRef (BlockRef 229 0) coinbase229],
      newestUnspent = [(MemRef 1750150900, OutPoint sweepId 0, 1000000000), (BlockRef 235 0, OutPoint coinbase235 0, 2500000000), (BlockRef 229 0, OutPoint coinbase229 0, 2500000000)],
      spent = [(qf8my, OutPoint tx215 0, Spender sweepId 0), (qf8my, OutPoint tx124 1, Spender sweepId 1)],
      spentIn = blockHash "70f7300967a2a738e662961190881487aea929e2840b395b094b9a9fc448b8f3",
      -- 9,999,970,000 + 2,999,990,000 - 1,000,000,000 - 11,999,950,000 = 10,000
      unconfirmed = (sweepId, [(Just qf8my, 9999970000), (Just qf8my, 2999990000)], 10000),
      listed = [mqxi, qf8my],
      -- 4 of mqxi and 43 of bcrt1qf8my
      listedUnspent = 47
    }
  where
    sweepId = txHash "6ebaf6719d27c29417bdbee00622529592ee1d5877ef89f81c1f44de8e57f0f9"
    coinbase235 = txHash "c376b7105be7690ebb796b6612941224861eacbcfcdf440f8f955be2d85aca88"
    coinbase229 = txHash "b748d7d0908d2b4633ad09c2eb75755cfe2e95fbf06d93654580471f7a966407"
    tx215 = txHash "c10ffbc13724f1d541eff7ac27b1f9c14e1c46b178ff630c80bbbb6e7072976c"
truth Tokens =
  Truth
    { subject = qputs,
      -- At block 117, qputs has 37 transactions, has received
      -- 195,999,855,000 and holds 185,999,855,000 in 38 outputs. The
      -- transaction spends its output of 10,000 with 1,000 tokens and
      -- pays it 3,000 with an NFT: 185,999,855,000 - 10,000 confirmed,
      -- 38 - 1 + 1 outputs, 37 + 1 transactions, 195,999,855,000 + 3,000
      -- received. No amount has the mark of the tokens.
      balance =
        Balance
          { address = qputs,
            confirmed = Satoshi 185999845000,
            unconfirmed = Satoshi 3000,
            utxo = 38,
            txs = 38,
            received = Satoshi 195999858000
          },
      -- At block 117, pvhz has 3 transactions, has received 5,000,020,000
      -- and holds 20,000 in 2 outputs with tokens. The transaction pays
      -- it 6,000 with tokens.
      other =
        Balance
          { address = pvhz,
            confirmed = Satoshi 20000,
            unconfirmed = Satoshi 6000,
            utxo = 3,
            txs = 4,
            received = Satoshi 5000026000
          },
      newestTxs = [TxRef (MemRef 1750150000) tokenTx, TxRef (BlockRef 117 8) tx117at8, TxRef (BlockRef 117 7) tx117at7],
      newestUnspent = [(MemRef 1750150000, OutPoint tokenTx 2, 3000), (BlockRef 117 8, OutPoint tx117at8 2, 2999990000), (BlockRef 117 7, OutPoint tx117at7 0, 1999990000)],
      spent = [(qputs, OutPoint tx116 0, Spender tokenTx 0), (qr9g, OutPoint tx116 1, Spender tokenTx 1)],
      spentIn = blockHash "62c8983eeeef1d52ad66a3f1c18d9e66c14b2ad423a2c707b794c4a93de90388",
      -- 10,000 + 10,000 - 6,000 - 6,000 - 3,000 = 5,000
      unconfirmed = (tokenTx, [(Just qputs, 10000), (Just qr9g, 10000)], 5000),
      listed = [qputs, qr9g, pvhz],
      -- 38 of qputs; 32 of qr9g, which loses an output and gains one;
      -- 2 + 1 of pvhz
      listedUnspent = 73
    }
  where
    tokenTx = txHash "3ea2cca971848a9a6e37055611bc1f9c27f55cddfdce34af5829b44a5865883b"
    tx116 = txHash "5978ffc3f055a296b815a9c13a7c0f140ec59c94c6858e6ef2ca8aaac947fc8a"
    tx117at8 = txHash "e5b06b97384ad65570c48e55c4c4c8ed7572a7df2b2610b765d97c921ef79313"
    tx117at7 = txHash "c0bd19d33d219e834ab23fab5fe235fcf4226281271433ef831917f7a687ad9b"
    qputs = namedAs bchRegTest "bchreg:qputsccsykcwcwv8gq25r8xkk255p0lwzq6qdrxf2r"
    qr9g = namedAs bchRegTest "bchreg:qr9gqc9f8ur7emwpn9n0auv325xqza8vtvxx08zxmq"
    pvhz = namedAs bchRegTest "bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal"

-- | The addresses of the cases of Bitcoin: mqxi, which 260 transactions
-- pay or spend from, and bcrt1qf8my, which has outputs at every height of
-- the chain.
mqxi, qf8my :: Address 'BtcRegTest
mqxi = named "mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"
qf8my = named "bcrt1qf8myx27dfw02y2r4dqgt6u2muvf8xyzkwzanxj"

-- | The ids of 'spend' and 'child', and of transaction 1 of blocks 209,
-- 206, 133, 124 and 121, which pay mqxi.
spendId, childId, tx209, tx206, tx133, tx124, tx121 :: TxHash
spendId = txHash "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b"
childId = txHash "8447fcdbf07a7727cbaf63d239dee490ec6c77ee6b749726390b1989a9d506e3"
tx209 = txHash "d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1"
tx206 = txHash "831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b"
tx133 = txHash "cf0bc833731f55bed3c96939758c44022297f88820fb2e7db45bfd3d16a5c004"
tx124 = txHash "a200c3dd84d1af881b998f8fa11eb1aec402896e0bcfecfdca929a19a3d2ee0c"
tx121 = txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81"

-- | Block 206 of the regtest chain of Bitcoin Core.
block206 :: BlockHash
block206 = blockHash "1ce3f24ce4a3c68451f315a8ca12ad1767ead0c9463f5229807956a6f9257372"

-- | The three outputs of mqxi that no case spends.
oldOfMqxi :: [(BlockRef, OutPoint, Word64)]
oldOfMqxi = [(BlockRef 133 1, OutPoint tx133 0, 499999223), (BlockRef 124 1, OutPoint tx124 0, 2000000000), (BlockRef 121 1, OutPoint tx121 0, 1000000000)]

{- The holdings -}

-- | A rule, or the part of one that has a group of tests: what a cell
-- that an older spec has is named by.
data Rule = BalanceIs | OtherBalance | UnspentSum | TxCount | NewestTxs | NewestUnspent | Spent | Inputs | SameTx | ListBalances | ListUnspent | TxPages | UnspentPages | StartAtTx | StartAtBlock | AbsentId
  deriving (Eq, Show, Enum, Bounded)

-- | Which index answers.
data Mode = WholeIndex | WalletMode
  deriving (Eq, Show)

-- | Where a holding has the blocks: its last settled block, whether its
-- settled blocks have recent files, and its best block. For wallet mode,
-- the last block that its store holds, and no recent file.
data Shape = Shape {settled :: BlockHeight, recent :: Bool, best :: BlockHeight}
  deriving (Eq, Show)

-- | Where layers of the whole index have the blocks.
shapeOf :: Layers n -> Shape
shapeOf layers = Shape {settled = layers.settled.manifest.height, recent = isJust layers.settled.addresses.recent, best = tipHeight layers.tip}

-- | A holding, open: the answers that the routes ask of it with the
-- transactions of a case in the mempool, and where it has the blocks.
data Held (n :: Net) = Held
  { asking :: Case n -> (Answers n -> IO ()) -> IO (),
    shape :: Shape
  }

-- | A way in which the indexer holds a chain.
data Holding (n :: Net) = Holding
  { name :: String,
    chain :: Chain n,
    mode :: Mode,
    -- | what the name says, which the first group of tests checks
    shape :: Shape,
    -- | bring the index to that state, and run an action on it
    open :: (Held n -> IO ()) -> IO (),
    elsewhere :: [(Rule, Case n)]
  }

-- | Every way in which the indexer holds the chain of a case. The spent
-- outputs of the cases of Bitcoin are in blocks 206, 215 and 124, so each
-- row puts them elsewhere: in the base files, in the tip layer, in the
-- recent files. Those of the case of Bitcoin Cash are in block 116.
holdings :: [AnyHolding]
holdings = map AnyHolding bitcoinHoldings <> map AnyHolding cashHoldings

-- | The holdings of the regtest chain of Bitcoin Core.
bitcoinHoldings :: [Holding 'BtcRegTest]
bitcoinHoldings =
  [ -- "Haskoin.Indexer.AnswersSpec" has these six cells, on the mempool
    -- of 'spend' and of 'spend' with 'child'
    Holding "the settled files hold every block" Bitcoin WholeIndex (Shape 240 False 240) (\action -> withRegtestIndex (\regtest -> held Bitcoin regtest.layers action)) [(BalanceIs, Payment), (BalanceIs, ChangeSpent), (OtherBalance, ChangeSpent), (NewestTxs, ChangeSpent), (NewestUnspent, Payment), (Spent, Payment)],
    Holding "the tip layer holds blocks 201 to 240" Bitcoin WholeIndex (Shape 200 False 240) (followed (\settings -> settings {keep = 100}) ignore) [],
    Holding "two folds settled blocks 201 to 224 in the recent files" Bitcoin WholeIndex (Shape 224 True 240) (followed id ignore) [],
    Holding "a join put the recent files into the base files" Bitcoin WholeIndex (Shape 224 False 240) (followed (\settings -> settings {joinAt = 1}) joined) [],
    Holding "a restart after the two folds" Bitcoin WholeIndex (Shape 224 True 240) restarted [],
    Holding "the node reorganised twice on the way to block 240" Bitcoin WholeIndex (Shape 224 True 240) reorganised [],
    Holding "the unconfirmed transactions came at block 215, before the two folds" Bitcoin WholeIndex (Shape 224 True 240) pooledBefore [],
    -- "Haskoin.Indexer.Wallet.WebSpec" compares every answer of wallet
    -- mode at the last block, with 'spend' and 'child' in the mempool,
    -- with the whole index of the first row: one page of each list.
    -- 19 folds of 12 blocks settled blocks 0 to 227.
    Holding
      "wallet mode, whose store holds blocks 0 to 227"
      Bitcoin
      WalletMode
      (Shape 227 False 240)
      (walletMode Bitcoin 240)
      [(rule, ChangeSpent) | rule <- [minBound .. maxBound], rule `notElem` [TxPages, UnspentPages, AbsentId]]
  ]
  where
    ignore _ = pure ()
    joined follower = joinBeside follower >>= \joining -> joining `shouldBe` Right (Joined 224)

-- | The holdings of the regtest chain of Bitcoin Cash Node.
cashHoldings :: [Holding 'BchRegTest]
cashHoldings =
  [ -- The spent outputs of its case are in block 116
    Holding "Bitcoin Cash, the settled files hold every block" BitcoinCash WholeIndex (Shape 117 False 117) (\action -> withIndexAt cashRegtest 117 (\regtest -> held BitcoinCash regtest.layers action)) [],
    Holding "Bitcoin Cash, the tip layer holds blocks 106 to 117" BitcoinCash WholeIndex (Shape 105 False 117) (cashFollowed 105 (\settings -> settings {keep = 100})) [],
    Holding "Bitcoin Cash, a fold settled blocks 105 to 116 in the recent files" BitcoinCash WholeIndex (Shape 116 True 117) (cashFollowed 104 (\settings -> settings {keep = 1})) [],
    -- 9 folds of 12 blocks settled blocks 0 to 107
    Holding "Bitcoin Cash, wallet mode, whose store holds blocks 0 to 107" BitcoinCash WalletMode (Shape 107 False 117) (walletMode BitcoinCash 117) []
  ]

-- | A holding of either chain.
data AnyHolding = forall n. (KnownNetwork n) => AnyHolding (Holding n)

-- | Every holding, open, by its name: those of each chain apart, as their
-- types say.
data Opened = Opened
  { bitcoin :: Map String (Held 'BtcRegTest),
    cash :: Map String (Held 'BchRegTest)
  }

-- | The open holdings of a chain.
heldIn :: Chain n -> Opened -> Map String (Held n)
heldIn Bitcoin opened = opened.bitcoin
heldIn BitcoinCash opened = opened.cash

-- | One more open holding of a chain.
kept :: Chain n -> String -> Held n -> Opened -> Opened
kept Bitcoin name one opened = Opened {bitcoin = Map.insert name one opened.bitcoin, cash = opened.cash}
kept BitcoinCash name one opened = Opened {bitcoin = opened.bitcoin, cash = Map.insert name one opened.cash}

-- | Opens every holding, and runs an action with them.
withHoldings :: (Opened -> IO ()) -> IO ()
withHoldings action = go (Opened Map.empty Map.empty) holdings
  where
    go opened [] = action opened
    go opened (AnyHolding row : more) = row.open (\one -> go (kept row.chain row.name one opened) more)

-- | The cases of a chain: every constructor of 'Case' that has its type.
casesOf :: Chain n -> [Case n]
casesOf Bitcoin = [Payment, ChangeSpent, Family, TwoPlaces]
casesOf BitcoinCash = [Tokens]

-- | Layers of the whole index with the transactions of a case in their
-- mempool, read as the follower of the node reads the node's mempool: it
-- must find every output that they spend.
pooledOver :: (KnownNetwork n) => Layers n -> Case n -> IO (Layers n)
pooledOver layers one = do
  txs <- txsOf one
  (mempool, waiting) <- loadMempool (const (pure ())) (fixtureOf (chainOf one)).network layers (Map.fromList [(tx.txid, (fromShort tx.member.raw, tx.member.time)) | tx <- txs])
  when (waiting /= 0) (fail (show waiting <> " transactions of the mempool wait for the outputs that they spend, with " <> nameOf one))
  pure (setMempool mempool layers)

-- | What the whole index answers from the layers that it has with each
-- case of a chain in the mempool, which have the blocks in one place.
heldOf :: (KnownNetwork n) => Chain n -> Shape -> Map (Case n) (Layers n) -> Held n
heldOf chain shape byCase =
  Held
    { asking = \one question -> do
        let layers = byCase Map.! one
        shapeOf layers `shouldBe` shape
        question (layerAnswers (noNode defaultHealthLimits (fixtureOf chain).network "0.1.0") layers),
      shape
    }

-- | What the whole index answers from layers of a chain, when the
-- transactions of a case come once the layers are in that state.
held :: (KnownNetwork n) => Chain n -> Layers n -> (Held n -> IO ()) -> IO ()
held chain layers action = do
  byCase <- forM (casesOf chain) (\one -> (one,) <$> pooledOver layers one)
  action (heldOf chain (shapeOf layers) (Map.fromList byCase))

-- | A follower of a node, with changed settings, on a copy of an index:
-- it must start.
following ::
  (KnownNetwork n) =>
  (FollowSettings -> FollowSettings) ->
  FilePath ->
  BlocksFolder n ->
  (Follower n -> IO ()) ->
  IO ()
following changed = followingTo changed Nothing

-- | 'following', when the node names its best block.
followingTo ::
  (KnownNetwork n) =>
  (FollowSettings -> FollowSettings) ->
  Maybe BlockHash ->
  FilePath ->
  BlocksFolder n ->
  (Follower n -> IO ()) ->
  IO ()
followingTo changed bestBlock indexCopy node action =
  withFollower (changed (followerSettings indexCopy)) node bestBlock action >>= either (fail . describeFollowFailure) pure

-- | A copy of the index that the first build settled at block 200 of the
-- regtest chain of Bitcoin Core.
withCopyAt200 :: (FilePath -> IO ()) -> IO ()
withCopyAt200 action = builtIndex (settledAt 200) blocksFolder (\out _ -> withIndexCopy out action)

-- | The whole index of a follower of the whole regtest chain, from the
-- index settled at block 200: with a tip layer of 10 blocks and folds of
-- 12 ('followerSettings'), it folds to 212 and to 224. The settings are
-- changed, and an action runs on the follower before the layers are
-- taken.
followed ::
  (FollowSettings -> FollowSettings) ->
  (Follower 'BtcRegTest -> IO ()) ->
  (Held 'BtcRegTest -> IO ()) ->
  IO ()
followed changed first action = withCopyAt200 $ \indexCopy -> do
  node <- openBlocksFolder btcRegTest blocksFolder
  following changed indexCopy node (\follower -> first follower >> withLayers follower (\layers -> held Bitcoin layers action))

-- | The whole index of a second start of the follower of 'followed', on
-- the index that the first one left with its two folds.
restarted :: (Held 'BtcRegTest -> IO ()) -> IO ()
restarted action = withCopyAt200 $ \indexCopy -> do
  node <- openBlocksFolder btcRegTest blocksFolder
  following id indexCopy node (\_ -> pure ())
  following id indexCopy node (\follower -> withLayers follower (\layers -> held Bitcoin layers action))

-- | The whole index of a follower whose node went the way of the
-- recorded one: it starts when stale block 207 is the best block, drops
-- stale blocks 205 to 207 for blocks 205 to 209, takes stale block 210,
-- and drops it for blocks 210 to 240.
reorganised :: (Held 'BtcRegTest -> IO ()) -> IO ()
reorganised action = withFolderOf regtestFiles $ \nodeCopy -> withCopyAt200 $ \indexCopy -> do
  chain <- loadChain
  stale <- loadStale
  let growTo block = grownTo nodeCopy block block
  growTo (hashAt stale 207)
  node <- openBlocksFolder btcRegTest nodeCopy
  following id indexCopy node $ \follower -> do
    forM_ [hashAt chain 209, stale210, hashAt chain 240] $ \bestBlock -> do
      growTo bestBlock
      either (fail . describeFollowFailure) (void . pure) =<< followChain follower Nothing
    withLayers follower (\layers -> held Bitcoin layers action)

-- | The whole index of a follower that had the transactions of a case in
-- its mempool before its folds: they came when block 215 was the best
-- block and blocks 201 to 215 were in the tip layer, and the follower
-- then went to block 240, with its two folds. One follower for each
-- case.
--
-- The node got block 214 after blocks 215 to 217
-- (@test\/data\/regtest\/README.md@, \"Blocks out of height order\"): when
-- block 215 was its best block, its block files ended with block 214 and
-- its undo files with the record of block 215.
pooledBefore :: (Held 'BtcRegTest -> IO ()) -> IO ()
pooledBefore action = go Map.empty (casesOf Bitcoin)
  where
    -- Each test of a cell checks that its follower ended there
    go byCase [] = action (heldOf Bitcoin (Shape 224 True 240) byCase)
    go byCase (one : more) = withFolderOf regtestFiles $ \nodeCopy -> withCopyAt200 $ \indexCopy -> do
      chain <- loadChain
      grownTo nodeCopy (hashAt chain 214) (hashAt chain 215)
      node <- openBlocksFolder btcRegTest nodeCopy
      followingTo id (Just (blockHash (hashAt chain 215))) indexCopy node $ \follower -> do
        pooled <- withLayers follower $ \layers -> do
          shapeOf layers `shouldBe` Shape 200 False 215
          pooledOver layers one
        changeMempool follower (const pooled.mempool)
        grownTo nodeCopy (hashAt chain 240) (hashAt chain 240)
        either (fail . describeFollowFailure) (void . pure) =<< followChain follower Nothing
        withLayers follower (\layers -> go (Map.insert one layers byCase) more)

-- | The wallet index of "Haskoin.Indexer.Wallet.Followed" when it
-- followed the node of a chain to a best block, with a tip layer of 10
-- blocks and folds of 12. It is given the transactions of a case with
-- the outputs that they spend. It watches the addresses that the rules
-- ask about, but not mh5C, which it refuses
-- ("Haskoin.Indexer.Wallet.RefusalsSpec").
walletMode :: (KnownNetwork n) => Chain n -> Int -> (Held n -> IO ()) -> IO ()
walletMode chain best action = do
  rest <- loadRestChain (fixtureOf chain)
  withFolderOf [] $ \folder ->
    -- Closing the wallet closes the files of every wallet of its steps
    bracket (followedWhere (fixtureOf chain) rest 10 12 (\height _ -> height == best) folder) (closeWallet . snd) $ \(_, wallet) ->
      action
        Held
          { asking = \one question -> do
              txs <- txsOf one
              source <- sourceOfFollowed rest wallet (mempoolOn (fixtureOf chain).network txs)
              withAnswers source question,
            shape = Shape {settled = fromIntegral (storeHeight (walletStore wallet)), recent = False, best = fromIntegral (newestHeight wallet)}
          }

-- | The whole index of a follower of the node of Bitcoin Cash Node when
-- its best block was 117, from the index that the first build settled at
-- a height, with changed settings.
cashFollowed :: Int -> (FollowSettings -> FollowSettings) -> (Held 'BchRegTest -> IO ()) -> IO ()
cashFollowed base changed action =
  builtIndexAs bchRegTest (\settings -> settings {FirstBuild.unsettledBlocks = 130 - base}) (blocksFolderOf cashRegtest) $ \out _ ->
    withFolderFrom cashRegtest [] $ \nodeCopy -> withIndexCopy out $ \indexCopy -> do
      chain <- loadChainFrom cashRegtest
      grownToFrom cashRegtest nodeCopy (hashAt chain 117) (hashAt chain 117)
      node <- openBlocksFolder bchRegTest nodeCopy
      following changed indexCopy node (\follower -> withLayers follower (\layers -> held BitcoinCash layers action))

-- | The rows of the whole index.
wholeIndex :: [AnyHolding] -> [AnyHolding]
wholeIndex = filter (\(AnyHolding row) -> row.mode == WholeIndex)

-- | One test for each cell of a rule: each holding of a list with each
-- case of its chain, but the cells that an older spec has. A test gets
-- the facts of its case and the answers of its holding with the case in
-- the mempool, and its name ends with what it asks, if several groups of
-- one rule need to be told apart.
forCells ::
  Rule ->
  [AnyHolding] ->
  String ->
  (forall n. (KnownNetwork n) => Truth n -> Answers n -> Expectation) ->
  SpecWith Opened
forCells rule rows asks check =
  forM_ rows $ \(AnyHolding row) ->
    forM_ [one | one <- casesOf row.chain, (rule, one) `notElem` row.elsewhere] $ \one ->
      it (row.name <> ", with " <> nameOf one <> asks) $ \(opened :: Opened) ->
        (heldIn row.chain opened Map.! row.name).asking one (check (truth one))

{- What a test asks -}

-- | An answer, which must not be a failure: wallet mode refuses with one.
got :: IO (Either Failure a) -> IO a
got answer = answer >>= either (fail . show) pure

-- | The values of an answer of whole transactions.
gotTxs :: (KnownNetwork n) => IO (Either Failure [FoundTxs n]) -> IO [Transaction n]
gotTxs answer = got ((>>= foundTransactions) <$> answer)

-- | Every entry of a list: the most that the routes ask for.
everything :: Limits
everything = Limits {limit = 200000, offset = 0, start = Nothing}

-- | A page of three entries after an offset, from a start.
pageAt :: Maybe Start -> Int -> Limits
pageAt start offset = Limits {limit = 3, offset = fromIntegral offset, start}

-- | The two pages that the tests of a start ask from it: the first three
-- entries, and the three after two entries. The start is the one that
-- the routes make of the parameter @height@, which must name one: a
-- transaction is found by its id wherever the index holds it.
fromStart :: Answers n -> (Limits -> IO (Either Failure [a])) -> StartParam -> IO ([a], [a])
fromStart answers ask param = do
  start <- got (answers.startOf param) >>= maybe (fail ("no start for " <> show param)) (pure . Just)
  (,) <$> got (ask (pageAt start 0)) <*> got (ask (pageAt start 2))

-- | Those two pages of a list that is whole.
twoPages :: [a] -> ([a], [a])
twoPages entries = (take 3 entries, take 3 (drop 2 entries))

-- | How new an entry is, written from rule 4: an entry of the mempool is
-- newer than one of a block, and then the one that came later; an entry
-- of a block is newer by its height, then by its place in the block.
age :: BlockRef -> (Int, Word64, Word32)
age = \case
  MemRef time -> (1, time, 0)
  BlockRef height position -> (0, fromIntegral height, position)

-- | The height of the block of an entry, or 'Nothing' in the mempool.
heightOf :: BlockRef -> Maybe BlockHeight
heightOf = \case
  BlockRef height _ -> Just height
  MemRef _ -> Nothing

-- | The first of the questions whose answer is not the one expected, with
-- both: a failure then shows one page, not every page of a list.
firstWrong :: (Eq a) => [(q, a, a)] -> [(q, a, a)]
firstWrong asked = take 1 [one | one@(_, answer, expected) <- asked, answer /= expected]

{- The table itself -}

holdingSpec :: SpecWith Opened
holdingSpec =
  describe "Each holding has the blocks where its name says: its last settled block, whether its settled blocks have recent files, and its best block" $
    forM_ holdings $ \(AnyHolding row) ->
      it row.name $ \(opened :: Opened) ->
        (heldIn row.chain opened Map.! row.name).shape `shouldBe` row.shape

{- Rule 1 -}

balanceSpec :: SpecWith Opened
balanceSpec =
  describe "The balance of an address counts what the blocks and the mempool pay it and spend of it" $ do
    forCells BalanceIs holdings ": the address that it spends from" $ \facts answers ->
      got (answers.balances [facts.subject]) `shouldReturn` [facts.balance]
    -- Wallet mode has no row: the wallet of Bitcoin does not watch that
    -- address, and the one of Bitcoin Cash gets it with rule 8
    forCells OtherBalance (wholeIndex holdings) ": another address that it pays" $ \facts answers ->
      got (answers.balances [facts.other.address]) `shouldReturn` [facts.other]

{- Rule 2 -}

unspentSumSpec :: SpecWith Opened
unspentSumSpec =
  describe "The balance of an address is its unspent outputs: confirmed is the sum of those of blocks, unconfirmed the sum of those of the mempool, and utxo their count" $
    forCells UnspentSum holdings "" $ \facts answers -> do
      balances <- got (answers.balances [facts.subject])
      outputs <- got (unspentsFrom answers [facts.subject] everything)
      let ofBlocks = sum [output.value.get | output <- outputs, isJust (heightOf output.block)]
          ofMempool = sum [output.value.get | output <- outputs, heightOf output.block == Nothing]
          expected = (facts.balance.confirmed.get, facts.balance.unconfirmed.get, facts.balance.utxo)
      ( [(one.confirmed.get, one.unconfirmed.get, one.utxo) | one <- balances],
        (ofBlocks, ofMempool, fromIntegral (length outputs))
        )
        `shouldBe` ([expected], expected)

{- Rule 3 -}

txCountSpec :: SpecWith Opened
txCountSpec =
  describe "The count txs of a balance is the count of the transactions that the list of the address gives" $
    forCells TxCount holdings "" $ \facts answers -> do
      balances <- got (answers.balances [facts.subject])
      history <- got (addressTxsFrom answers facts.subject everything)
      (map (.txs) balances, fromIntegral (length history)) `shouldBe` ([facts.balance.txs], facts.balance.txs)

{- Rule 4 -}

newestFirstSpec :: SpecWith Opened
newestFirstSpec =
  describe "In a list, the entries of the mempool come first, newest first, then those of the blocks, newest first" $ do
    forCells NewestTxs holdings ": the three newest transactions of the address" $ \facts answers ->
      take 3 <$> got (addressTxsFrom answers facts.subject everything) `shouldReturn` facts.newestTxs
    forCells NewestUnspent holdings ": the three newest unspent outputs of the address" $ \facts answers ->
      map (\output -> (output.block, output.outpoint, output.value.get)) . take 3
        <$> got (unspentsFrom answers [facts.subject] everything)
        `shouldReturn` facts.newestUnspent

{- Rule 5 -}

spentSpec :: SpecWith Opened
spentSpec =
  describe "An output that an input of a block or of the mempool spends is not unspent, and its transaction names that input as its spender" $
    forCells Spent holdings "" $ \facts answers -> do
      found <- forM facts.spent $ \(address, outpoint, _) -> do
        txs <- gotTxs (answers.transactions [outpoint.hash])
        outputs <- got (unspentsFrom answers [address] everything)
        pure ([(tx.outputs !! fromIntegral outpoint.index).spender | tx <- txs], outpoint `elem` map (.outpoint) outputs)
      found `shouldBe` [([Just spender], False) | (_, _, spender) <- facts.spent]

{- Rule 6 -}

-- Wallet mode has no row: its node gives it each transaction of the
-- mempool with the outputs that it spends
-- ("Haskoin.Indexer.Wallet.Follow.PoolSpec").
inputsSpec :: SpecWith Opened
inputsSpec =
  describe "An unconfirmed transaction is answered with its fee and, for each input, the address and the amount of the output that it spends, wherever the index holds that output" $
    forCells Inputs (wholeIndex holdings) "" $ \facts answers -> do
      let (txid, inputs, fee) = facts.unconfirmed
      txs <- gotTxs (answers.transactions [txid])
      [(tx.fee.get, [(address, value.get) | StoreInput {address, value} <- tx.inputs]) | tx <- txs]
        `shouldBe` [(fee, inputs)]

{- Rule 7 -}

-- Wallet mode has no row: in a block, it gives the spenders of the
-- outputs of the wallet transactions only
-- (@docs\/design\/wallet\/answers.md@, the row of
-- @\/transactions\/block\/HASH@), which "Haskoin.Indexer.Wallet.WebSpec"
-- tests.
sameTxSpec :: SpecWith Opened
sameTxSpec =
  describe "A transaction is the same in the transactions of its block and by its id, with the inputs of the mempool that spend its outputs" $
    forCells SameTx (wholeIndex holdings) "" $ \facts answers -> do
      inBlock <- got ((>>= traverse foundTransactions) <$> answers.blockTransactions facts.spentIn)
      byId <- gotTxs (answers.transactions (maybe [] (map (.txid)) inBlock))
      (inBlock, [(tx.outputs !! fromIntegral outpoint.index).spender | (_, outpoint, _) <- take 1 facts.spent, tx <- byId, tx.txid == outpoint.hash])
        `shouldBe` (Just byId, [Just spender | (_, _, spender) <- take 1 facts.spent])

{- Rule 8 -}

listSpec :: SpecWith Opened
listSpec =
  describe "A question about a list of addresses gets the answers of each address: the balances in the order asked, and the unspent outputs in one list, newest first" $ do
    forCells ListBalances holdings ": the balances" $ \facts answers -> do
      together <- got (answers.balances facts.listed)
      each <- concat <$> mapM (\address -> got (answers.balances [address])) facts.listed
      (together, facts.balance `elem` together) `shouldBe` (each, True)
    forCells ListUnspent holdings ": the unspent outputs" $ \facts answers -> do
      together <- got (unspentsFrom answers facts.listed everything)
      each <- concat <$> mapM (\address -> got (unspentsFrom answers [address] everything)) facts.listed
      (length together, map (.block) together, sort (map (.outpoint) together))
        `shouldBe` (facts.listedUnspent, sortOn (Down . age) (map (.block) each), sort (map (.outpoint) each))

{- Rule 9 -}

pageSpec :: SpecWith Opened
pageSpec =
  describe "A page of a list is that part of the whole list: the entries after offset entries, limit of them, at any offset" $ do
    forCells TxPages holdings ": three transactions of the address at each offset" $ \facts answers -> do
      whole <- got (addressTxsFrom answers facts.subject everything)
      pages <- forM [0 .. length whole] $ \offset ->
        (offset,,take 3 (drop offset whole)) <$> got (addressTxsFrom answers facts.subject (pageAt Nothing offset))
      (fromIntegral (length whole), firstWrong pages) `shouldBe` (facts.balance.txs, [])
    forCells UnspentPages holdings ": three unspent outputs of the list of addresses at each offset" $ \facts answers -> do
      whole <- got (unspentsFrom answers facts.listed everything)
      pages <- forM [0 .. length whole] $ \offset ->
        (offset,,take 3 (drop offset whole)) <$> got (unspentsFrom answers facts.listed (pageAt Nothing offset))
      (length whole, firstWrong pages) `shouldBe` (facts.listedUnspent, [])

{- Rule 10 -}

startSpec :: SpecWith Opened
startSpec =
  describe "A list that starts at a transaction is the whole list from that transaction on, and a list that starts at a block is the whole list from the last transaction of that block on, with no unconfirmed entry; an offset counts from the start" $ do
    forCells StartAtTx holdings ": the transactions of the address from each of them" $ \facts answers -> do
      whole <- got (addressTxsFrom answers facts.subject everything)
      pages <- forM (zip [0 ..] whole) $ \(rank, entry) ->
        (entry.txid,,twoPages (drop rank whole)) <$> fromStart answers (addressTxsFrom answers facts.subject) (StartParamHash entry.txid.get)
      (fromIntegral (length whole), firstWrong pages) `shouldBe` (facts.balance.txs, [])
    forCells StartAtBlock holdings ": the transactions of the address from each height that has one, and from above the chain" $ \facts answers -> do
      whole <- got (addressTxsFrom answers facts.subject everything)
      pages <- forM (heightsOf (map (.block) whole)) $ \height ->
        (height,,twoPages [entry | entry <- whole, maybe False (<= height) (heightOf entry.block)]) <$> fromStart answers (addressTxsFrom answers facts.subject) (StartParamHeight (fromIntegral height))
      (fromIntegral (length whole), firstWrong pages) `shouldBe` (facts.balance.txs, [])
    forCells StartAtBlock holdings ": the unspent outputs of the list of addresses from each height that has one, and from above the chain" $ \facts answers -> do
      whole <- got (unspentsFrom answers facts.listed everything)
      pages <- forM (heightsOf (map (.block) whole)) $ \height ->
        (height,,twoPages [output | output <- whole, maybe False (<= height) (heightOf output.block)]) <$> fromStart answers (unspentsFrom answers facts.listed) (StartParamHeight (fromIntegral height))
      (length whole, firstWrong pages) `shouldBe` (facts.listedUnspent, [])
  where
    -- Each height of the entries of a list, and a height that no chain
    -- of the tests reaches
    heightsOf blocks = Map.keys (Map.fromList [(height, ()) | Just height <- map heightOf blocks]) <> [1000]

{- Rule 20 -}

absentIdSpec :: SpecWith Opened
absentIdSpec =
  describe "An id that the index holds in no block and not in the mempool is left out of the transactions asked by id, and of the raw ones" $
    forCells AbsentId holdings "" $ \facts answers -> do
      -- The transaction of a block whose output the case spends, which
      -- every holding has, asked between two ids of no transaction
      let known = [outpoint.hash | (_, outpoint, _) <- take 1 facts.spent]
          asked = [txHash "1111111111111111111111111111111111111111111111111111111111111111"] <> known <> [txHash "2222222222222222222222222222222222222222222222222222222222222222"]
      txs <- gotTxs (answers.transactions asked)
      raw <- got (answers.rawTransactions asked)
      (map (.txid) txs, length raw) `shouldBe` (known, 1)
