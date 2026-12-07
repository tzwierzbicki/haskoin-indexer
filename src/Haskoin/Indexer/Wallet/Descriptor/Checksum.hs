-- |
-- Module      : Haskoin.Indexer.Wallet.Descriptor.Checksum
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The checksum of an output descriptor, as BIP 380 defines it.
--
-- == The problem
--
-- A descriptor may end in @#@ and eight characters: a checksum of the
-- text before the @#@. It catches a character changed by a copy or by
-- hand, which would make the indexer watch the addresses of another
-- account. An extended key has its own checksum, but the rest of a
-- descriptor has none: the fingerprint and the path of its origin, the
-- script function and the path after the key.
--
-- == The design
--
-- The code of BIP 380, line for line: each character becomes its place in
-- its group of 32 of the character set, and after every third character a
-- symbol of their three groups; the symbols go through the polynomial of
-- a BCH code, as in bech32; the eight characters of the checksum are the
-- result in groups of five bits. The text is short, so lists are fast
-- enough.
module Haskoin.Indexer.Wallet.Descriptor.Checksum
  ( checksum,
    checksumCharacters,
  )
where

import Data.Bits (shiftL, shiftR, testBit, xor, (.&.))
import Data.List (elemIndex)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Word (Word64)

-- | The checksum of the text of a descriptor without its @#@, or
-- 'Nothing' when the text holds a character that descriptors do not use
-- (BIP 380, @descsum_create@).
checksum :: Text -> Maybe Text
checksum body = do
  symbols <- symbolsOf (Text.unpack body)
  let value = polymod (symbols <> replicate 8 0) `xor` 1
  pure (Text.pack [checksumCharacters !! fromIntegral ((value `shiftR` (5 * (7 - i))) .&. 31) | i <- [0 .. 7 :: Int]])

-- | The characters that a checksum is written with: those of bech32.
checksumCharacters :: String
checksumCharacters = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"

-- | The characters that a descriptor may hold, in three groups of 32, in
-- the order that the checksum takes them (BIP 380, @INPUT_CHARSET@).
inputCharacters :: String
inputCharacters = "0123456789()[],'/*abcdefgh@:$%{}IJKLMNOPQRSTUVWXYZ&+-.;<=>?!^_|~ijklmnopqrstuvwxyzABCDEFGH`#\"\\ "

-- | The symbols of the characters: the place of each in its group, and
-- after every third character a symbol for the groups of the three, so
-- that a mistake in one character changes one symbol (BIP 380,
-- @descsum_expand@).
symbolsOf :: String -> Maybe [Word64]
symbolsOf characters = do
  values <- traverse (\c -> fromIntegral <$> elemIndex c inputCharacters) characters
  pure (interleaved [v .&. 31 | v <- values] [v `shiftR` 5 | v <- values])
  where
    interleaved (p1 : p2 : p3 : ps) (g1 : g2 : g3 : gs) = p1 : p2 : p3 : (g1 * 9 + g2 * 3 + g3) : interleaved ps gs
    interleaved [p1, p2] [g1, g2] = [p1, p2, g1 * 3 + g2]
    interleaved [p1] [g1] = [p1, g1]
    interleaved _ _ = []

-- | The polynomial of BIP 380 over the symbols (@descsum_polymod@).
polymod :: [Word64] -> Word64
polymod = foldl' step 1
  where
    generator = [0xf5dee51989, 0xa9fdca3312, 0x1bab10e32d, 0x3706b1677a, 0x644d626ffd]
    step chk value =
      let top = chk `shiftR` 35
          shifted = ((chk .&. 0x7ffffffff) `shiftL` 5) `xor` value
       in foldl' (\c (i, g) -> if testBit top i then c `xor` g else c) shifted (zip [0 ..] generator)
