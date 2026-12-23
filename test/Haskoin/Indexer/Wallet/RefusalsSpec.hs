{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | What the routes of wallet mode refuse, and what they answer in its
-- place, each rule with its status and its JSON; what @\/health@ says
-- of the addresses that it refuses; and that a question reads one moment
-- of the follower.
--
-- Most cases are on blocks made in the test, at a small scale: names w0,
-- w1 ... of one chain with a lookahead of 3, and folds of 3 blocks that
-- leave 3. Block 1 pays w4 while the window is w0 to w3; block 8 pays w1,
-- and w4 enters the window when the seen set holds it: an unknown
-- address. Each other block pays its name x2, x3 ... with its coinbase.
-- After block 14, blocks 0 to 11 are folded, and 12 to 14 are in the tip
-- layer. The cases of transactions are on the regtest chain of Bitcoin
-- Core.
--
-- No two scripts with one address key can be made, so the cases of a
-- stranger's script with the key of a watched address force the key on
-- the side of the window: an index of the chain w has the key of another
-- name, and keeps its own script ('forcedChain'). The mempool layer and
-- the address that a client asks keep their true keys, so a forced key
-- reaches what the mempool holds only through 'walletPool'.
module Haskoin.Indexer.Wallet.RefusalsSpec (spec) where

import Control.Exception (bracket)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as L
import Data.ByteString.Short (toShort)
import Data.Bytewise.Json (Value (..), decode, parseMaybe, (.:))
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T (pack)
import Data.Text.Encoding qualified as T
import Data.Word (Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), NodeState (..), Stage (..))
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Layers.Mempool (Coin (..), Mempool, emptyMempool)
import Haskoin.Indexer.MempoolTxs (mempoolOn, pooledTx)
import Haskoin.Indexer.Node.Rest.Client qualified as Rest
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Indexer.RegtestData (Fixture (..), bitcoinRegtest, withFolderOf)
import Haskoin.Indexer.RegtestIndex (Regtest (..), withRegtestIndex)
import Haskoin.Indexer.RestNode (loadRestChain)
import Haskoin.Indexer.Wallet.Follow.Course qualified as Course
import Haskoin.Indexer.Wallet.Followed (checkedOf, followedWhere)
import Haskoin.Indexer.Wallet.Index (Wallet, WalletSync (..), closeWallet, giveReaders, newReaders, newestHash, quietHooks)
import Haskoin.Indexer.Wallet.MadeChain (Made (..), addressOfName, coinbaseOf, genesisPrev, keyOfName, madeChain, scriptOf, spending)
import Haskoin.Indexer.Wallet.Node.Kind (programAdvice)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock)
import Haskoin.Indexer.Wallet.Rest.Range (ReadFailure (..))
import Haskoin.Indexer.Wallet.WalletRun (Step (..), forcedChain, openedWallet, smallSettings, sourceOf, stepsOf)
import Haskoin.Indexer.Wallet.Web.Answers (fixedWalletSource, walletPool, walletSource)
import Haskoin.Indexer.Wallet.Web.Published (Published (..), Serving (..), SyncRun (..), newlyRefused, refusedKeys, refusedLine)
import Haskoin.Indexer.Wallet.Web.Refusals (syncRefusal)
import Haskoin.Indexer.Web.Answers (Answers (..), NodeAnswers (..), Publication (NoNode), noNode, withAnswers)
-- The constructor of a publication that the node took has the name of
-- the type of a moment of the answers
import Haskoin.Indexer.Web.Answers qualified as Publication (Publication (..))
import Haskoin.Indexer.Web.Health (Course (..), Moment (..), defaultHealthLimits, onCourse)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.WebCalls (Reply (..), get, post, serveLayers, serveSource)
import Haskoin.Network.Constants (btc, btcRegTest)
import Haskoin.Network.Data (Net (..), Network)
import Haskoin.Store.Data (Balance (..))
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..), Tx, encodeTx, txHash, txHashToHex)
import Haskoin.Util (encodeHex)
import Network.Wai (Application)
import Test.Hspec

spec :: Spec
spec = do
  describe "on blocks made in the test" $ aroundAll (withMade madeBlocks) $ do
    addressSpec
    blockSpec
    healthSpec
    newlyRefusedSpec
  describe "on blocks made in the test where a block spends the output of a spender record" $ aroundAll (withMade spentBlocks) spenderSpec
  describe "on the regtest chain of Bitcoin Core" $ aroundAll withRegtest transactionSpec
  describe "on blocks made in the test, a transaction that the routes hand to the node" $ aroundAll (withMade madeBlocks) handedSpec
  describe "the line of the log of refused addresses" refusedLineSpec
  describe "the rule of a question during a sync" syncRuleSpec
  describe "on blocks made in the test, during a first sync that has read up to block 14 of 20" $ aroundAll (withMade madeBlocks) duringSyncSpec
  describe "a question while the follower goes on" questionSpec
  describe "a stranger's script s with the key of an address of the wallet, by force" strangerSpec
  describe "two addresses of the wallet with different scripts and one key: index 2 has the key of w1, by force" $ aroundAll (withForced [(2, "w1")] [[coinbase 0 "w0"]]) sharedSpec

addressSpec :: SpecWith Small
addressSpec = describe "an address" $ do
  it "answers a watched address from its records: w0 has the 50 coins of block 0" $ \made -> do
    app <- served made
    get app "/address/balances?addresses=mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM"
      `shouldReturn` ok "[{\"address\":\"mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM\",\"confirmed\":5000000000,\"unconfirmed\":0,\"utxo\":1,\"txs\":1,\"received\":5000000000}]"
  it "refuses a watched address that a folded block paid before it was watched, w4, and says the way out" $ \made -> do
    app <- served made
    get app "/address/balances?addresses=mst1KtbdcVk1VH5Fs9WsAxuM6jNsybrd2R"
      `shouldReturn` refused "The address mst1KtbdcVk1VH5Fs9WsAxuM6jNsybrd2R is refused: the index read a block that paid it before it watched the address. A new first sync makes it exact again: start the indexer again with --new-sync. On the node that the indexer runs, the node of the indexer downloads the whole chain again; on a node of yours that keeps its blocks, the index reads the whole chain again from your node; on a node of yours with prune=1, start that node again with -reindex, which downloads the whole chain again, and the index waits for it."
  it "refuses an address that it does not watch and that a folded block paid, x2, which the seen set holds" $ \made -> do
    app <- served made
    get app "/address/balances?addresses=msaXtHbwrXLeD3ebtwuq4tmSyNfGKfifdx" `shouldReturn` notWatched "msaXtHbwrXLeD3ebtwuq4tmSyNfGKfifdx"
  it "refuses an address that it does not watch and that a block of its tip layer paid, x13" $ \made -> do
    app <- served made
    get app "/address/balances?addresses=mkiTNeLtkpe2GWNZwn9GYioUkxN1EKacqr" `shouldReturn` notWatched "mkiTNeLtkpe2GWNZwn9GYioUkxN1EKacqr"
  it "refuses an address that it does not watch and that a transaction of the mempool pays, y1" $ \made -> do
    app <- servedWith made (mempoolPaying "y1") made.blocks
    get app "/address/balances?addresses=mfsTDcXGUjRcugQ972toMaBNy4buWnjCtM" `shouldReturn` notWatched "mfsTDcXGUjRcugQ972toMaBNy4buWnjCtM"
  it "answers an address that it does not watch and that nothing ever paid, y9, as an address never used" $ \made -> do
    app <- served made
    mapM (fmap (\reply -> (reply.status, reply.body)) . get app) ["/address/balances?addresses=mwFhAGSvuchJ44bNmjVtwamPgTNbG1Pie3", "/address/mwFhAGSvuchJ44bNmjVtwamPgTNbG1Pie3/transactions", "/address/unspent?addresses=mwFhAGSvuchJ44bNmjVtwamPgTNbG1Pie3"]
      `shouldReturn` [(200, "[{\"address\":\"mwFhAGSvuchJ44bNmjVtwamPgTNbG1Pie3\",\"confirmed\":0,\"unconfirmed\":0,\"utxo\":0,\"txs\":0,\"received\":0}]"), (200, "[]"), (200, "[]")]
  it "refuses a whole question about several addresses when one is refused, by the first refused in its order: w0, x2, w4" $ \made -> do
    app <- served made
    get app "/address/balances?addresses=mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM,msaXtHbwrXLeD3ebtwuq4tmSyNfGKfifdx,mst1KtbdcVk1VH5Fs9WsAxuM6jNsybrd2R"
      `shouldReturn` notWatched "msaXtHbwrXLeD3ebtwuq4tmSyNfGKfifdx"
  it "refuses the transactions and the unspent outputs of a refused address, x2, as its balance" $ \made -> do
    app <- served made
    mapM (get app) ["/address/msaXtHbwrXLeD3ebtwuq4tmSyNfGKfifdx/transactions", "/address/unspent?addresses=msaXtHbwrXLeD3ebtwuq4tmSyNfGKfifdx"]
      `shouldReturn` replicate 2 (notWatched "msaXtHbwrXLeD3ebtwuq4tmSyNfGKfifdx")
  it "writes no line in the log for a refusal, which would name the address" $ \made -> do
    (app, logged) <- servedLogged (noNode defaultHealthLimits btcRegTest "0.1.0") made.blocks made (emptyMempool btcRegTest) onCourse []
    _ <- get app "/address/balances?addresses=mst1KtbdcVk1VH5Fs9WsAxuM6jNsybrd2R"
    logged `shouldReturn` []

blockSpec :: SpecWith Small
blockSpec = describe "a block" $ do
  it "refuses the ids of all the transactions of a block, which it does not keep" $ \made -> do
    app <- served made
    get app "/block/best" `shouldReturn` refused "The ids of the transactions of a block are refused: the indexer keeps only the header and the totals of a block. Ask with notx=true."
  it "refuses the transactions of a block that its tip layer does not hold: block 5" $ \made -> do
    app <- served made
    get app "/transactions/block/b88dc5111e7d86ac1602e3edd9e606c6c57e430c96240c4e0983b56c421f422e"
      `shouldReturn` refused "The block b88dc5111e7d86ac1602e3edd9e606c6c57e430c96240c4e0983b56c421f422e is refused: the indexer gives the transactions of its newest blocks only."
  it "refuses the transactions of a block of its tip layer that the node no longer holds, block 14, with the node's words" $ \made -> do
    app <- servedWith made (emptyMempool btcRegTest) Map.empty
    get app "/transactions/block/303869efab76e02efa2e1466f109e6156620b134102c7d32637d05eba2502192"
      `shouldReturn` refused "The block 303869efab76e02efa2e1466f109e6156620b134102c7d32637d05eba2502192 is refused: the node no longer holds it (Block not available (pruned data))."
  it "refuses the start of a list at a hash that it cannot place: block 5" $ \made -> do
    app <- served made
    get app "/address/mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM/transactions?height=b88dc5111e7d86ac1602e3edd9e606c6c57e430c96240c4e0983b56c421f422e"
      `shouldReturn` refused "The start b88dc5111e7d86ac1602e3edd9e606c6c57e430c96240c4e0983b56c421f422e is refused: the indexer does not know where it is in the chain."
  it "starts a list at a block of its tip layer, block 13: the transactions of w0 at or below it, the coinbase of block 0" $ \made -> do
    app <- served made
    (.body) <$> get app "/address/mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM/transactions?height=133f45550d6b702e13e3ea68f01fe2fabc6ab6bd0b49662bf194aae9c95702a1"
      `shouldReturn` "[{\"txid\":\"18dbe33ff607a212398e9a99e7578f84aea60932ce160e28829f6b467f6423ce\",\"block\":{\"height\":0,\"position\":0}}]"

healthSpec :: SpecWith Small
healthSpec = describe "/health" $ do
  it "stays healthy, with status 200, with an unknown address, and says so in the check of the wallet, which is degraded" $ \made -> do
    -- The node follows, its best header is block 14, and block 14 came
    -- 600 seconds ago: 1,700,014,000 + 600
    app <- servedWithNode made onCourse (following btcRegTest 1700014600 14)
    (\reply -> (reply.status, reply.body)) <$> get app "/health"
      `shouldReturn` (200, "{\"ok\":true,\"degraded\":true,\"text\":\"Healthy, degraded (wallet). " <> refusedOne <> "\",\"checks\":[{\"type\":\"service\",\"ok\":true,\"degraded\":false,\"text\":\"haskoin-indexer 0.1.0 on btcreg.\",\"data\":{\"version\":\"0.1.0\",\"net\":\"btcreg\",\"time\":\"2023-11-15T02:16:40Z\"}},{\"type\":\"node\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer follows the node's mempool and blocks.\",\"data\":{\"rpc\":true,\"zmq\":true,\"synced\":true,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}},{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 14. Its best block is 600 seconds old, with no limit.\",\"data\":{\"headers\":14,\"blocks\":14,\"lag\":0,\"max-lag\":3,\"age\":600,\"max-age\":-1}},{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer has the node's mempool.\",\"data\":{\"synced\":true,\"primed\":true,\"restoring\":false,\"dirty\":false,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":600,\"max-age\":1800}},{\"type\":\"wallet\",\"ok\":true,\"degraded\":true,\"text\":\"" <> refusedOne <> "\",\"data\":{\"first-sync\":null,\"height\":14,\"refused-addresses\":1}}]}")
  it "fails the check of the node, as a Haskoin Store that checks its chain at a start, while the follower reads the node's blocks before it follows the node: 15 blocks of 21" $ \made -> do
    -- Heights 0 to 14 are 15 blocks, of the node's 21, heights 0 to 20;
    -- 20 - 14 = 6 blocks behind
    app <- servedWithNode made onCourse {reading = Just (14, 20)} (nodeIn Starting False btcRegTest 1700014600 20)
    (\reply -> (reply.status, reply.body)) <$> get app "/health"
      `shouldReturn` (503, "{\"ok\":false,\"degraded\":false,\"text\":\"Not healthy (failing: node, blocks; degraded: wallet). The indexer does not follow its node yet: it reads the blocks that the node got while the indexer was stopped, at height 14 of 20.\",\"checks\":[{\"type\":\"service\",\"ok\":true,\"degraded\":false,\"text\":\"haskoin-indexer 0.1.0 on btcreg.\",\"data\":{\"version\":\"0.1.0\",\"net\":\"btcreg\",\"time\":\"2023-11-15T02:16:40Z\"}},{\"type\":\"node\",\"ok\":false,\"degraded\":false,\"text\":\"The indexer does not follow its node yet: it reads the blocks that the node got while the indexer was stopped, at height 14 of 20.\",\"data\":{\"rpc\":true,\"zmq\":false,\"synced\":true,\"following\":false,\"stop\":null,\"checking\":{\"done\":15,\"total\":21},\"reorganising\":false}},{\"type\":\"blocks\",\"ok\":false,\"degraded\":false,\"text\":\"The index is at height 14, 6 below the best header of the node, and may be 3 below. Its best block is 600 seconds old, with no limit.\",\"data\":{\"headers\":20,\"blocks\":14,\"lag\":6,\"max-lag\":3,\"age\":600,\"max-age\":-1}},{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer does not hear the node's new transactions: see the check of the node.\",\"data\":{\"synced\":false,\"primed\":false,\"restoring\":false,\"dirty\":true,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":600,\"max-age\":1800}},{\"type\":\"wallet\",\"ok\":true,\"degraded\":true,\"text\":\"" <> refusedOne <> "\",\"data\":{\"first-sync\":{\"height\":14,\"node-height\":20},\"height\":14,\"refused-addresses\":1}}]}")
  it "answers the check of a preparation, which fails, in the place of the checks of the node, the blocks and the mempool, while the first sync has not ended" $ \made -> do
    app <- servedSyncing made 16 onCourse {reading = Just (14, 16)} (Just SyncRun {kind = FirstSyncRuns, stage = Course.Syncing})
    (\reply -> (reply.status, reply.body)) <$> get app "/health"
      `shouldReturn` (503, "{\"ok\":false,\"degraded\":false,\"text\":\"Not healthy (failing: preparation; degraded: wallet). The wallet index is in its first sync. The wallet index has read up to block 14 of 16.\",\"checks\":[{\"type\":\"service\",\"ok\":true,\"degraded\":false,\"text\":\"haskoin-indexer 0.1.0 on btcreg.\",\"data\":{\"version\":\"0.1.0\",\"net\":\"btcreg\",\"time\":\"2023-11-15T02:16:40Z\"}},{\"type\":\"preparation\",\"ok\":false,\"degraded\":false,\"text\":\"The wallet index is in its first sync. The wallet index has read up to block 14 of 16.\",\"data\":{\"phase\":\"bootstrap\",\"rpc\":true,\"synced\":true,\"headers\":16,\"blocks\":16,\"index\":null,\"step\":\"The wallet index is in its first sync. The wallet index has read up to block 14 of 16.\",\"problem\":null,\"rebuild\":null}},{\"type\":\"wallet\",\"ok\":true,\"degraded\":true,\"text\":\"" <> refusedOne <> "\",\"data\":{\"first-sync\":{\"height\":14,\"node-height\":16},\"height\":14,\"refused-addresses\":1}}]}")
  it "is healthy at the same heights with no sync that has not ended: 2 blocks behind, within the 3 allowed" $ \made -> do
    app <- servedSyncing made 16 onCourse Nothing
    reply <- get app "/health"
    -- 16 - 14 = 2
    (reply.status, checkOf "blocks" reply.body) `shouldBe` (200, decode "{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index is at height 14, 2 below the best header of the node, and may be 3 below. Its best block is 600 seconds old, with no limit.\",\"data\":{\"headers\":16,\"blocks\":14,\"lag\":2,\"max-lag\":3,\"age\":600,\"max-age\":-1}}")
  it "fails at the node's best block while a new first sync has not ended, and says that the whole chain is read again" $ \made -> do
    app <- servedSyncing made 14 onCourse (Just SyncRun {kind = NewSyncRuns, stage = Course.Following})
    (\reply -> (reply.status, reply.body)) <$> get app "/health"
      `shouldReturn` (503, "{\"ok\":false,\"degraded\":false,\"text\":\"Not healthy (failing: preparation; degraded: wallet). The wallet index is in a new first sync. The wallet index has read up to block 14 of 14.\",\"checks\":[{\"type\":\"service\",\"ok\":true,\"degraded\":false,\"text\":\"haskoin-indexer 0.1.0 on btcreg.\",\"data\":{\"version\":\"0.1.0\",\"net\":\"btcreg\",\"time\":\"2023-11-15T02:16:40Z\"}},{\"type\":\"preparation\",\"ok\":false,\"degraded\":false,\"text\":\"The wallet index is in a new first sync. The wallet index has read up to block 14 of 14.\",\"data\":{\"phase\":\"bootstrap\",\"rpc\":true,\"synced\":true,\"headers\":14,\"blocks\":null,\"index\":null,\"step\":\"The wallet index is in a new first sync. The wallet index has read up to block 14 of 14.\",\"problem\":null,\"rebuild\":\"A new first sync reads the whole chain again, from its first block.\"}},{\"type\":\"wallet\",\"ok\":true,\"degraded\":true,\"text\":\"" <> refusedOne <> "\",\"data\":{\"first-sync\":null,\"height\":14,\"refused-addresses\":1}}]}")
  it "says that a first sync waits for the node's download, at the node's best block while the node downloads the chain" $ \made -> do
    app <- servedFirstSync made (Just NodeFacts {connections = 8, headers = 900, initial = True}) (Just SyncRun {kind = FirstSyncRuns, stage = Course.Following})
    reply <- get app "/health"
    (reply.status, checkOf "preparation" reply.body) `shouldBe` (503, decode "{\"type\":\"preparation\",\"ok\":false,\"degraded\":false,\"text\":\"The wallet index is in its first sync. The node downloads the chain: the wallet index reads each block that the node gets, and has the node's chain once the download ends. The wallet index has read up to block 14 of 900.\",\"data\":{\"phase\":\"waiting-for-download\",\"rpc\":true,\"synced\":true,\"headers\":900,\"blocks\":null,\"index\":null,\"step\":\"The wallet index is in its first sync. The node downloads the chain: the wallet index reads each block that the node gets, and has the node's chain once the download ends. The wallet index has read up to block 14 of 900.\",\"problem\":null,\"rebuild\":null}}")
  it "says that a first sync waits for the node, and why, while the node has given no answer" $ \made -> do
    app <- servedFirstSync made Nothing (Just SyncRun {kind = FirstSyncRuns, stage = Course.Syncing})
    reply <- get app "/health"
    (reply.status, checkOf "preparation" reply.body) `shouldBe` (503, decode "{\"type\":\"preparation\",\"ok\":false,\"degraded\":false,\"text\":\"The wallet index is in its first sync.\",\"data\":{\"phase\":\"waiting-for-node\",\"rpc\":false,\"synced\":true,\"headers\":null,\"blocks\":null,\"index\":null,\"step\":\"The wallet index is in its first sync.\",\"problem\":\"The indexer has not reached its node yet.\",\"rebuild\":null}}")
  it "gives the height of the index, 14, in the check of the wallet while a first sync waits for the node's download, where no other check gives it" $ \made -> do
    app <- servedFirstSync made (Just NodeFacts {connections = 8, headers = 900, initial = True}) (Just SyncRun {kind = FirstSyncRuns, stage = Course.Following})
    reply <- get app "/health"
    checkOf "wallet" reply.body `shouldBe` decode ("{\"type\":\"wallet\",\"ok\":true,\"degraded\":true,\"text\":\"" <> refusedOne <> "\",\"data\":{\"first-sync\":null,\"height\":14,\"refused-addresses\":1}}")
  it "gives the height of the index, 14, in the check of the wallet while a first sync waits for a node that has not answered" $ \made -> do
    app <- servedFirstSync made Nothing (Just SyncRun {kind = FirstSyncRuns, stage = Course.Syncing})
    reply <- get app "/health"
    checkOf "wallet" reply.body `shouldBe` decode ("{\"type\":\"wallet\",\"ok\":true,\"degraded\":true,\"text\":\"" <> refusedOne <> "\",\"data\":{\"first-sync\":null,\"height\":14,\"refused-addresses\":1}}")
  it "gives no height, null and not 0, in the check of the wallet of an index that has read no block yet" $ \_ ->
    withForced [] [] $ \empty -> do
      app <- servedWithNode empty onCourse (following btcRegTest 1700000000 0)
      reply <- get app "/health"
      checkOf "wallet" reply.body `shouldBe` decode "{\"type\":\"wallet\",\"ok\":true,\"degraded\":false,\"text\":\"The wallet index answers for every address that it watches.\",\"data\":{\"first-sync\":null,\"height\":null,\"refused-addresses\":0}}"
  it "fails the check of the node, with the reason, once the follower ended" $ \made -> do
    app <- servedWithNode made onCourse {stopped = Just "The node is of another chain."} (following btcRegTest 1700014600 14)
    reply <- get app "/health"
    (reply.status, checkOf "node" reply.body) `shouldBe` (503, decode "{\"type\":\"node\",\"ok\":false,\"degraded\":false,\"text\":\"The indexer no longer follows its node. The node is of another chain.\",\"data\":{\"rpc\":true,\"zmq\":false,\"synced\":true,\"following\":false,\"stop\":\"The node is of another chain.\",\"checking\":null,\"reorganising\":false}}")
  it "stays healthy with a warning of the follower, which degrades the check of the wallet, before the sentence of the refused address" $ \made -> do
    app <- fst <$> servedLogged (following btcRegTest 1700014600 14) made.blocks made (emptyMempool btcRegTest) onCourse ["The node is behind the index."]
    reply <- get app "/health"
    (reply.status, checkOf "wallet" reply.body) `shouldBe` (200, decode ("{\"type\":\"wallet\",\"ok\":true,\"degraded\":true,\"text\":\"The node is behind the index. " <> refusedOne <> "\",\"data\":{\"first-sync\":null,\"height\":14,\"refused-addresses\":1}}"))
  it "gives the last block of a wallet that has none yet the time of the first block of the chain, as haskoin-store, not the time 0" $ \_ ->
    withForced [] [] $ \empty -> do
      -- The first block of regtest is of 1,296,688,602: 1,700,000,000 -
      -- 1,296,688,602 = 403,311,398 seconds
      app <- servedWithNode empty onCourse (following btcRegTest 1700000000 0)
      reply <- get app "/health"
      checkOf "blocks" reply.body `shouldBe` decode "{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 0. Its best block is 403311398 seconds old, with no limit.\",\"data\":{\"headers\":0,\"blocks\":0,\"lag\":0,\"max-lag\":3,\"age\":403311398,\"max-age\":-1}}"

refusedLineSpec :: Spec
refusedLineSpec = do
  it "names the one address refused since the last look, says why and the way out" $
    refusedLine programAdvice 1 ["mst1KtbdcVk1VH5Fs9WsAxuM6jNsybrd2R"]
      `shouldBe` Just "The address mst1KtbdcVk1VH5Fs9WsAxuM6jNsybrd2R is refused: the index read a block that paid it before it watched the address. A new first sync makes the index exact again: start the indexer again with --new-sync. On the node that the indexer runs, the node of the indexer downloads the whole chain again; on a node of yours that keeps its blocks, the index reads the whole chain again from your node; on a node of yours with prune=1, start that node again with -reindex, which downloads the whole chain again, and the index waits for it."
  it "names each address when it names them all" $
    refusedLine programAdvice 2 ["mst1KtbdcVk1VH5Fs9WsAxuM6jNsybrd2R", "mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM"]
      `shouldBe` Just "The addresses mst1KtbdcVk1VH5Fs9WsAxuM6jNsybrd2R, mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM are refused: the index read blocks that paid them before it watched the addresses. A new first sync makes the index exact again: start the indexer again with --new-sync. On the node that the indexer runs, the node of the indexer downloads the whole chain again; on a node of yours that keeps its blocks, the index reads the whole chain again from your node; on a node of yours with prune=1, start that node again with -reindex, which downloads the whole chain again, and the index waits for it."
  it "says how many, with the first ones, when there are more" $
    refusedLine programAdvice 5 ["mst1KtbdcVk1VH5Fs9WsAxuM6jNsybrd2R", "mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM", "n2MzgYLaqbLDxZQsJpJHBJsn4mchseuwCa"]
      `shouldBe` Just "5 addresses are refused, among them mst1KtbdcVk1VH5Fs9WsAxuM6jNsybrd2R, mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM, n2MzgYLaqbLDxZQsJpJHBJsn4mchseuwCa: the index read blocks that paid them before it watched the addresses. A new first sync makes the index exact again: start the indexer again with --new-sync. On the node that the indexer runs, the node of the indexer downloads the whole chain again; on a node of yours that keeps its blocks, the index reads the whole chain again from your node; on a node of yours with prune=1, start that node again with -reindex, which downloads the whole chain again, and the index waits for it."
  it "says nothing when no address is refused since the last look" $
    refusedLine programAdvice 0 [] `shouldBe` Nothing

-- | Which addresses were refused since a look, on the wallet of
-- 'madeBlocks', which refuses w4.
newlyRefusedSpec :: SpecWith Small
newlyRefusedSpec = describe "the addresses refused since a look" $ do
  it "are w4, as text, after a look that saw no refused key" $ \made ->
    newlyRefused btcRegTest made.wallet Set.empty `shouldBe` (1, ["mst1KtbdcVk1VH5Fs9WsAxuM6jNsybrd2R"])
  it "are none after a look that saw the key of w4" $ \made ->
    newlyRefused btcRegTest made.wallet (refusedKeys made.wallet) `shouldBe` (0, [])

transactionSpec :: SpecWith (Regtest 'BtcRegTest, Application)
transactionSpec = describe "a transaction" $ do
  -- hw asks for the transactions that its database names: a refusal
  -- fails its sync after a change of server
  it "leaves out an id that it does not keep, and does not refuse it, as haskoin-store leaves out what it does not hold: the coinbase of block 3, which pays no watched address" $ \(_, app) ->
    mapM (fmap (\reply -> (reply.status, reply.body)) . get app) ["/transactions?txids=c7fe01b91e0c8c25a36f623ce4028de76149f00c5c7743777f273bf96e69aad4", "/transactions/raw?txids=c7fe01b91e0c8c25a36f623ce4028de76149f00c5c7743777f273bf96e69aad4"]
      `shouldReturn` [(200, "[]"), (200, "[]")]
  it "leaves out an id that left the chain, 1d5a09e1…, of a branch, as haskoin-store leaves out what it does not hold" $ \(_, app) ->
    mapM (fmap (\reply -> (reply.status, reply.body)) . get app) ["/transactions?txids=1d5a09e1e65686774c0fda5d60a0818a820de6a5fd7992ca49f048983e859b28", "/transactions/raw?txids=1d5a09e1e65686774c0fda5d60a0818a820de6a5fd7992ca49f048983e859b28"]
      `shouldReturn` [(200, "[]"), (200, "[]")]
  it "answers an id that left the chain with a branch and came back in block 206, 831a3f85…, as the whole index" $ \(regtest, app) -> do
    whole <- serveLayers defaultLimits regtest.layers
    let target = "/transactions?txids=831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b"
    get app target `shouldReturnSame` get whole target
  it "gives the best block with no transaction listed and a sum of outputs of 0, as it keeps no coinbase" $ \(_, app) ->
    -- The answer of the whole index for block 240 ("Haskoin.Indexer.WebSpec"),
    -- but "tx", which lists its coinbase there; its outputs but the
    -- coinbase's sum to 0 there too: block 240 holds its coinbase only
    (.body) <$> get app "/block/best?notx=true"
      `shouldReturn` "{\"hash\":\"612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0\",\"height\":240,\"mainchain\":true,\"previous\":\"11416d9e765eded4b6b56857a0a146b1e8c48574455242b62bf41a6558d834d2\",\"time\":1750149400,\"version\":805306368,\"bits\":545259519,\"nonce\":0,\"size\":252,\"tx\":[],\"merkle\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\",\"subsidy\":2500000000,\"fees\":0,\"outputs\":0,\"work\":482,\"weight\":900}"

handedSpec :: SpecWith Small
handedSpec = do
  it "leaves out the id of a transaction that the node took from the routes, before and after, as the whole index leaves out what it does not hold" $ \made -> do
    app <- servedWithNode made onCourse (nodeGiving Publication.Published)
    leftOutFirst <- (\reply -> (reply.status, reply.body)) <$> get app strangerAsked
    published <- (.status) <$> post app "/transactions" "text/plain" (hexOf strangerTx)
    leftOutAfter <- mapM (fmap (\reply -> (reply.status, reply.body)) . get app) [strangerAsked, strangerRawAsked]
    (leftOutFirst, published, leftOutAfter) `shouldBe` ((200, "[]"), 202, [(200, "[]"), (200, "[]")])
  it "answers 200 for a transaction of another wallet that the node has in a block, and leaves its id out after" $ \made -> do
    app <- servedWithNode made onCourse (nodeGiving Publication.InBlock)
    published <- (.status) <$> post app "/transactions" "text/plain" (hexOf strangerTx)
    leftOutAfter <- mapM (fmap (\reply -> (reply.status, reply.body)) . get app) [strangerAsked, strangerRawAsked]
    (published, leftOutAfter) `shouldBe` (200, [(200, "[]"), (200, "[]")])
  it "leaves out the id of a transaction that the node refused" $ \made -> do
    app <- servedWithNode made onCourse (nodeGiving (Publication.Refused "bad-txns-inputs-missingorspent"))
    _ <- post app "/transactions" "text/plain" (hexOf strangerTx)
    (\reply -> (reply.status, reply.body)) <$> get app strangerAsked `shouldReturn` (200, "[]")

syncRuleSpec :: Spec
syncRuleSpec = do
  it "answers when no sync runs" $
    syncRefusal btc Nothing 52000 (Just NodeFacts {connections = 8, headers = 900000, initial = False}) `shouldBe` Nothing
  it "refuses during the first sync, and says how far the index has read of the node's best header" $
    syncRefusal btc (Just SyncRun {kind = FirstSyncRuns, stage = Course.Syncing}) 52000 (Just NodeFacts {connections = 8, headers = 900000, initial = False})
      `shouldBe` Just "The wallet index is in its first sync. The wallet index has read up to block 52000 of 900000. It answers questions about addresses and transactions once it has the node's chain: /health says when."
  it "says the first line of the program before the first block" $
    syncRefusal btc (Just SyncRun {kind = FirstSyncRuns, stage = Course.Syncing}) (-1) (Just NodeFacts {connections = 8, headers = 900000, initial = False})
      `shouldBe` Just "The wallet index is in its first sync. The wallet index reads the node's chain, up to block 900000. It answers questions about addresses and transactions once it has the node's chain: /health says when."
  it "says that the node downloads the chain while the index stands at the node's best block in the node's first download" $
    syncRefusal btc (Just SyncRun {kind = FirstSyncRuns, stage = Course.Following}) 52000 (Just NodeFacts {connections = 8, headers = 900000, initial = True})
      `shouldBe` Just "The wallet index is in its first sync. The node downloads the chain: the wallet index reads each block that the node gets, and has the node's chain once the download ends. The wallet index has read up to block 52000 of 900000. It answers questions about addresses and transactions once it has the node's chain: /health says when."
  it "does not say the download while the index reads below the node's best block" $
    syncRefusal btc (Just SyncRun {kind = FirstSyncRuns, stage = Course.Syncing}) 52000 (Just NodeFacts {connections = 8, headers = 900000, initial = True})
      `shouldBe` Just "The wallet index is in its first sync. The wallet index has read up to block 52000 of 900000. It answers questions about addresses and transactions once it has the node's chain: /health says when."
  it "still refuses at the node's best block once the download is over, until the sync has ended" $
    syncRefusal btc (Just SyncRun {kind = FirstSyncRuns, stage = Course.Following}) 900000 (Just NodeFacts {connections = 8, headers = 900000, initial = False})
      `shouldBe` Just "The wallet index is in its first sync. The wallet index has read up to block 900000 of 900000. It answers questions about addresses and transactions once it has the node's chain: /health says when."
  it "says why a new first sync waits for a node that deleted its blocks, which -reindex downloads again" $
    syncRefusal btc (Just SyncRun {kind = NewSyncRuns, stage = Course.BlocksGone 2200}) (-1) (Just NodeFacts {connections = 8, headers = 2504, initial = False})
      `shouldBe` Just "The wallet index is in a new first sync. The node has deleted its blocks below height 2200, and the new first sync reads every block: start the node again with -reindex, which downloads them again. The index waits for it. It answers questions about addresses and transactions once it has the node's chain: /health says when."
  it "says that a new first sync runs, and how far" $
    syncRefusal btc (Just SyncRun {kind = NewSyncRuns, stage = Course.Syncing}) 1041 (Just NodeFacts {connections = 8, headers = 1300, initial = False})
      `shouldBe` Just "The wallet index is in a new first sync. The wallet index has read up to block 1041 of 1300. It answers questions about addresses and transactions once it has the node's chain: /health says when."
  it "does not say how far before the node has said anything of itself" $
    syncRefusal btc (Just SyncRun {kind = FirstSyncRuns, stage = Course.Syncing}) 14 Nothing
      `shouldBe` Just "The wallet index is in its first sync. It answers questions about addresses and transactions once it has the node's chain: /health says when."

duringSyncSpec :: SpecWith Small
duringSyncSpec = do
  it "refuses the balance, the transactions and the unspent outputs of a watched address, w0, with the sentence of the sync" $ \made -> do
    app <- servedDuringSync made
    mapM (get app) ["/address/balances?addresses=mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM", "/address/mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM/transactions", "/address/unspent?addresses=mrHYcz4r5eEMZgPk2wmk9igSPgeVoE67LM"]
      `shouldReturn` replicate 3 (refused duringFirstSync)
  it "refuses an address that nothing paid, y9, which it would answer as never used" $ \made -> do
    app <- servedDuringSync made
    get app "/address/balances?addresses=mwFhAGSvuchJ44bNmjVtwamPgTNbG1Pie3" `shouldReturn` refused duringFirstSync
  it "refuses a transaction and its raw bytes by id: the coinbase of block 0, which it holds" $ \made -> do
    app <- servedDuringSync made
    mapM (get app) ["/transactions?txids=18dbe33ff607a212398e9a99e7578f84aea60932ce160e28829f6b467f6423ce", "/transactions/raw?txids=18dbe33ff607a212398e9a99e7578f84aea60932ce160e28829f6b467f6423ce"]
      `shouldReturn` replicate 2 (refused duringFirstSync)
  it "refuses the transactions of a block of its tip layer, block 14" $ \made -> do
    app <- servedDuringSync made
    get app "/transactions/block/303869efab76e02efa2e1466f109e6156620b134102c7d32637d05eba2502192" `shouldReturn` refused duringFirstSync
  it "refuses to publish a transaction, and hands nothing to the node" $ \made -> do
    app <- servedDuringSync made
    post app "/transactions" "text/plain" (hexOf strangerTx) `shouldReturn` refused duringFirstSync
  it "answers the blocks that it has read, block 14 the best, and gives the report of /health, which is not healthy" $ \made -> do
    app <- servedDuringSync made
    best <- get app "/block/best?notx=true"
    others <- mapM (get app) ["/block/heights?heights=13,14&notx=true", "/block/latest?notx=true"]
    health <- get app "/health"
    (best.status, fieldsOf ["height"] best.body, map (.status) others, health.status, fieldsOf ["ok"] health.body)
      `shouldBe` (200, [Number 14], [200, 200], 503, [Bool False])

-- | A transaction that no block of 'madeBlocks' holds, and that pays no
-- watched address: it spends the coinbase of block 2, to x2.
strangerTx :: Tx 'BtcRegTest
strangerTx = spending [OutPoint (txHash (coinbase 2 "x2")) 0] [("x9", 4999990000)]

-- | The questions for 'strangerTx', and for its raw bytes.
strangerAsked, strangerRawAsked :: ByteString
strangerAsked = "/transactions?txids=" <> T.encodeUtf8 (txHashToHex (txHash strangerTx))
strangerRawAsked = "/transactions/raw?txids=" <> T.encodeUtf8 (txHashToHex (txHash strangerTx))

-- | A transaction in hex, as a client posts it.
hexOf :: Tx 'BtcRegTest -> L.ByteString
hexOf = L.fromStrict . T.encodeUtf8 . encodeHex . encodeTx

-- | The routes of a case during a first sync that has read its blocks,
-- 0 to 14, beside a node whose best header is block 20.
servedDuringSync :: Small -> IO Application
servedDuringSync made = servedSyncing made 20 onCourse {reading = Just (14, 20)} (Just SyncRun {kind = FirstSyncRuns, stage = Course.Syncing})

-- | The routes of a case beside a node that the indexer follows, whose
-- best header is a height and that hands no transaction to anyone, with
-- the course of the follower and a sync that has not ended, if one has
-- not. The newest block is 14, 600 seconds old: 1,700,014,000 + 600.
servedSyncing :: Small -> BlockHeight -> Course -> Maybe SyncRun -> IO Application
servedSyncing made headers course syncing = do
  let serving = (servingOf (following btcRegTest 1700014600 headers) made.blocks) {nodeFacts = pure (Just NodeFacts {connections = 8, headers, initial = False})}
  fst <$> (serveSource defaultLimits =<< fixedWalletSource serving Published {wallet = made.wallet, mempool = emptyMempool btcRegTest, heldBack = const False, course, syncing, warnings = [], switched = Nothing})

-- | The routes of a case during a sync that has not ended, beside a node
-- that the indexer does not follow yet and that said something of itself,
-- or nothing.
servedFirstSync :: Small -> Maybe NodeFacts -> Maybe SyncRun -> IO Application
servedFirstSync made facts syncing = do
  let node = NodeAnswers {moment = pure (momentOf btcRegTest 1700014600 NodeState {stage = Starting, facts, held = 0, primed = False}), send = \_ -> pure (NoNode "the test has no node")}
  fst <$> (serveSource defaultLimits =<< fixedWalletSource (servingOf node made.blocks) {nodeFacts = pure facts} Published {wallet = made.wallet, mempool = emptyMempool btcRegTest, heldBack = const False, course = onCourse, syncing, warnings = [], switched = Nothing})

-- | The checks of a type of a report of @/health@: one, or none.
checkOf :: Text -> L.ByteString -> Maybe Value
checkOf name body = listToMaybe [Object check | Array checks <- fieldsOf ["checks"] body, Object check <- checks, parseMaybe (.: "type") check == Just (String name)]

-- | The sentence of the check of the wallet for the one address of the
-- cases that the index refuses.
refusedOne :: L.ByteString
refusedOne = "1 address is refused: the index read a block that paid it before it watched the address. A new first sync makes the index exact again: start the indexer again with --new-sync. On the node that the indexer runs, the node of the indexer downloads the whole chain again; on a node of yours that keeps its blocks, the index reads the whole chain again from your node; on a node of yours with prune=1, start that node again with -reindex, which downloads the whole chain again, and the index waits for it."

-- | The sentence that refuses a question during the first sync of
-- 'servedDuringSync'.
duringFirstSync :: L.ByteString
duringFirstSync = "The wallet index is in its first sync. The wallet index has read up to block 14 of 20. It answers questions about addresses and transactions once it has the node's chain: /health says when."

-- | A node whose report is that of no node, which gives each transaction
-- handed to it the same fate.
nodeGiving :: Publication -> NodeAnswers 'BtcRegTest
nodeGiving publication = NodeAnswers {moment = (noNode defaultHealthLimits btcRegTest "0.1.0").moment, send = \_ -> pure publication}

spenderSpec :: SpecWith Small
spenderSpec = it "gives no spender on the output of a spender record, which it does not follow, though block 3 spends it" $ \made -> do
  app <- served made
  reply <- get app ("/transactions?txids=" <> T.encodeUtf8 (txHashToHex (txHash toZ2)))
  (reply.status, spendersOf reply.body) `shouldBe` (200, [Null])

questionSpec :: Spec
questionSpec =
  it "answers a question as at the moment it began, though the follower folds and gives a newer wallet meanwhile: w0 has 50 coins in it, 200 in the next" $
    withMade madeBlocks $ \made -> do
      -- Blocks 15 to 17 pay w0 50 coins each; the tip layer then holds 12
      -- to 17, and 12 to 14 fold: the store commits new files
      let paying = madeChain (addressKinds btcRegTest) Map.empty (fromMaybe genesisPrev (newestHash made.wallet)) 15 0 [[coinbase h "w0"] | h <- [15 .. 17]]
          moment wallet = Published {wallet, mempool = emptyMempool btcRegTest, heldBack = const False, course = onCourse, syncing = Nothing, warnings = [], switched = Nothing}
          confirmedOf answers = fmap (map (\balance -> balance.confirmed.get)) <$> answers.balances [addressOfName btcRegTest "w0"]
      readers <- newReaders (\published -> published.wallet) (moment made.wallet)
      newer <- stepsOf quietHooks (sourceOf made.blocks) made.wallet [Connect one.checked | one <- paying]
      source <- walletSource (servingOf (noNode defaultHealthLimits btcRegTest "0.1.0") made.blocks) readers id
      during <- withAnswers source (\answers -> giveReaders readers (moment newer) >> confirmedOf answers)
      next <- withAnswers source confirmedOf
      -- 1 × 50 coins, then 4 × 50 coins
      (during, next) `shouldBe` (Right [5000000000], Right [20000000000])

strangerSpec :: Spec
strangerSpec = do
  it "refuses s as an address that it does not watch, though index 0 has its key: block 0 paid s" $
    withForced [(0, "s")] [[coinbase 0 "s"]] $ \made -> do
      app <- served made
      get app "/address/balances?addresses=mfuK1YZniTUty8His24HrFHxxY75oSjrYA" `shouldReturn` notWatched "mfuK1YZniTUty8His24HrFHxxY75oSjrYA"
  it "counts nothing of the mempool at the key of s, which index 1 has, when a transaction of the mempool pays s" $
    withForced [(1, "s")] [[coinbase 0 "w0"]] $ \made ->
      walletPool made.wallet (mempoolSpending 0 "w0" "s") (keyOfName (addressKinds btcRegTest) "s") `shouldBe` Nothing
  it "counts nothing of the mempool at the key of s, which index 1 has, when a transaction of the mempool spends the coinbase that block 1 paid s" $
    withForced [(1, "s")] [[coinbase 0 "w0"], [coinbase 1 "s"]] $ \made ->
      walletPool made.wallet (mempoolSpending 1 "s" "y1") (keyOfName (addressKinds btcRegTest) "s") `shouldBe` Nothing

sharedSpec :: SpecWith Small
sharedSpec = do
  it "refuses w1, and says why" $ \made -> do
    app <- served made
    get app "/address/balances?addresses=mpLdaSa1TrhRHqK6ENqrzmbCegDsoySWhA"
      `shouldReturn` refused "The address mpLdaSa1TrhRHqK6ENqrzmbCegDsoySWhA is refused: another address of the wallet has the same key in the index, so the indexer cannot tell their payments apart."
  it "says in /health that the two addresses of that key are refused, in the check of the wallet, and stays healthy" $ \made -> do
    -- The node follows, its best header is block 0, and block 0 came 600
    -- seconds ago: 1,700,000,000 + 600
    app <- servedWithNode made onCourse (following btcRegTest 1700000600 0)
    reply <- get app "/health"
    (reply.status, checkOf "wallet" reply.body)
      `shouldBe` (200, decode "{\"type\":\"wallet\",\"ok\":true,\"degraded\":true,\"text\":\"2 addresses are refused: each has the same key in the index as another address of the wallet.\",\"data\":{\"first-sync\":null,\"height\":0,\"refused-addresses\":2}}")

-- | The wallet of blocks made in the test, and its blocks.
data Small = Small
  { wallet :: Wallet 'BtcRegTest,
    blocks :: Map.Map BlockHash CheckedBlock
  }

-- | The wallet of blocks made in the test, from height 0, which watches
-- the names w0, w1 ... with the small settings of
-- "Haskoin.Indexer.Wallet.WalletRun".
withMade :: [[Tx 'BtcRegTest]] -> (Small -> IO ()) -> IO ()
withMade = withForced []

-- | 'withMade', with the keys of indexes forced to the keys of other
-- names ('forcedChain').
withForced :: [(Int, String)] -> [[Tx 'BtcRegTest]] -> (Small -> IO ()) -> IO ()
withForced forced txs action = withFolderOf [] $ \folder -> do
  let kinds = addressKinds btcRegTest
      made = madeChain kinds Map.empty genesisPrev 0 0 txs
      blocks = Map.fromList [(one.hash, one.checked) | one <- made]
  -- Closing the wallet opened closes the files of every wallet after it
  bracket (openedWallet (smallSettings btcRegTest) folder [forcedChain kinds "w" forced] quietHooks) closeWallet $ \opened -> do
    wallet <- stepsOf quietHooks (sourceOf blocks) opened [Connect one.checked | one <- made]
    action Small {wallet, blocks}

-- | The blocks of the head of the module.
madeBlocks :: [[Tx 'BtcRegTest]]
madeBlocks = [[coinbase 0 "w0"], [coinbase 1 "w4"]] <> [[coinbase h ("x" <> show h)] | h <- [2 .. 7]] <> [[coinbase 8 "w1"]] <> [[coinbase h ("x" <> show h)] | h <- [9 .. 14]]

-- | Block 0 pays w0; block 1 spends that coinbase to z1, a wallet
-- transaction since it spends an output of w0; block 2 spends the output
-- of z1 to z2, a spender record ('toZ2'); block 3 spends the output of z2
-- to z3, which the wallet keeps nothing of.
spentBlocks :: [[Tx 'BtcRegTest]]
spentBlocks = [[coinbase 0 "w0"], [coinbase 1 "x1", toZ1], [coinbase 2 "x2", toZ2], [coinbase 3 "x3", spending [OutPoint (txHash toZ2) 0] [("z3", 4999970000)]]]

-- | The wallet transaction of 'spentBlocks', and its spender record.
toZ1, toZ2 :: Tx 'BtcRegTest
toZ1 = spending [OutPoint (txHash (coinbase 0 "w0")) 0] [("z1", 4999990000)]
toZ2 = spending [OutPoint (txHash toZ1) 0] [("z2", 4999980000)]

-- | The coinbase of 50 coins of a block of a height to a name.
coinbase :: Int -> String -> Tx 'BtcRegTest
coinbase height name = coinbaseOf height 0 name 5000000000

-- | The routes of a case, with a node, the blocks that it holds, a
-- mempool, the course of the follower and its warnings; and the lines of
-- their log.
servedLogged ::
  NodeAnswers 'BtcRegTest ->
  Map.Map BlockHash CheckedBlock ->
  Small ->
  Mempool 'BtcRegTest ->
  Course ->
  [Text] ->
  IO (Application, IO [String])
servedLogged node blocks made mempool course warnings =
  serveSource defaultLimits =<< fixedWalletSource (servingOf node blocks) Published {wallet = made.wallet, mempool, heldBack = const False, course, syncing = Nothing, warnings, switched = Nothing}

-- | What the program gives the answers of a case: a node, and the blocks
-- that it holds.
servingOf :: NodeAnswers 'BtcRegTest -> Map.Map BlockHash CheckedBlock -> Serving 'BtcRegTest
servingOf node blocks =
  Serving
    { network = btcRegTest,
      node,
      readBlock = \hash -> pure (maybe (Left (Failed (Rest.NotFound "Block not available (pruned data)"))) Right (Map.lookup hash blocks)),
      nodeFacts = pure Nothing,
      advice = programAdvice
    }

-- | The routes of a case, with an empty mempool and no node.
served :: Small -> IO Application
served made = servedWith made (emptyMempool btcRegTest) made.blocks

-- | The routes of a case, with a mempool and the blocks that the node
-- holds, and no node.
servedWith :: Small -> Mempool 'BtcRegTest -> Map.Map BlockHash CheckedBlock -> IO Application
servedWith made mempool blocks = fst <$> servedLogged (noNode defaultHealthLimits btcRegTest "0.1.0") blocks made mempool onCourse []

-- | The routes of a case, with the course of the follower and a node.
servedWithNode :: Small -> Course -> NodeAnswers 'BtcRegTest -> IO Application
servedWithNode made course node = fst <$> servedLogged node made.blocks made (emptyMempool btcRegTest) course []

-- | A mempool of one transaction that spends the 50 coins that block 0
-- pays w0, and pays them to a name, less a fee of 10,000.
mempoolPaying :: String -> Mempool 'BtcRegTest
mempoolPaying = mempoolSpending 0 "w0"

-- | A mempool of one transaction that spends the 50 coins that the
-- coinbase of a height pays a name ('coinbase'), and pays them to
-- another name, less a fee of 10,000.
mempoolSpending :: Int -> String -> String -> Mempool 'BtcRegTest
mempoolSpending height owner name =
  mempoolOn btcRegTest [pooledTx tx 1700020000 [Coin {value = 5000000000, script = toShort (scriptOf owner)}]]
  where
    tx = spending [OutPoint (txHash (coinbase height owner)) 0] [(name, 4999990000)]

-- | A node that the indexer follows, at a second, with 8 peers and its
-- best header at a height.
following :: Network n -> Word64 -> BlockHeight -> NodeAnswers n
following = nodeIn Following True

-- | A node at a stage, whose mempool the indexer had once or not, at a
-- second, with 8 peers and its best header at a height.
nodeIn :: Stage -> Bool -> Network n -> Word64 -> BlockHeight -> NodeAnswers n
nodeIn stage primed network now headers =
  NodeAnswers
    { moment = pure (momentOf network now NodeState {stage, facts = Just NodeFacts {connections = 8, headers, initial = False}, held = 0, primed}),
      send = \_ -> pure (NoNode "the test has no node")
    }

-- | What the report of wallet mode is made from, at a second, with a
-- state of the node, for the version 0.1.0 of the indexer.
momentOf :: Network n -> Word64 -> NodeState -> Moment n
momentOf network now node = Moment {from = FromRest, limits = defaultHealthLimits, network, version = "0.1.0", now, node}

-- | The wallet of the regtest chain of Bitcoin Core at its last block, and
-- its routes, with an empty mempool and no node; with the whole index.
withRegtest :: ((Regtest 'BtcRegTest, Application) -> IO ()) -> IO ()
withRegtest action = withRegtestIndex $ \regtest -> withFolderOf [] $ \folder -> do
  rest <- loadRestChain bitcoinRegtest
  -- Closing the wallet closes the files of every wallet of its steps
  bracket (followedWhere bitcoinRegtest rest 10 12 (\_ _ -> False) folder) (closeWallet . snd) $ \(_, wallet) -> do
    let serving =
          Serving
            { network = bitcoinRegtest.network,
              node = noNode defaultHealthLimits bitcoinRegtest.network "0.1.0",
              readBlock = \hash -> pure (Right (checkedOf rest hash)),
              nodeFacts = pure Nothing,
              advice = programAdvice
            }
    (app, _) <- serveSource defaultLimits =<< fixedWalletSource serving Published {wallet, mempool = emptyMempool bitcoinRegtest.network, heldBack = const False, course = onCourse, syncing = Nothing, warnings = [], switched = Nothing}
    action (regtest, app)

-- | An answer of 200 in JSON.
ok :: L.ByteString -> Reply
ok = Reply 200 [("Content-Type", "application/json")]

-- | A refusal of wallet mode: 400 and the error of haskoin-store for an
-- error of the user, with a reason.
refused :: L.ByteString -> Reply
refused why = Reply 400 [("Content-Type", "application/json")] ("{\"error\":\"user-error\",\"message\":\"" <> why <> "\"}")

-- | The refusal of an address that the index does not watch.
notWatched :: L.ByteString -> Reply
notWatched address = refused ("The address " <> address <> " is refused: the indexer does not watch it, and cannot prove that it was never used. Add the account that holds it.")

-- | Fields of a JSON object, in an order, 'Null' for each that it lacks.
fieldsOf :: [String] -> L.ByteString -> [Value]
fieldsOf names body = case decode body of
  Just (Object fields) -> [maybe Null id (parseMaybe (.: T.pack name) fields) | name <- names]
  _ -> []

-- | The spender of each output of the one transaction of a JSON answer.
spendersOf :: L.ByteString -> [Value]
spendersOf body = case decode body of
  Just [Object tx] | Just (Array outputs) <- parseMaybe (.: "outputs") tx -> [maybe Null id (parseMaybe (.: "spender") output) | Object output <- outputs]
  _ -> []

-- | Both actions give the same reply.
shouldReturnSame :: IO Reply -> IO Reply -> Expectation
shouldReturnSame mine whole = (,) <$> mine <*> whole >>= uncurry shouldBe
