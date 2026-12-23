{-# LANGUAGE OverloadedStrings #-}

-- | The addresses of a trial: those that a node names in an output, and
-- every form of an address of Bitcoin Cash that haskoin-store reads or
-- refuses ('addressForms'), made with haskoin-core's CashAddr and Base58.
--
-- A CashAddr is made here from its version byte, not by haskoin-core's
-- 'Haskoin.Address.CashAddr.cash32encodeType', which refuses the types
-- that no address has: the trial asks one of type 15 on purpose.
module Trial.Addresses
  ( addressesOf,
    cashAddress,
    addressForms,
    unpaidCash,
    mainnetAddress,
  )
where

import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.Bytewise.Json (Value)
import Data.Char (isAlpha, toUpper)
import Data.List (elemIndex)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word8)
import Haskoin.Address.Base58 (encodeBase58Check)
import Haskoin.Address.CashAddr (cash32decode, cash32encode)
import Haskoin.Crypto.Hash (sha256)
import Trial.Rpc (items, maybeField, text)

-- | The addresses of an output script, as a node gives it in a block or a
-- transaction: Bitcoin Core names one, Bitcoin Cash Node a list.
addressesOf :: Value -> [Text]
addressesOf script = case (maybeField "address" script, maybeField "addresses" script) of
  (Just address, _) -> [text address]
  (_, Just list) -> map text (items list)
  _ -> []

-- | A CashAddr of a prefix, a type (0 a key hash, 1 a script hash, 2 and 3
-- the same for a receiver that takes tokens) and a payload of 20, 24, 28,
-- 32, 40, 48, 56 or 64 bytes.
cashAddress :: Text -> Word8 -> ByteString -> Text
cashAddress prefix kind payload =
  fromMaybe (error "a CashAddr of a payload of no size of an address") $
    cash32encode prefix (B.cons ((kind `shiftL` 3) .|. sizeCode) payload)
  where
    sizeCode = maybe (error "no such size") fromIntegral (elemIndex (B.length payload) [20, 24, 28, 32, 40, 48, 56, 64])

-- | The prefix, the type and the payload of a CashAddr with its prefix.
uncash :: Text -> (Text, Word8, ByteString)
uncash address = case cash32decode (T.toLower address) >>= \(prefix, bytes) -> (prefix,) <$> B.uncons bytes of
  Just (prefix, (version, payload)) -> (prefix, version `shiftR` 3, payload)
  Nothing -> error ("not a CashAddr: " <> T.unpack address)

-- | Every form of an address of Bitcoin Cash that haskoin-store reads or
-- refuses, as (name, text): CashAddr with and without its prefix, in
-- capitals, the token-aware forms, Base58, and the forms of another type,
-- size, case or network.
addressForms :: Text -> [(Text, Text)]
addressForms address =
  [ ("cashaddr", plain),
    ("no prefix", unprefixed plain),
    ("capitals", T.toUpper plain),
    ("token-aware", tokens),
    ("token-aware, no prefix", unprefixed tokens),
    ("type 15", cashAddress prefix 15 payload),
    ("mixed case", mixed),
    ("of mainnet", cashAddress "bitcoincash" kind payload)
  ]
    <> sized
  where
    (prefix, kind, payload) = uncash address
    plain = cashAddress prefix kind payload
    tokens = cashAddress prefix (kind .|. 2) payload
    unprefixed = T.drop 1 . T.dropWhile (/= ':')
    -- the last letter of the text, in capitals
    letter = last [i | i <- [1 .. T.length plain - 1], isAlpha (T.index plain i)]
    mixed = T.take letter plain <> T.singleton (toUpper (T.index plain letter)) <> T.drop (letter + 1) plain
    base58 version = encodeBase58Check (B.cons version payload)
    sized
      | B.length payload == 20 =
          [ ("base58", base58 (if kind == 0 then 111 else 196)),
            ("base58 of mainnet", base58 (if kind == 0 then 0 else 5)),
            ("token-aware of 32 bytes", cashAddress prefix (kind .|. 2) (encode (sha256 payload)))
          ]
      -- A script hash of 32 bytes (P2SH32) has a Base58 form too, which
      -- haskoin-core 4 reads with the version of a script hash alone
      | kind .&. 1 == 1 =
          [ ("base58 of 32 bytes", base58 196),
            ("base58 of 32 bytes, of mainnet", base58 5),
            ("base58 of 32 bytes, version of a key", base58 111)
          ]
      | otherwise = []

-- | An address of regtest of Bitcoin Cash that no output pays.
unpaidCash :: Text
unpaidCash = cashAddress "bchreg" 0 (B.take 20 (encode (sha256 ("unpaid" :: ByteString))))

-- | An address of mainnet, on Bitcoin Cash or not.
mainnetAddress :: Bool -> Text
mainnetAddress cash
  | cash = "bitcoincash:qpm2qsznhks23z7629mms6s4cwef74vcwvy22gdx6a"
  | otherwise = "1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2"
