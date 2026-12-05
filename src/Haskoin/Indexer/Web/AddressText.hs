{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Web.AddressText
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The text of an address, as haskoin-core writes it ('addrToText'), in
-- a fraction of its time, for the JSON of the answers
-- ("Haskoin.Indexer.Web.Json").
--
-- == The problem
--
-- A transaction in JSON names the address of each output and of each
-- output that it spends, and an unspent output names its own. On
-- mainnet, the text of the addresses took 70 to 80% of the time of the
-- encoding of the large answers: 1.4 µs for each address of the
-- transactions of a block, and 1.8 µs for each of 200,000 unspent
-- outputs of an address of Base58 (@architecture.md@, "Through HTTP").
-- haskoin-core hashes the checksum of Base58 with @crypton@, which has no
-- code for the SHA instructions of the processor, divides a number of
-- @Integer@ for its digits, and walks lists of five bits for Bech32.
--
-- == The design
--
-- The two forms of the networks of Bitcoin are written here, straight
-- into the buffer of a 'Builder':
--
-- * __Base58__, for an address of a public key or a script hash: the
--   checksum is the double SHA-256 of the kernel in C
--   ("Haskoin.Indexer.Kernel.Sha256"), and the digits come from limbs of
--   58^5 in machine words.
-- * __Bech32 and Bech32m__, for a SegWit address: the groups of five
--   bits are read from the bytes as they are written, and the checksum
--   runs over them in a machine word.
--
-- On the 20,476 addresses of 6 blocks of mainnet, a text took 0.36 µs in
-- Base58 and 0.23 µs in Bech32, against 1.6 µs with haskoin-core.
-- 'addressJsonBytes' writes the same bytes into a string of their own,
-- for an answer that names one address many times.
--
-- Every other case is the text of haskoin-core: CashAddr, an address
-- that a network has no text for, a human-readable part that is not in
-- lowercase. So the text is the same for every address on every network,
-- which the tests check against 'addrToText' on generated addresses.
-- The alternative, text of the addresses kept with the answers, would
-- cost the memory of a string for each output, and the same time once.
module Haskoin.Indexer.Web.AddressText
  ( addressText,
    addressJson,
    addressJsonBytes,
  )
where

import Control.Monad (when)
import Data.Bits (shiftL, shiftR, xor, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (Builder, byteString, toLazyByteString)
import Data.ByteString.Builder.Prim (primBounded)
import Data.ByteString.Builder.Prim.Internal (BoundedPrim, boundedPrim, runB, sizeBound)
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Lazy qualified as L
import Data.ByteString.Short (ShortByteString)
import Data.ByteString.Short qualified as SBS
import Data.ByteString.Unsafe qualified as BU
import Data.Maybe (fromMaybe, isJust)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (Ptr, minusPtr, plusPtr)
import Foreign.Storable (peekElemOff, pokeByteOff, pokeElemOff)
import Haskoin.Address (Address (..), addrToText)
import Haskoin.Crypto.Hash (Hash160 (..), Hash256 (..))
import Haskoin.Indexer.Kernel.Sha256 (doubleSha256)
import Haskoin.Network.Data (Network (..))

-- | The text of an address on a network, as the bytes of its characters,
-- or 'Nothing' when the network has no text for it: what 'addrToText'
-- gives, encoded in UTF-8.
addressText :: Network -> Address -> Maybe ByteString
addressText network address = case formOf network address of
  Written form -> Just (L.toStrict (toLazyByteString (primBounded (formPrim False) form)))
  Other -> encodeUtf8 <$> addrToText network address

-- | The text of an address on a network as a string of JSON: between
-- quotes, and with nothing to escape, since every character of an
-- address is a letter, a digit or the colon of CashAddr.
--
-- An address without text on its network is a fault of the code, as in
-- haskoin-core: an 'error' with its words, which the server answers as
-- its own error.
addressJson :: Network -> Address -> Builder
addressJson network address = case formOf network address of
  Written form -> primBounded (formPrim True) form
  Other -> byteString (haskoinJson network address)

-- | The string of 'addressJson' as bytes of its own, to make once and copy
-- into each place that names the address. The bytes are written straight
-- into a string of the most that they take, which is then cut to their
-- length: no buffer of a 'Builder'.
addressJsonBytes :: Network -> Address -> ByteString
addressJsonBytes network address = case formOf network address of
  Written form -> BI.unsafeCreateUptoN (sizeBound prim) $ \start -> (`minusPtr` start) <$> runB prim form start
  Other -> haskoinJson network address
  where
    prim = formPrim True

-- | The text of haskoin-core between quotes, for an address that this
-- module does not write: an 'error' for an address without text on its
-- network.
haskoinJson :: Network -> Address -> ByteString
haskoinJson network address = "\"" <> encodeUtf8 (fromMaybe (error missing) (addrToText network address)) <> "\""
  where
    missing = "Address " <> show address <> " has no text form on network " <> network.name

-- | How an address is written: by this module, or by haskoin-core.
data Form = Written !Written | Other

-- | An address that this module writes.
data Written
  = -- | Base58 with a checksum: the version byte of the network, then
    -- the 20 bytes of the hash
    Base58 !Word8 !ShortByteString
  | -- | SegWit: the human-readable part, which is in lowercase, the
    -- version of the witness, and its program
    SegWit !ByteString !Word8 !ShortByteString

-- | How an address is written on a network, by the rules of
-- 'addrToText': CashAddr on a network that has it, else Base58 for the
-- hashes of a public key or of a script, else Bech32 when the network
-- has SegWit and the program has a length that its version allows.
formOf :: Network -> Address -> Form
formOf network address
  | isJust network.cashAddrPrefix = Other
  | otherwise = case address of
      PubKeyAddress h -> Written (Base58 network.addrPrefix h.get)
      ScriptAddress h -> Written (Base58 network.scriptPrefix h.get)
      WitnessPubKeyAddress h -> segWit 0 h.get
      WitnessScriptAddress h -> segWit 0 h.get
      WitnessAddress version program -> segWit version (SBS.toShort program)
      _ -> Other
  where
    segWit version program = case network.bech32Prefix of
      Just hrp
        | plainPart hrp,
          version <= 16,
          if version == 0 then SBS.length program `elem` [20, 32] else SBS.length program >= 2 && SBS.length program <= 40,
          -- haskoin-core refuses a text of more than 90 characters
          T.length hrp + 1 + (1 + groupsOf program) + 6 <= 90 ->
            Written (SegWit (encodeUtf8 hrp) version program)
      _ -> Other
    -- A part of characters 33 to 126 without capitals, which haskoin-core
    -- writes as it is: any other goes to haskoin-core
    plainPart hrp = not (T.null hrp) && T.all (\c -> c >= '!' && c <= '~' && not (c >= 'A' && c <= 'Z')) hrp

-- | The groups of five bits of bytes, the last one padded with zeros.
groupsOf :: ShortByteString -> Int
groupsOf bytes = (SBS.length bytes * 8 + 4) `div` 5

-- | Writes an address, between quotes or not. The bound holds the
-- longest text: 90 characters for Bech32, 35 for Base58.
formPrim :: Bool -> BoundedPrim Written
formPrim quoted = boundedPrim 92 $ \form start -> do
  let quote at = if quoted then pokeByteOff at 0 (34 :: Word8) >> pure (at `plusPtr` 1) else pure at
  begin <- quote start
  end <- case form of
    Base58 version hash -> pokeBase58 (base58Check version hash) begin
    SegWit hrp version program -> pokeSegWit hrp version program begin
  quote end

-- | The bytes of Base58 with a checksum: the version byte, the hash, and
-- the first 4 bytes of the double SHA-256 of both.
base58Check :: Word8 -> ShortByteString -> ByteString
base58Check version hash = payload <> B.take 4 (doubleSha256 payload)
  where
    payload = B.cons version (SBS.fromShort hash)

-- | Writes the Base58 of bytes, as Bitcoin writes it: a @1@ for each zero
-- byte at the start, then the digits of the number of the other bytes,
-- most significant first. Gives the place after the last character.
--
-- The number is kept in limbs of 58^5, least significant first: each
-- piece of 4 bytes, most significant first, multiplies the number by
-- 2^32 and adds itself, with one division of a machine word for each
-- limb. Each limb then gives 5 digits. Bitcoin Core keeps one digit for
-- each limb, and so divides five times as often.
pokeBase58 :: ByteString -> Ptr Word8 -> IO (Ptr Word8)
pokeBase58 bytes out = do
  ones 0
  -- A limb holds more than 29 bits, so 4 bytes make at most 1.1 limbs
  allocaBytes (8 * (2 + (size - zeros) `div` 3)) $ \limbs -> do
    count <- pieces limbs zeros (zeros + first) 0
    digits limbs count (out `plusPtr` zeros)
  where
    size = B.length bytes
    zeros = B.length (B.takeWhile (== 0) bytes)
    ones i = when (i < zeros) (pokeByteOff out i (49 :: Word8) >> ones (i + 1))
    -- The first piece takes the bytes that pieces of 4 leave over
    first = let left = (size - zeros) `mod` 4 in if left == 0 then 4 else left
    -- Adds the piece of the bytes from start to end, then those of 4
    -- bytes after it, to a number of so many limbs
    pieces :: Ptr Word64 -> Int -> Int -> Int -> IO Int
    pieces limbs start end count
      | start >= size = pure count
      | otherwise = addPiece limbs (8 * (end - start)) (bigEndian start end) 0 count >>= pieces limbs end (end + 4)
    bigEndian start end = go start 0
      where
        go i acc
          | i < end = go (i + 1) (acc `shiftL` 8 .|. fromIntegral (BU.unsafeIndex bytes i))
          | otherwise = acc
    -- The number times 2^shift plus a carry, from limb i on: gives the
    -- count of limbs
    addPiece :: Ptr Word64 -> Int -> Word64 -> Int -> Int -> IO Int
    addPiece limbs shift carry i count
      | i < count = do
          limb <- peekElemOff limbs i
          let (next, low) = (limb `shiftL` shift + carry) `quotRem` limbBase
          pokeElemOff limbs i low
          addPiece limbs shift next (i + 1) count
      | carry > 0 = do
          let (next, low) = carry `quotRem` limbBase
          pokeElemOff limbs i low
          addPiece limbs shift next (i + 1) count
      | otherwise = pure i
    -- The digits of the limbs, most significant first: those of the top
    -- limb without the zeros before them, then five for each other limb
    digits :: Ptr Word64 -> Int -> Ptr Word8 -> IO (Ptr Word8)
    digits limbs count at
      | count == 0 = pure at
      | otherwise = do
          top <- fromIntegral <$> peekElemOff limbs (count - 1)
          let width = length (takeWhile (<= top) [58, 3364, 195112, 11316496]) + 1
          pokeDigits width top at
          rest (count - 2) (at `plusPtr` width)
      where
        rest i place
          | i < 0 = pure place
          | otherwise = do
              limb <- peekElemOff limbs i
              pokeDigits 5 (fromIntegral limb) place
              rest (i - 1) (place `plusPtr` 5)

-- | 58^5, the base of the limbs of 'pokeBase58': under 2^30, so that a
-- limb times 2^32 plus a carry fits in 64 bits.
limbBase :: Word64
limbBase = 656356768

-- | Writes the last so many digits of Base58 of a number, most
-- significant first.
pokeDigits :: Int -> Word32 -> Ptr Word8 -> IO ()
pokeDigits width number at = go (width - 1) number
  where
    go i n
      | i < 0 = pure ()
      | otherwise = do
          let (q, r) = divMod58 n
          pokeByteOff at i (BU.unsafeIndex base58Alphabet (fromIntegral r))
          go (i - 1) q

-- | A number divided by 58, and its remainder, by a multiplication: for
-- any number of 32 bits, x div 58 is x times 2,369,637,129 shifted 37
-- bits right, as 2,369,637,129 is 2^37 divided by 58 and rounded up,
-- and 58 times it is above 2^37 by 10, under 2^5. A division
-- instruction costs several times as much, and GHC makes one for a
-- division by a constant.
divMod58 :: Word32 -> (Word32, Word32)
divMod58 x = (q, x - 58 * q)
  where
    q = fromIntegral ((fromIntegral x * 2369637129 :: Word64) `shiftR` 37)

-- | The characters of Base58, by value.
base58Alphabet :: ByteString
base58Alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

-- | Writes a SegWit address: the human-readable part, @1@, the version
-- and the program in groups of five bits, and the checksum of BIP 173,
-- or of BIP 350 for a version above 0. Gives the place after the last
-- character.
pokeSegWit :: ByteString -> Word8 -> ShortByteString -> Ptr Word8 -> IO (Ptr Word8)
pokeSegWit hrp version program out = do
  mapM_ (\i -> pokeByteOff out i (BU.unsafeIndex hrp i)) [0 .. B.length hrp - 1]
  pokeByteOff out (B.length hrp) (49 :: Word8)
  let first = out `plusPtr` (B.length hrp + 1)
      -- the checksum of the part: its high bits, a zero, its low bits
      start = B.foldl' (\c b -> step c (fromIntegral (b .&. 31))) (step (B.foldl' (\c b -> step c (fromIntegral (b `shiftR` 5))) 1 hrp) 0) hrp
  pokeByteOff first 0 (charOf (fromIntegral version))
  (checksum, end) <- groups (step start (fromIntegral version)) (first `plusPtr` 1) 0 0 0
  let final = foldl step checksum [0, 0, 0, 0, 0, 0] `xor` constant
  mapM_ (\i -> pokeByteOff end i (charOf ((final `shiftR` (5 * (5 - i))) .&. 31))) [0 .. 5]
  pure (end `plusPtr` 6)
  where
    constant = if version == 0 then 1 else 0x2bc830a3
    count = SBS.length program
    -- the groups of five bits of the program, each written and added to
    -- the checksum; the bits left over end the program, padded
    groups :: Word -> Ptr Word8 -> Int -> Word -> Int -> IO (Word, Ptr Word8)
    groups checksum at i acc bits
      | bits >= 5 = do
          let w = (acc `shiftR` (bits - 5)) .&. 31
          pokeByteOff at 0 (charOf w)
          groups (step checksum w) (at `plusPtr` 1) i acc (bits - 5)
      | i < count = groups checksum at (i + 1) ((acc `shiftL` 8 .|. fromIntegral (SBS.index program i)) .&. 0xfff) (bits + 8)
      | bits > 0 = do
          let w = (acc `shiftL` (5 - bits)) .&. 31
          pokeByteOff at 0 (charOf w)
          pure (step checksum w, at `plusPtr` 1)
      | otherwise = pure (checksum, at)

-- | The character of Bech32 of a group of five bits.
charOf :: Word -> Word8
charOf w = BU.unsafeIndex "qpzry9x8gf2tvdw0s3jn54khce6mua7l" (fromIntegral w)

-- | One step of the checksum of Bech32 (@bech32_polymod@ of BIP 173): the
-- checksum so far, and the next group of five bits.
step :: Word -> Word -> Word
step checksum value =
  shifted
    `xor` (0x3b6a57b2 .&. mask 0)
    `xor` (0x26508e6d .&. mask 1)
    `xor` (0x1ea119fa .&. mask 2)
    `xor` (0x3d4233dd .&. mask 3)
    `xor` (0x2a1462b3 .&. mask 4)
  where
    top = checksum `shiftR` 25
    shifted = ((checksum .&. 0x1ffffff) `shiftL` 5) `xor` value
    -- all ones when bit i of the top is set
    mask :: Int -> Word
    mask i = negate ((top `shiftR` i) .&. 1)
