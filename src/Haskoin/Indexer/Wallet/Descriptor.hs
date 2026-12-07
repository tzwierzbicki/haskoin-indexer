{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Descriptor
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The descriptor of an account of the wallet: the type of its addresses,
-- its extended public key, the origin of that key, and its chains; read
-- from one line of text, and written back.
--
-- == The problem
--
-- In wallet mode the indexer follows the accounts of one wallet, and must
-- derive their addresses itself. An extended public key alone does not
-- say the type of its addresses: the same key gives addresses of the form
-- @1...@, @bc1q...@ or @3...@. An output descriptor (BIP 380 to 382, and
-- 389 for @\/\<0;1\>\/*@) says it, with the chains of the account and a
-- checksum; Bitcoin Core and @hw portfolios --verbose@ write them. Some
-- wallets write a key of SLIP-132 instead, whose version bytes say the
-- type: a @zpub@ for native segwit.
--
-- == The design
--
-- 'parseDescriptor' reads one line, for the network of the index, into a
-- t'Descriptor' or a t'Refusal'. It takes the forms that @hw@ needs and
-- no other, so that each form taken is tested:
--
-- * @pkh(KEY)@, @wpkh(KEY)@ and @sh(wpkh(KEY))@; on Bitcoin Cash, @pkh@
--   only, since it has no segwit;
-- * KEY is an optional origin @[fingerprint\/path]@, where @h@ and @'@
--   both mark a hardened step, then an extended public key, then
--   @\/\<0;1\>\/*@ for both chains, or @\/0\/*@ or @\/1\/*@ for one;
-- * a key of SLIP-132 alone, with or without an origin and a path:
--   @zpub@ and @vpub@ give @wpkh@, @ypub@ and @upub@ give @sh(wpkh)@.
--   Inside a descriptor, such a key must say the type of the descriptor.
--
-- A checksum after @#@ is optional, and checked when present. Every other
-- form is refused with its own reason: an @xpub@ or a @tpub@ alone, which
-- says no type; taproot and multisig, which this version does not follow;
-- a hardened step after the key, which needs a private key; a private
-- key; a key of mainnet on a test network, or the reverse. A wrong
-- descriptor must give refusals, never wrong answers.
--
-- A key of SLIP-132 is read as the @xpub@ or the @tpub@ of the same key,
-- and the key of haskoin-core holds no version bytes: a @zpub@ and the
-- @xpub@ of the same account give the same t'Descriptor'. The key of each
-- chain, one step below the key of
-- the account, is derived once here: a key that has no chain, as BIP 32
-- allows once in 2^127, or that is too deep to derive below it, is
-- refused at once, and "Haskoin.Indexer.Wallet.Derive" never meets one.
--
-- 'descriptorText' writes a descriptor as Bitcoin Core does, with @h@ and
-- a checksum. Nothing here shows a key: the 'Show' instances and
-- 'accountLabel' give the type and the origin only, which is all that the
-- log may name.
module Haskoin.Indexer.Wallet.Descriptor
  ( -- * Descriptors
    ScriptType (..),
    scriptName,
    Branch (..),
    branchIndex,
    Origin (..),
    originText,
    Chain (..),
    Descriptor (..),
    accountLabel,

    -- * Reading and writing
    parseDescriptor,
    descriptorText,
  )
where

import Control.Monad (unless, when)
import Data.ByteString qualified as BS
import Data.Char (isAsciiLower, isAsciiUpper, isDigit, isHexDigit)
import Data.Text (Text)
import Data.Serialize (encode)
import Data.Text qualified as Text
import Data.Word (Word32)
import Haskoin.Address.Base58 (decodeBase58Check)
import Haskoin.Crypto.Keys.Extended
  ( DerivPath,
    DerivPathI (..),
    Fingerprint,
    KeyIndex,
    XPubKey (..),
    fingerprintToText,
    pathToStr,
    textToFingerprint,
    tryDerivePubPath,
    xPubExport,
  )
import Haskoin.Indexer.Wallet.Descriptor.Checksum (checksum)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (Refusal (..))
import Haskoin.Network.Data (Network (..))
import Haskoin.Util (unmarshal)

-- | The type of the addresses of an account: the script that pays each
-- of its keys.
data ScriptType
  = -- | pay to the hash of a public key, @pkh@: addresses of the form
    -- @1...@, and the only type of Bitcoin Cash
    Pkh
  | -- | native segwit, @wpkh@: addresses of the form @bc1q...@
    Wpkh
  | -- | segwit nested in a script hash, @sh(wpkh)@: addresses of the
    -- form @3...@
    ShWpkh
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The name of a type as a descriptor writes it, for the user and the
-- log: @pkh@, @wpkh@ or @sh(wpkh)@.
scriptName :: ScriptType -> Text
scriptName script = case script of
  Pkh -> "pkh"
  Wpkh -> "wpkh"
  ShWpkh -> "sh(wpkh)"

-- | A chain of an account: the receiving addresses, at @\/0\/i@ below the
-- key of the account, or the change addresses, at @\/1\/i@.
data Branch = Receiving | Change
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The step of a chain below the key of its account: 0 or 1.
branchIndex :: Branch -> KeyIndex
branchIndex branch = case branch of
  Receiving -> 0
  Change -> 1

-- | Where the key of an account comes from: the fingerprint of the master
-- key of the seed, and the path from it, such as @[0d434833\/84h\/0h\/0h]@.
-- Only the log reads it: it changes no address, and nothing checks it.
data Origin = Origin
  { fingerprint :: !Fingerprint,
    path :: !DerivPath
  }
  deriving (Eq, Show)

-- | An origin as a descriptor writes it, with @h@ for a hardened step:
-- @[0d434833\/84h\/0h\/0h]@. It names no key, so the log may show it.
originText :: Origin -> Text
originText origin = "[" <> fingerprintToText origin.fingerprint <> Text.replace "'" "h" (Text.pack (pathToStr origin.path)) <> "]"

-- | One chain of an account: what derives its addresses.
data Chain = Chain
  { -- | the type of the account
    script :: !ScriptType,
    branch :: !Branch,
    -- | the key of the chain: the key of the account, one step down
    key :: !XPubKey
  }
  deriving (Eq)

-- | The type and the branch only: the key would give every address.
instance Show Chain where
  showsPrec d chain = showParen (d > 10) (showString ("Chain " <> Text.unpack (scriptName chain.script) <> " " <> show chain.branch))

-- | An account, as a descriptor gives it.
data Descriptor = Descriptor
  { script :: !ScriptType,
    -- | the origin of the key, when the descriptor gives one
    origin :: !(Maybe Origin),
    -- | the extended public key of the account, as written
    key :: !XPubKey,
    -- | the chains that the descriptor gives, receiving before change:
    -- one or both
    chains :: ![Chain]
  }
  deriving (Eq)

-- | The label of the account: the type and the origin only, since the
-- key would give every address.
instance Show Descriptor where
  showsPrec d descriptor = showParen (d > 10) (showString ("Descriptor " <> Text.unpack (accountLabel descriptor)))

-- | What the log and the messages may say of an account: its type and
-- its origin, such as @wpkh [0d434833\/84h\/0h\/0h]@, or its type alone
-- when it has no origin.
accountLabel :: Descriptor -> Text
accountLabel descriptor = scriptName descriptor.script <> maybe "" ((" " <>) . originText) descriptor.origin

-- | The descriptor of one line, for a network: a descriptor of one of the
-- three types, or a key of SLIP-132 alone. The line has no spaces around
-- it.
parseDescriptor :: Network -> Text -> Either Refusal Descriptor
parseDescriptor network line = do
  body <- withoutChecksum line
  (functions, expression) <- peeled body
  declared <- declaredType functions
  (origin, keyText, pathText) <- keyExpression expression
  -- the key before its path, so that a private key is said to be one
  (marked, key) <- readKey network keyText
  branches <- chainsOfPath (null functions) pathText
  script <- case (declared, marked) of
    (Nothing, Nothing) -> Left BareKey
    (Nothing, Just says) -> Right says
    (Just inside, Nothing) -> Right inside
    (Just inside, Just says)
      | says == inside -> Right inside
      | otherwise -> Left (TypesDisagree (Text.take 4 keyText) (scriptName says) (scriptName inside))
  unless (script == Pkh || network.segWit) (Left (SegwitOnCash network.name))
  chains <- traverse (chainOf script key) branches
  pure Descriptor {script, origin, key, chains}

-- | A descriptor as Bitcoin Core writes it, on the network of the index:
-- the key as an @xpub@ or a @tpub@, @h@ for a hardened step, and the
-- checksum.
descriptorText :: Network -> Descriptor -> Text
descriptorText network descriptor = maybe body (\sum' -> body <> "#" <> sum') (checksum body)
  where
    body = wrapped descriptor.script (maybe "" originText descriptor.origin <> xPubExport network descriptor.key <> pathOf (map (.branch) descriptor.chains))
    pathOf branches = case branches of
      [Receiving] -> "/0/*"
      [Change] -> "/1/*"
      _ -> "/<0;1>/*"
    wrapped script inner = case script of
      Pkh -> "pkh(" <> inner <> ")"
      Wpkh -> "wpkh(" <> inner <> ")"
      ShWpkh -> "sh(wpkh(" <> inner <> "))"

-- | The text before its @#@, with the checksum after it checked, when it
-- has one.
withoutChecksum :: Text -> Either Refusal Text
withoutChecksum text = case Text.splitOn "#" text of
  [body] -> Right body
  [body, given] -> do
    when (Text.length given /= 8) (Left (ChecksumLength (Text.length given)))
    case checksum body of
      Nothing -> Left ForeignCharacter
      Just computed
        | computed == given -> Right body
        | otherwise -> Left ChecksumWrong
  _ -> Left SeveralChecksums

-- | The script functions around the key expression, from the outside in,
-- and the key expression: @sh(wpkh(EXPR))@ gives @["sh", "wpkh"]@ and
-- @EXPR@. The functions stop at the first text that is not a name and an
-- opening parenthesis, so the arguments of @multi@ or @tr@ stay as they
-- are.
peeled :: Text -> Either Refusal ([Text], Text)
peeled = go []
  where
    go functions text = case Text.breakOn "(" text of
      (name, rest)
        | not (Text.null rest), isName name -> case Text.stripSuffix ")" (Text.drop 1 rest) of
            Just inner -> go (name : functions) inner
            Nothing -> Left UnclosedParenthesis
      _ -> Right (reverse functions, text)
    isName name = not (Text.null name) && Text.all (\c -> isAsciiLower c || isAsciiUpper c || isDigit c || c == '_') name

-- | The type that the script functions declare: none for a key alone.
declaredType :: [Text] -> Either Refusal (Maybe ScriptType)
declaredType functions
  | any (`elem` ["tr", "rawtr"]) functions = Left Taproot
  | any (`elem` ["multi", "sortedmulti", "multi_a", "sortedmulti_a"]) functions = Left Multisig
  | otherwise = case functions of
      [] -> Right Nothing
      ["pkh"] -> Right (Just Pkh)
      ["wpkh"] -> Right (Just Wpkh)
      ["sh", "wpkh"] -> Right (Just ShWpkh)
      _ -> Left (OtherScript functions)

-- | The origin, the key and the path after the key, of a key expression.
keyExpression :: Text -> Either Refusal (Maybe Origin, Text, Text)
keyExpression expression = case Text.stripPrefix "[" expression of
  Nothing -> Right (Nothing, keyText, pathText)
  Just inside -> case Text.breakOn "]" inside of
    (_, "") -> Left OriginNotClosed
    (originPart, rest) -> do
      origin <- parseOrigin originPart
      let (key, path) = Text.breakOn "/" (Text.drop 1 rest)
      Right (Just origin, key, path)
  where
    (keyText, pathText) = Text.breakOn "/" expression

-- | An origin without its brackets: 8 hexadecimal digits, then steps.
parseOrigin :: Text -> Either Refusal Origin
parseOrigin text = do
  let (fingerprintText, steps) = Text.breakOn "/" text
  unless (Text.length fingerprintText == 8 && Text.all isHexDigit fingerprintText) (Left BadFingerprint)
  fingerprint <- either (const (Left BadFingerprint)) Right (textToFingerprint (Text.toLower fingerprintText))
  path <- traverse step (drop 1 (Text.splitOn "/" steps))
  Right Origin {fingerprint, path = foldl (\p f -> f p) Deriv path}
  where
    step part = case Text.unsnoc part of
      Just (number, mark) | mark `elem` ['h', '\''] -> (\i p -> p :| i) <$> index number
      _ -> (\i p -> p :/ i) <$> index part
    -- a number below 2^31, of digits only, read without wrapping around
    index digits
      | not (Text.null digits),
        Text.all isDigit digits,
        Text.length digits <= 10,
        n <- read (Text.unpack digits) :: Integer,
        n < 0x80000000 =
          Right (fromInteger n)
      | otherwise = Left BadOriginStep

-- | The chains that the path after the key gives. A key alone may have no
-- path: it stands for both chains, as a wallet that writes a @zpub@ means.
chainsOfPath :: Bool -> Text -> Either Refusal [Branch]
chainsOfPath alone path = case path of
  "/<0;1>/*" -> Right [Receiving, Change]
  "/0/*" -> Right [Receiving]
  "/1/*" -> Right [Change]
  ""
    | alone -> Right [Receiving, Change]
  _
    | any hardened (Text.splitOn "/" path) -> Left HardenedAfterKey
    | otherwise -> Left NotAccountPath
  where
    hardened step = Text.takeEnd 1 step `elem` ["h", "H", "'"]

-- | The chain of a branch of an account. Its key is derived here, and
-- refused when BIP 32 gives no key at that step, or when the addresses
-- below it would be past the depth of 255 that BIP 32 allows.
chainOf :: ScriptType -> XPubKey -> Branch -> Either Refusal Chain
chainOf script account branch = case tryDerivePubPath (Deriv :/ branchIndex branch) account of
  Right key | key.depth < 255 -> Right Chain {script, branch, key}
  _ -> Left (ChainUnderivable (fromIntegral (branchIndex branch)))

-- | The extended public key of a text, with the type that its version
-- bytes say, if they say one. It must be a key of the side of the
-- network, mainnet or the test networks, and BIP 32 must accept it.
readKey :: Network -> Text -> Either Refusal (Maybe ScriptType, XPubKey)
readKey network text
  | Text.null text = Left KeyMissing
  | otherwise = case decoded of
      Nothing
        | Text.all isHexDigit text -> Left KeyNotExtended
        | otherwise -> Left KeyDamaged
      Just bytes
        | BS.length bytes /= 78 -> Left (if isWif bytes then PrivateKey else KeyNotExtended)
        | otherwise -> case lookup (word32 (BS.take 4 bytes)) versions of
            Nothing -> Left UnknownVersion
            Just PrivateVersion -> Left PrivateKey
            Just MultisigVersion -> Left Multisig
            Just (PublicVersion side says)
              | side /= network.xPubPrefix -> Left (KeyOfOtherNetwork (side == mainnetSide) network.name)
              | otherwise -> case unmarshal network (encode side <> BS.drop 4 bytes) of
                  Left _ -> Left KeyInvalid
                  Right key -> Right (says, key)
  where
    -- a text longer than the 112 digits of the 82 bytes of a key is not
    -- decoded, whose time grows with the square of its length
    decoded
      | Text.length text > 112 = Nothing
      | otherwise = decodeBase58Check text
    -- a private key in the format WIF: a version byte of mainnet or of
    -- the test networks, 32 bytes, and 1 for a compressed public key
    isWif bytes = BS.length bytes `elem` [33, 34] && BS.head bytes `elem` [0x80, 0xef]
    word32 = BS.foldl' (\w b -> w * 256 + fromIntegral b) 0

-- | What the version bytes of an extended key say.
data Version
  = -- | a public key of the side whose BIP 32 version this is, and the
    -- type that its version says, if it says one
    PublicVersion !Word32 !(Maybe ScriptType)
  | -- | a private key, of any kind
    PrivateVersion
  | -- | a public key of a multisig account
    MultisigVersion

-- | The BIP 32 version of the public keys of mainnet: @xpub@.
mainnetSide :: Word32
mainnetSide = 0x0488b21e

-- | The BIP 32 version of the public keys of the test networks: @tpub@.
testSide :: Word32
testSide = 0x043587cf

-- | The version bytes of BIP 32 and of SLIP-132 for Bitcoin, from the
-- table of SLIP-132. The networks of Bitcoin Cash use the same ones.
versions :: [(Word32, Version)]
versions =
  [ (0x0488b21e, PublicVersion mainnetSide Nothing), -- xpub
    (0x049d7cb2, PublicVersion mainnetSide (Just ShWpkh)), -- ypub
    (0x04b24746, PublicVersion mainnetSide (Just Wpkh)), -- zpub
    (0x043587cf, PublicVersion testSide Nothing), -- tpub
    (0x044a5262, PublicVersion testSide (Just ShWpkh)), -- upub
    (0x045f1cf6, PublicVersion testSide (Just Wpkh)), -- vpub
    (0x0295b43f, MultisigVersion), -- Ypub
    (0x02aa7ed3, MultisigVersion), -- Zpub
    (0x024289ef, MultisigVersion), -- Upub
    (0x02575483, MultisigVersion) -- Vpub
  ]
    <> [ (version, PrivateVersion)
       | version <- [0x0488ade4, 0x049d7878, 0x04b2430c, 0x0295b005, 0x02aa7a99, 0x04358394, 0x044a4e28, 0x045f18bc, 0x024285b5, 0x02575048]
       ]
