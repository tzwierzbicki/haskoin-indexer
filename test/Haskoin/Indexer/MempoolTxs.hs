{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Unconfirmed transactions on the outputs of the regtest chain, for the
-- tests of the mempool layer and of the answers that join it. Their bytes
-- and ids come from @test\/data\/mempool\/make_txs.py@, which uses nothing
-- of the indexer or of haskoin-core: the ids here are literals, not
-- hashes that the code under test made.
--
-- * 'spend' spends output 1 of @831a3f…@, the 2,499,990,000 that block
--   206 pays to mqxi, and pays 1,000,000,000 back to mqxi and
--   1,499,980,000 to mh5C: a fee of 10,000. It came at 1,750,150,000.
-- * 'child' spends output 0 of 'spend', and pays 999,990,000 to mh5C. It
--   came at 1,750,150,100.
-- * 'rival' spends what 'spend' spends, and pays 2,499,980,000 to mh5C. It
--   came at 1,750,150,050.
-- * 'doomed' spends output 0 of @033f3d…@, 19,999,990,000 to bcrt1qf8my,
--   which input 0 of @6d2fd30c…@ spends in block 216, and pays
--   19,999,980,000 to mh5C; 'doomedChild' spends its output, and pays
--   19,999,970,000 to mh5C. They came at 1,750,150,200 and 1,750,150,300.
--
-- 'fromChain' gives a transaction of a block of the chain as though it
-- were unconfirmed, for a test of a block that confirms it.
module Haskoin.Indexer.MempoolTxs
  ( Pooled (..),
    spend,
    child,
    rival,
    doomed,
    doomedChild,
    fromChain,
    mempoolOf,
    mqxiScript,
    mh5cScript,
    mh5c,
  )
where

import Data.ByteString.Short (toShort)
import Data.ByteString (ByteString)
import Data.Text (Text)
import Haskoin.Address (Address)
import Haskoin.Indexer.Hex (hex, txHash)
import Haskoin.Indexer.Layers.Mempool (Coin (..), Member (..), Mempool, addTx, emptyMempool)
import Data.Serialize (decode, encode)
import Haskoin.Block.Common (Block (..))
import Haskoin.Indexer.RegtestAddresses (named)
import Haskoin.Indexer.RegtestData (NodeBlock (..), NodeInput (..), NodePrevout (..), NodeTx (..), loadBlockAt, loadChain)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (Tx, TxHash, decodeTx)

-- | An unconfirmed transaction: its id, the transaction, and what the
-- mempool layer keeps of it.
data Pooled = Pooled
  { txid :: TxHash,
    tx :: Tx,
    member :: Member
  }

-- | See the head of the module.
spend, child, rival :: Pooled
spend =
  pooled
    "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b"
    "02000000016b8e8e1b5d6cf5e8669070bf58d1682f69231cc2f7e15e9ae3cc4162853f1a830100000000fdffffff0200ca9a3b000000001976a9147290b1f3b73e06d05ba2ee5334b1a3e65e8e7cb388ace0e06759000000001976a914111111111111111111111111111111111111111188ac00000000"
    1750150000
    [Coin {value = 2499990000, script = toShort mqxiScript}]
child =
  pooled
    "8447fcdbf07a7727cbaf63d239dee490ec6c77ee6b749726390b1989a9d506e3"
    "02000000019b4f0f81228079d8611b16a2ae3d752dc592c33d6ea5dd9f6941dbb9b9e828be0000000000fdffffff01f0a29a3b000000001976a914111111111111111111111111111111111111111188ac00000000"
    1750150100
    [Coin {value = 1000000000, script = toShort mqxiScript}]
rival =
  pooled
    "ca84df8ed2633a60d4649a3e44bfac8af6108c37a2f8765b68b374710302bedd"
    "02000000016b8e8e1b5d6cf5e8669070bf58d1682f69231cc2f7e15e9ae3cc4162853f1a830100000000fdffffff01e0aa0295000000001976a914111111111111111111111111111111111111111188ac00000000"
    1750150050
    [Coin {value = 2499990000, script = toShort mqxiScript}]

-- | See the head of the module.
doomed, doomedChild :: Pooled
doomed =
  pooled
    "09434fd255387dfa955659b8af428306db809e48abe2553c258d875788d7e718"
    "02000000017a6d34f219aa6821d1a0fea364a70e67e146ab846f87e715ff68f77cb53d3f030000000000fdffffff01e07917a8040000001976a914111111111111111111111111111111111111111188ac00000000"
    1750150200
    [Coin {value = 19999990000, script = toShort (hex "001449f6432bcd4b9ea228756810bd715be312731056")}]
doomedChild =
  pooled
    "fe6ebc414b523cc8171e5f4c7c0f6204d194bcc5bd7277e915ccdb0e21269ea7"
    "020000000118e7d78857878d253c55e2ab489e80db068342afb8595695fa7d3855d24f43090000000000fdffffff01d05217a8040000001976a914111111111111111111111111111111111111111188ac00000000"
    1750150300
    [Coin {value = 19999980000, script = toShort mh5cScript}]

-- | The transaction at a place of the block of the main chain at a
-- height, as though it came unconfirmed at a second: its bytes from the
-- block file, decoded by haskoin-core, and its coins from the node's
-- description of the chain.
fromChain :: Int -> Int -> Word -> IO Pooled
fromChain height place time = do
  chain <- loadChain
  (_, bytes) <- loadBlockAt height
  block <- either fail pure (decode bytes) :: IO Block
  let tx = block.txs !! place
      node = (chain !! height).transactions !! place
      coins = [Coin {value = prevout.amount, script = toShort (hex prevout.script)} | NodeInput {prevout = Just prevout} <- node.inputs]
  pure Pooled {txid = txHash node.txid, tx, member = Member {raw = toShort (encode tx), time = fromIntegral time, coins}}

-- | A transaction of an id and bytes in hex, that came at a second and
-- spends coins.
pooled :: Text -> Text -> Word -> [Coin] -> Pooled
pooled txid bytes time coins =
  Pooled
    { txid = txHash txid,
      tx = either error id (decodeTx (hex bytes)),
      member = Member {raw = toShort (hex bytes), time = fromIntegral time, coins}
    }

-- | A mempool of regtest with transactions, added in their order.
mempoolOf :: [Pooled] -> Mempool
mempoolOf = foldl (\mempool one -> addTx one.txid one.tx one.member mempool) (emptyMempool btcRegTest)

-- | The scripts of mqxi and of mh5C, the address of the hash 11…11.
mqxiScript, mh5cScript :: ByteString
mqxiScript = hex "76a9147290b1f3b73e06d05ba2ee5334b1a3e65e8e7cb388ac"
mh5cScript = hex "76a914111111111111111111111111111111111111111188ac"

-- | The address mh5CE8Nbj38iND267s4XnvhSmhDW7yWc6Q, which only 'spend',
-- 'child' and 'rival' pay.
mh5c :: Address
mh5c = named "mh5CE8Nbj38iND267s4XnvhSmhDW7yWc6Q"
