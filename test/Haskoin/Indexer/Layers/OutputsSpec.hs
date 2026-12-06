{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The outputs of a transaction read in its bytes, with no decode, on
-- the transactions of "Haskoin.Indexer.MempoolTxs", and on bytes that are
-- not one whole transaction.
module Haskoin.Indexer.Layers.OutputsSpec (spec) where

import Data.ByteString.Short (toShort)
import Data.ByteString.Short qualified as SBS
import Data.Maybe (isJust)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Layers.Mempool (Member (..))
import Haskoin.Indexer.Layers.Outputs
import Haskoin.Indexer.MempoolTxs (Pooled (..), fan, fromChain, mh5cScript, mqxiScript)
import Test.Hspec

spec :: Spec
spec = describe "the outputs of a transaction in its bytes" $ do
  it "are read one by one, each with its amount and its script" $
    -- fan pays 700,000,000 to mh5C, 800,000,000 to mqxi and 999,980,000
    -- to mh5C
    map (outputIn fan.member.raw fan.member.starts) [0, 1, 2]
      `shouldBe` [ Just Coin {value = 700000000, script = toShort mh5cScript},
                   Just Coin {value = 800000000, script = toShort mqxiScript},
                   Just Coin {value = 999980000, script = toShort mh5cScript}
                 ]
  it "end at the last output" $
    outputIn fan.member.raw fan.member.starts 3 `shouldBe` Nothing
  it "are read after the marker and the flag of a witness" $ do
    -- In chain.json, transaction 3 of block 122, fa5953f5..., has a
    -- witness, and pays 2,500,000,000 to a key hash and 2,499,990,000 to a
    -- witness key hash
    witnessed <- fromChain 122 3 1750150000
    map (outputIn witnessed.member.raw witnessed.member.starts) [0, 1]
      `shouldBe` [ Just Coin {value = 2500000000, script = toShort (hex "76a91449f6432bcd4b9ea228756810bd715be31273105688ac")},
                   Just Coin {value = 2499990000, script = toShort (hex "00147290b1f3b73e06d05ba2ee5334b1a3e65e8e7cb3")}
                 ]
  it "are not found in bytes that end inside an output" $
    -- fan without its last 10 bytes: the 4 of its lock time, and 6 of the
    -- script of its output 2
    outputStarts (SBS.take (SBS.length fan.member.raw - 10) fan.member.raw) `shouldBe` Nothing
  it "are not found in a witness that ends too soon" $ do
    -- fa5953f5... with its witness 2 bytes short and its lock time kept
    witnessed <- fromChain 122 3 1750150000
    let raw = witnessed.member.raw
    outputStarts (SBS.take (SBS.length raw - 6) raw <> SBS.drop (SBS.length raw - 4) raw) `shouldBe` Nothing
  it "are not found in bytes with one byte more than the transaction" $
    outputStarts (fan.member.raw <> SBS.singleton 0) `shouldBe` Nothing
  it "are not looked for when their count is more than the bytes can hold" $
    -- Version 2; one input of 36 bytes of outpoint, no script and a
    -- sequence; 2^32 outputs (0xff and 8 bytes); a lock time. The 4 bytes
    -- after the count hold no output of 9 bytes or more
    outputStarts (toShort (hex "020000000100000000000000000000000000000000000000000000000000000000000000000000000000ffffffffff000000000100000000000000"))
      `shouldBe` Nothing
  it "are found only when each length is written in its shortest form" $
    -- The same transaction, with the length of the script of its output,
    -- 1, written in 1 byte, then in 3 (0xfd and 2 bytes)
    map
      (isJust . outputStarts . toShort . hex)
      [ "020000000100000000000000000000000000000000000000000000000000000000000000000000000000ffffffff0100e1f505000000000151" <> "00000000",
        "020000000100000000000000000000000000000000000000000000000000000000000000000000000000ffffffff0100e1f50500000000fd010051" <> "00000000"
      ]
      `shouldBe` [True, False]
  it "are not found after a marker followed by a flag other than that of a witness" $
    -- Version 2, the marker 0x00 and the flag 0x02, then what would read as
    -- 2 outputs of no amount and no script, and a lock time
    outputStarts (toShort (hex "02000000000200000000000000000000000000000000000000000000")) `shouldBe` Nothing
  it "are found in a witness only when one of its stacks holds an item" $
    -- Version 2, the marker and the flag, one input, one output of no
    -- amount and no script, then the stack of the input: one empty item,
    -- then no item; a lock time
    map
      (isJust . outputStarts . toShort . hex)
      [ "0200000000010100000000000000000000000000000000000000000000000000000000000000000000000000ffffffff01000000000000000000" <> "0100" <> "00000000",
        "0200000000010100000000000000000000000000000000000000000000000000000000000000000000000000ffffffff01000000000000000000" <> "00" <> "00000000"
      ]
      `shouldBe` [True, False]
