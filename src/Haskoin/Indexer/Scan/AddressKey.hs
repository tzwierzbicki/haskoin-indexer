{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Scan.AddressKey
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The address key: the 12 bytes that name an address inside the index.
--
-- == The problem
--
-- The index answers questions about an address: its balance, its history
-- and its unspent outputs. The first build finds the address of each of
-- the 4 billion outputs of the chain, and of each output that an input
-- spends, and groups what it found by address. A value of haskoin-core
-- for each address, with its kind and its hash, would cost an allocation
-- for each output, and addresses of different kinds have different
-- sizes. The index needs a name of one fixed size that the scanner can
-- compute from the bytes of a script.
--
-- == The design
--
-- The key of an address is the first 12 bytes of the SHA-256 of its
-- output script. An address has one output script on its network, so it
-- has one key, and a wallet that asks about an address gives its script
-- ('addressScript') to get the key.
--
-- A script has a key when it has an address, and it has an address
-- exactly when haskoin-core gives it one on the network
-- ('scriptToAddressBS'), which is what Haskoin Store indexes. A script
-- that pays to a bare public key has no address, nor has a multisig
-- script, a data output or a script that is not standard: an output with
-- such a script is in no record of an address.
--
-- Why 12 bytes: the record of an address holds its amounts, and nothing
-- checks them when they are read, so the key alone must make it
-- practically impossible that two addresses share a record. With 12
-- bytes the chance is about 1 in 10^11 over the whole chain, and nobody
-- can search for a second script with the key of a given one (2^96
-- attempts). With 8 bytes it would be about 6%.
--
-- == Two implementations
--
-- 'addressKey' here is the definition: haskoin-core decides, and the
-- hash is the one of haskoin-core. The scanner kernel in C classifies a
-- script by its bytes and hashes it itself
-- ('Haskoin.Indexer.Kernel.ScanRecords.addressKey'), because it does so
-- for every output of the chain. A test demands that both agree on
-- scripts of every kind and on scripts that are close to one. Use this
-- one for a script or two, and where no speed is needed.
module Haskoin.Indexer.Scan.AddressKey
  ( AddressKey (..),
    addressKeySize,
    addressKey,
    addressScript,
    scriptKey,
    keyOfAddress,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Short (ShortByteString, fromShort, toShort)
import Data.ByteString.Short qualified as SBS
import Data.Maybe (fromMaybe)
import Data.String (IsString (..))
import Haskoin.Address (Address (..), addressToScriptBS, isCashAddress, scriptToAddressBS)
import Haskoin.Crypto.Hash (sha256)
import Haskoin.Indexer.Kernel.Sha256 (sha256Start)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Network)
import Haskoin.Util (decodeHex, eitherToMaybe, encodeHex)

-- | The key of an address: 12 bytes. It is ordered as its bytes are, which
-- is the order of the address file.
--
-- It shows and reads as the hex of its bytes, as the hashes of
-- haskoin-core do. A literal that is not hex is a mistake in the program
-- and stops it.
newtype AddressKey = AddressKey ShortByteString
  deriving (Eq, Ord)

-- | The hex of the 12 bytes, in quotes.
instance Show AddressKey where
  showsPrec _ (AddressKey bytes) = shows (encodeHex (fromShort bytes))

-- | From the hex of the 12 bytes.
instance IsString AddressKey where
  fromString hex = AddressKey (toShort (fromMaybe (error ("not the hex of an address key: " <> hex)) (decodeHex (fromString hex))))

-- | Bytes of an address key.
addressKeySize :: Int
addressKeySize = 12

-- | The key of the address of an output script on a network, or 'Nothing'
-- for a script that has no address there.
--
-- The key is the one of the script of the address, which is the script
-- that was given in every case but one: on Bitcoin Cash, the script
-- field of an output that holds tokens starts with a token prefix, and
-- its address is the one of the script after the prefix.
--
-- The network is in the type: the value only says which one is meant.
addressKey :: forall n. (KnownNetwork n) => Network n -> ByteString -> Maybe AddressKey
addressKey _ script = scriptKey <$> (eitherToMaybe (scriptToAddressBS @n script) >>= addressToScriptBS)

-- | The script of the outputs that the index lists under an address, or
-- 'Nothing' for an address that has none: the script of its key.
--
-- An address that no output script has gets 'Nothing': a CashAddr of a
-- type or a size that has no constructor of its own in haskoin-core
-- ('isCashAddress'), among them the token-aware addresses of type 2
-- and 3. haskoin-core gives a token-aware address the script of its plain
-- form ('addressToScriptBS'), but Haskoin Store keys its tables by the
-- address as 'scriptToAddressBS' gives it, which is never such an
-- address: it answers a token-aware address with an empty list and a
-- zero balance, and so does the index.
addressScript :: Address n -> Maybe ByteString
addressScript address
  | isCashAddress address = Nothing
  | otherwise = addressToScriptBS address

-- | The first 12 bytes of the SHA-256 of a script: its address key, when
-- the script has an address. This does not look at the script.
scriptKey :: ByteString -> AddressKey
scriptKey = AddressKey . SBS.take addressKeySize . (.get) . sha256

-- | The key of an address: the 'scriptKey' of its 'addressScript', which
-- a test compares with this.
--
-- Every question about an address starts here, so the 22 to 42 bytes of
-- the script are put together around the bytes that the address holds, and
-- hashed in one call: through the operations of the script and its encoder,
-- in haskoin-core, a key took 0.3 µs of the 3.1 of a balance.
keyOfAddress :: Address n -> Maybe AddressKey
keyOfAddress = \case
  PubKeyAddress hash -> keyOf ("\x76\xa9\x14" <> hash.get <> "\x88\xac")
  ScriptAddress hash -> keyOf ("\xa9\x14" <> hash.get <> "\x87")
  WitnessPubKeyAddress hash -> keyOf ("\x00\x14" <> hash.get)
  WitnessScriptAddress hash -> keyOf ("\x00\x20" <> hash.get)
  Script32Address hash -> keyOf ("\xaa\x20" <> hash.get <> "\x87")
  address -> scriptKey <$> addressScript address
  where
    keyOf = Just . AddressKey . sha256Start addressKeySize
