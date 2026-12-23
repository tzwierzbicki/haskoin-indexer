{-# LANGUAGE OverloadedStrings #-}

-- | JSON as the Python trial read it: the keys of each object in the
-- order of the body, and written back as Python's @json.dumps@ writes.
--
-- The report of a difference says where two bodies first differ, and "the
-- keys differ" when two objects hold the same keys in another order; so
-- the trial keeps the order ('Json'), and compares values without it
-- ('sameJson', as Python compares two @dict@s).
module Trial.Json
  ( Json (..),
    decodeJson,
    sameJson,
    dumps,
    dumpsCompact,
    dumpsIndented,
    textRepr,
    bytesRepr,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.Bytewise.Json qualified as Json (decodeStrict)
import Data.Char (isDigit, ord)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Numeric (showEFloat, showFFloat, showHex)
import Text.Read (readMaybe)

-- | A JSON value whose objects keep the order of their keys. A number
-- written with a point or an exponent is a 'JFloat', as Python reads it.
data Json
  = JObject [(Text, Json)]
  | JArray [Json]
  | JString Text
  | JInt Integer
  | JFloat Double
  | JBool Bool
  | JNull
  deriving (Show)

-- | The JSON of a body, or 'Nothing' when it is none.
decodeJson :: ByteString -> Maybe Json
decodeJson bytes = case parsed (skipped bytes) of
  Just (json, rest) | C.null (skipped rest) -> Just json
  _ -> Nothing

-- | The bytes after the white space of JSON.
skipped :: ByteString -> ByteString
skipped = C.dropWhile (`elem` [' ', '\t', '\n', '\r'])

-- | A value, and the bytes after it.
parsed :: ByteString -> Maybe (Json, ByteString)
parsed bytes = case C.uncons bytes of
  Just ('{', rest)
    | Just ('}', after) <- C.uncons (skipped rest) -> Just (JObject [], after)
    | otherwise -> fields [] (skipped rest)
  Just ('[', rest)
    | Just (']', after) <- C.uncons (skipped rest) -> Just (JArray [], after)
    | otherwise -> items [] (skipped rest)
  Just ('"', _) -> (\(text, rest) -> (JString text, rest)) <$> textAt bytes
  Just ('t', _) -> (JBool True,) <$> C.stripPrefix "true" bytes
  Just ('f', _) -> (JBool False,) <$> C.stripPrefix "false" bytes
  Just ('n', _) -> (JNull,) <$> C.stripPrefix "null" bytes
  _ -> numberAt bytes
  where
    items seen from = do
      (item, rest) <- parsed from
      C.uncons (skipped rest) >>= \case
        (',', more) -> items (item : seen) (skipped more)
        (']', after) -> Just (JArray (reverse (item : seen)), after)
        _ -> Nothing
    fields seen from = do
      (key, colon) <- textAt from
      (item, rest) <- parsed . skipped =<< C.stripPrefix ":" (skipped colon)
      C.uncons (skipped rest) >>= \case
        (',', more) -> fields ((key, item) : seen) (skipped more)
        ('}', after) -> Just (JObject (reverse ((key, item) : seen)), after)
        _ -> Nothing

-- | A string of JSON, and the bytes after it: its end is the first quote
-- that no backslash escapes, and the decoder of bytewise reads it.
textAt :: ByteString -> Maybe (Text, ByteString)
textAt bytes = do
  inside <- C.stripPrefix "\"" bytes
  size <- end 0 inside
  let (whole, rest) = C.splitAt (size + 2) bytes
  (,rest) <$> Json.decodeStrict whole
  where
    end before from = case C.break (\c -> c == '"' || c == '\\') from of
      (plain, rest) -> case C.uncons rest of
        Just ('"', _) -> Just (before + C.length plain)
        Just _ | C.length rest > 1 -> end (before + C.length plain + 2) (C.drop 2 rest)
        _ -> Nothing

-- | A number, and the bytes after it.
numberAt :: ByteString -> Maybe (Json, ByteString)
numberAt bytes = (,rest) <$> (if C.all isDigit digits then JInt . signed <$> readMaybe shown else JFloat . signed <$> readMaybe shown)
  where
    (whole, rest) = C.span (\c -> isDigit c || c `elem` ("+-.eE" :: String)) bytes
    (negative, digits) = maybe (False, whole) (True,) (C.stripPrefix "-" whole)
    shown = C.unpack digits
    signed :: (Num a) => a -> a
    signed = if negative then negate else id

-- | Whether two values are equal as Python's @==@ finds them: whatever the
-- order of the keys, and 1 equal to 1.0.
sameJson :: Json -> Json -> Bool
sameJson a b = case (a, b) of
  (JObject x, JObject y) -> let (m, n) = (fieldsOf x, fieldsOf y) in Map.keys m == Map.keys n && and (zipWith sameJson (Map.elems m) (Map.elems n))
  (JArray x, JArray y) -> length x == length y && and (zipWith sameJson x y)
  (JString x, JString y) -> x == y
  (JInt x, JInt y) -> x == y
  (JInt x, JFloat y) -> fromInteger x == y
  (JFloat x, JInt y) -> x == fromInteger y
  (JFloat x, JFloat y) -> x == y
  (JBool x, JBool y) -> x == y
  (JNull, JNull) -> True
  _ -> False
  where
    fieldsOf :: [(Text, Json)] -> Map Text Json
    fieldsOf = Map.fromList

-- | The text that Python's @json.dumps@ writes for a value: @", "@ and
-- @": "@ between the parts, every character past ASCII escaped.
dumps :: Json -> Text
dumps = dumpsWith ", " ": "

-- | The text of @json.dumps@ with the separators @","@ and @":"@: the
-- bytes of a body of the indexer.
dumpsCompact :: Json -> Text
dumpsCompact = dumpsWith "," ":"

-- | The text that Python's @json.dumps(value, indent=1)@ writes: each
-- item of a list or an object on a line of its own, one space deeper than
-- its parent; an empty list or object on one line. The JSON files of the
-- test data of Bitcoin Cash have this form ("Trial.Cash.TestData").
dumpsIndented :: Json -> Text
dumpsIndented = go 0
  where
    go level = \case
      JObject pairs | not (null pairs) -> nested level "{" "}" [quoted k <> ": " <> go (level + 1) v | (k, v) <- pairs]
      JArray items | not (null items) -> nested level "[" "]" (map (go (level + 1)) items)
      other -> dumps other
    nested level open close parts =
      open <> "\n" <> T.intercalate ",\n" (map (indent (level + 1) <>) parts) <> "\n" <> indent level <> close
    indent n = T.replicate n " "

-- | The text of @json.dumps@ with these separators between items and
-- after a key.
dumpsWith :: Text -> Text -> Json -> Text
dumpsWith comma colon = go
  where
    go = \case
      JObject pairs -> "{" <> T.intercalate comma [quoted k <> colon <> go v | (k, v) <- pairs] <> "}"
      JArray items -> "[" <> T.intercalate comma (map go items) <> "]"
      JString text -> quoted text
      JInt n -> T.pack (show n)
      JFloat x -> T.pack (pythonFloat x)
      JBool b -> if b then "true" else "false"
      JNull -> "null"

-- | A text as Python's @repr@ writes it: in single quotes, or in double
-- quotes when it holds a single quote and no double one.
textRepr :: Text -> Text
textRepr t = pythonQuoted (T.any (== '\'') t && not (T.any (== '"') t)) (map ord (T.unpack t)) False

-- | Bytes as Python's @repr@ writes them: @b'...'@.
bytesRepr :: ByteString -> Text
bytesRepr b = "b" <> pythonQuoted (C.elem '\'' b && not (C.elem '"' b)) (map ord (C.unpack b)) True

-- | Characters, or bytes, between the quotes of Python's @repr@.
pythonQuoted :: Bool -> [Int] -> Bool -> Text
pythonQuoted double codes bytes = T.pack ([quote] <> concatMap escape codes <> [quote])
  where
    quote = if double then '"' else '\''
    escape c
      | c == ord quote || c == ord '\\' = ['\\', toEnum c]
      | c == 9 = "\\t"
      | c == 10 = "\\n"
      | c == 13 = "\\r"
      | c < 0x20 || c == 0x7f || (bytes && c > 0x7f) = "\\x" <> pad 2 (showHex c "")
      | otherwise = [toEnum c]
    pad n digits = replicate (n - length digits) '0' <> digits

-- | A string of JSON as Python writes it, with @ensure_ascii@.
quoted :: Text -> Text
quoted text = "\"" <> T.concatMap escape text <> "\""
  where
    escape c = case c of
      '"' -> "\\\""
      '\\' -> "\\\\"
      '\n' -> "\\n"
      '\r' -> "\\r"
      '\t' -> "\\t"
      '\b' -> "\\b"
      '\f' -> "\\f"
      _
        | ord c < 0x20 || (ord c > 0x7f && ord c < 0x10000) -> unicode (ord c)
        | ord c >= 0x10000 -> let n = ord c - 0x10000 in unicode (0xd800 + n `div` 0x400) <> unicode (0xdc00 + n `mod` 0x400)
        | otherwise -> T.singleton c
    unicode n = "\\u" <> T.justifyRight 4 '0' (T.pack (showHex n ""))

-- | A float as Python's @repr@ writes it: positional between 1e-4 and
-- 1e16, else with an exponent of two digits at least (@1e-05@).
pythonFloat :: Double -> String
pythonFloat x
  | isInfinite x || isNaN x = show x
  | x /= 0 && (abs x < 1e-4 || abs x >= 1e16) = exponentForm (showEFloat Nothing x "")
  | otherwise = showFFloat Nothing x ""
  where
    exponentForm shown =
      let (mantissa, rest) = break (== 'e') shown
          digits = if ".0" `isSuffix` mantissa then take (length mantissa - 2) mantissa else mantissa
          power = drop 1 rest
          (sign, number) = case power of
            '-' : n -> ("-", n)
            n -> ("+", n)
       in digits <> "e" <> sign <> (if length number < 2 then '0' : number else number)
    isSuffix suffix whole = drop (length whole - length suffix) whole == suffix
