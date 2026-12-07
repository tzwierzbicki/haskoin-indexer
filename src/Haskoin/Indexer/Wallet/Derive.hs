{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Derive
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The addresses of a chain of an account: the output script of each
-- index, and its address key.
--
-- == The problem
--
-- Wallet mode watches the addresses of each chain from index 0 to 100,000
-- past the last one used (its window). It finds them in the
-- blocks by their address key, the 12 bytes that the whole index names an
-- address with ("Haskoin.Indexer.Scan.AddressKey"). If wallet mode
-- computed that key in another way, an address of the wallet could be
-- missed, and its history with it.
--
-- == The design
--
-- The script of index @i@ is the one of the address that haskoin-core
-- gives the key @i@ of the chain, for the type of the account: the key is
-- derived with 'tryDerivePubPath', the address with 'xPubAddr',
-- 'xPubWitnessAddr' or 'xPubCompatWitnessAddr', and its script with
-- 'addressToScriptBS'. The address key is 'addressKey' of the whole
-- index, as it is: one function computes the key everywhere.
--
-- An index gives nothing when BIP 32 gives no key there (once in 2^127),
-- as Bitcoin Core and @hw@ skip it, or when it has the hard bit: the
-- chains have 2^31 addresses.
--
-- Each address costs a derivation of an elliptic curve point: 20 µs on
-- one core, so a window of 100,001 addresses takes 2 s (section "Wallet
-- mode" of @architecture.md@). 'addressKeys' gives the keys of a
-- range as a lazy list, so that its user keeps only what it stores. The
-- functions are pure: the chains of a wallet, or parts of one chain, can
-- be derived on several cores at once with the same code. A faster
-- derivation of its own would be a second one beside haskoin-core's,
-- which could differ from it.
module Haskoin.Indexer.Wallet.Derive
  ( chainScript,
    chainAddressKey,
    addressKeys,
  )
where

import Data.ByteString (ByteString)
import Haskoin.Address (Address, addressToScriptBS)
import Haskoin.Crypto.Keys.Extended (DerivPathI (..), KeyIndex, XPubKey, tryDerivePubPath, xPubAddr, xPubCompatWitnessAddr, xPubWitnessAddr)
import Haskoin.Indexer.Scan.AddressKey (AddressKey, addressKey)
import Haskoin.Indexer.Wallet.Descriptor (Chain (..), ScriptType (..))
import Haskoin.Network.Data (Network)
import Haskoin.Util (eitherToMaybe)

-- | The output script of an index of a chain, or 'Nothing' where the
-- chain has no key.
chainScript :: Chain -> KeyIndex -> Maybe ByteString
chainScript chain index
  | index >= 0x80000000 = Nothing
  | otherwise = addressToScriptBS . address chain.script =<< eitherToMaybe (tryDerivePubPath (Deriv :/ index) chain.key)
  where
    address :: ScriptType -> XPubKey -> Address
    address script = case script of
      Pkh -> xPubAddr
      Wpkh -> xPubWitnessAddr
      ShWpkh -> xPubCompatWitnessAddr

-- | The address key of an index of a chain on a network, or 'Nothing'
-- where the chain has no key.
chainAddressKey :: Network -> Chain -> KeyIndex -> Maybe AddressKey
chainAddressKey network chain index = addressKey network =<< chainScript chain index

-- | The address keys of the indexes of a range of a chain, the first and
-- the last included, each with its index, in the order of the indexes: a
-- lazy list, which costs memory only for what its user keeps.
addressKeys :: Network -> Chain -> KeyIndex -> KeyIndex -> [(KeyIndex, AddressKey)]
addressKeys network chain from to =
  [(index, key) | index <- [from .. min to 0x7fffffff], Just key <- [chainAddressKey network chain index]]
