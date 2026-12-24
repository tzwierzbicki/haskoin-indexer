{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Web.AddressText
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The addresses that a request names, each with its text.
--
-- == The problem
--
-- A wallet asks the balances of hundreds of addresses at a time, and the
-- answer names each of them again. haskoin-core reads an address and
-- writes it, each time with its checksum: 0.7 µs of the 3.1 that an
-- address of such a question took.
--
-- == The design
--
-- The text of an address in the form that haskoin-core writes is also its
-- text in the answer, so it is kept with the address and copied. A SegWit
-- address in that form is read by a kernel in C
-- ("Haskoin.Indexer.Kernel.SegWit"). Any other text is read by
-- haskoin-core, which so decides what is an address, and it is kept when
-- its form is the one of haskoin-core. A test compares the text kept with
-- the one that haskoin-core writes.
module Haskoin.Indexer.Web.AddressText
  ( Named (..),
    readNamed,
  )
where

import Data.Char (isAsciiUpper)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Address (Address (..), addrToText, textToAddr, witnessAddress)
import Haskoin.Indexer.Kernel.SegWit (readSegWit)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (ChainParams (..), Net, Network)

-- | An address with its text, as haskoin-core writes it.
data Named (n :: Net) = Named
  { address :: !(Address n),
    -- | Lazy: it is written only for an answer, when the request gave
    -- another text of the address.
    text :: Text
  }
  deriving (Eq, Show)

-- | The address that a text names on a network, as
-- 'Haskoin.Address.textToAddr' reads it.
readNamed :: (KnownNetwork n) => Network n -> Text -> Maybe (Named n)
readNamed network asked = case network.params of
  BitcoinParams prefix
    | Just (version, program) <- readSegWit prefix asked, Just address <- witnessAddress version program -> Just (Named address asked)
  _ -> named <$> textToAddr asked
  where
    named address = Named {address, text = if asWritten address then asked else addrToText address}
    -- An address of Base58 has one text. One of Bitcoin Cash can be given
    -- in Base58, in capitals or without its prefix.
    asWritten address = case network.params of
      BitcoinParams _ -> isBase58 address
      BitcoinCashParams {} -> T.any (== ':') asked && not (T.any isAsciiUpper asked)
    isBase58 = \case
      PubKeyAddress _ -> True
      ScriptAddress _ -> True
      _ -> False
