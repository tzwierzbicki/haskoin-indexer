-- |
-- Module      : Haskoin.Indexer.Scan.Tokens
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The outputs that hold tokens on Bitcoin Cash, in the records of an
-- address: the mark in their amount.
--
-- == The problem
--
-- Since May 2023 an output of Bitcoin Cash can hold tokens (CashTokens).
-- They are at the front of its script field, before the script that
-- locks it: a token prefix that starts with the byte @ef@. haskoin-core
-- gives such an output the address of the script after the prefix, so
-- its address key is the key of that script, and it is in the record of
-- the address with the outputs without tokens
-- ('Haskoin.Indexer.Scan.AddressKey.addressKey').
--
-- An unspent output of an address is answered with no read of the
-- node's files: its script is the script of the address
-- ("Haskoin.Indexer.Settled.Addresses"). The script of an output with
-- tokens is not: haskoin-store gives its whole script field, the prefix
-- included, and the wallet @hw@ tells an output with tokens by the first
-- byte of that field alone, and must never spend it as a plain coin. So
-- the answer must read the field of each output with tokens, and only of
-- those: a page of 200,000 unspent outputs must not read 200,000
-- transactions when almost none holds tokens.
--
-- == The design
--
-- The record of an output holds a bit that says that the output holds
-- tokens: bit 62 of its amount, 'tokenMark'. No amount of a chain has
-- that bit, as all the coins of Bitcoin and of Bitcoin Cash are below
-- 2^51 satoshis, and a Bitcoin index never has it. Bits 51 to 61 are the
-- index of the output in its transaction
-- ("Haskoin.Indexer.Scan.OutputIndex"). Bit 63 is the mark of an unspent
-- output that step 4 of the first build sets and takes away
-- ('Haskoin.Indexer.Files.Address.Build.unspentMark').
--
-- The mark is set where the script field is seen, and then moves with
-- the amount, as it is:
--
-- * the scanner kernel sets it in the funding record of each output
--   whose key is the key of the script after a token prefix
--   (@HASKOIN_INDEXER_SCAN_TOKEN_MARK@ of the C header), for the first
--   build and for each block of the tip layer;
-- * the tip layer sets it in the record of each spent output that holds
--   tokens ("Haskoin.Indexer.Scan.Summary"), so that a recent record
--   lists a spent output of the base with the bytes that the base has
--   for it, which a join compares;
-- * the records of the address files keep it in the amount of each
--   unspent output, and of each spent output of a recent record
--   ("Haskoin.Indexer.Files.Address.Record").
--
-- Every sum of amounts takes it away ('withoutMark'): what an address
-- received, its balance and what the outputs spent of a recent record
-- held, in the records and in the answers. The value of an unspent
-- output in an answer is its amount without the mark, and an output
-- with the mark gets its script field from its transaction in the
-- node's files.
--
-- Rejected: a list of the outputs with tokens in each record, which
-- changes the format of every record; a bit of the position or of the
-- number of the transaction, which are in the key of the sort of the
-- funding records, and which a chain could one day fill; the script of
-- every unspent output read from the node's files.
module Haskoin.Indexer.Scan.Tokens
  ( tokenMark,
    marked,
    holdsTokens,
    withoutMark,
    scriptHoldsTokens,
  )
where

import Data.Bits (testBit, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.Maybe (isJust)
import Data.Word (Word64)
import Haskoin.Indexer.Networks (hasTokens)
import Haskoin.Network.Data (Network)
import Haskoin.Script.CashToken (splitTokenData)

-- | The mark of an output that holds tokens in the amount of its record:
-- bit 62.
tokenMark :: Word64
tokenMark = 0x4000000000000000

-- | The amount of a record of an output: its amount in satoshis, with
-- 'tokenMark' when the output holds tokens.
marked :: Bool -> Word64 -> Word64
marked tokens amount = if tokens then amount .|. tokenMark else amount

-- | Whether the amount of a record of an output says that the output
-- holds tokens.
holdsTokens :: Word64 -> Bool
holdsTokens amount = testBit amount 62

-- | The amount in satoshis of a record of an output: its low 51 bits,
-- without 'tokenMark' and without the index of the output
-- ("Haskoin.Indexer.Scan.OutputIndex").
withoutMark :: Word64 -> Word64
withoutMark amount = amount .&. 0x7ffffffffffff

-- | Whether the script field of an output holds tokens on a network, as
-- haskoin-core reads it: on Bitcoin Cash, a field that starts with a
-- valid token prefix ('splitTokenData'). The definition, for the
-- reference of the scan and the tests: the scanner kernel reads the
-- prefix itself.
scriptHoldsTokens :: Network n -> ByteString -> Bool
scriptHoldsTokens network script = hasTokens network && either (const False) (isJust . fst) (splitTokenData script)
