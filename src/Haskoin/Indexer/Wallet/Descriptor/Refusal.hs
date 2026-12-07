{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Descriptor.Refusal
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Why the indexer refuses the accounts that the user gives, and the
-- message that says it.
--
-- == The problem
--
-- The user gives the accounts of the wallet as descriptors, as keys of
-- SLIP-132, or as the file of @hw exportwallet@
-- ("Haskoin.Indexer.Wallet.Input"). A mistake there must stop the
-- indexer with a message that says what to change: a descriptor that is
-- wrong and taken anyway would make the indexer watch addresses that are
-- not the wallet's, and refuse the questions of @hw@ for months. And the
-- message is written to a terminal or a log, which other people may
-- read: it must name no key and no address, since a key gives every
-- address of an account, and its whole history.
--
-- == The design
--
-- t'Refusal' is a reason, with only what the message needs: a count, a
-- name of a network or of a script function, a number of a chain, never a
-- key or a part of one but its first four characters, which say its kind
-- (@zpub@). 'refusalText' writes each message, all of them in this one
-- place, so that they read alike and a reviewer sees them together. The
-- reasons about the input as a whole, and the line that a reason is
-- about, are in t'InputRefusal'.
module Haskoin.Indexer.Wallet.Descriptor.Refusal
  ( Refusal (..),
    InputRefusal (..),
    refusalText,
    inputRefusalText,
  )
where

import Data.Text (Text)
import Data.Text qualified as Text
import Numeric (showOct)

-- | Why a line of the input gives no account.
data Refusal
  = -- | the text after @#@ is not 8 characters long: it has this many
    ChecksumLength !Int
  | -- | the checksum after @#@ is not the one of the text before it
    ChecksumWrong
  | -- | the descriptor has more than one @#@
    SeveralChecksums
  | -- | a character that the character set of BIP 380 does not hold
    ForeignCharacter
  | -- | a script function whose parenthesis does not close at the end
    UnclosedParenthesis
  | -- | a descriptor with @tr@ or @rawtr@
    Taproot
  | -- | a descriptor of several keys, or a key of SLIP-132 for multisig
    Multisig
  | -- | another script, by its functions from the outside in
    OtherScript ![Text]
  | -- | a script of segwit on this network of Bitcoin Cash
    SegwitOnCash !String
  | -- | a key of SLIP-132 inside a descriptor of another type: its first
    -- four characters, the type that it says, and the type of the
    -- descriptor
    TypesDisagree !Text !Text !Text
  | -- | an origin @[@ without its @]@
    OriginNotClosed
  | -- | a fingerprint that is not 8 hexadecimal digits
    BadFingerprint
  | -- | a step of the origin that is not a number below 2^31, with @h@ or
    -- @'@ when it is hardened
    BadOriginStep
  | -- | a descriptor with nothing where its key should be
    KeyMissing
  | -- | a key whose Base58 or whose checksum does not read
    KeyDamaged
  | -- | a key that reads, but is not an extended key: a single public key
    KeyNotExtended
  | -- | a private key, extended or not
    PrivateKey
  | -- | an extended key of version bytes that the indexer does not know
    UnknownVersion
  | -- | a key of mainnet ('True') or of the test networks ('False') on a
    -- network of the other kind, by its name
    KeyOfOtherNetwork !Bool !String
  | -- | an extended key whose public key or fields BIP 32 refuses
    KeyInvalid
  | -- | an extended key that has no key at this chain, @\/0@ or @\/1@,
    -- or whose addresses there would be deeper than BIP 32 allows
    ChainUnderivable !Int
  | -- | an xpub or a tpub alone, which says no type of address
    BareKey
  | -- | a step after the key that is hardened
    HardenedAfterKey
  | -- | a path after the key that is not one of the paths of an account
    NotAccountPath
  | -- | an account of which the input gives one chain only: this one
    OneChain !Int
  | -- | a line that starts with @{@ and is not a JSON object
    BrokenJson
  | -- | a JSON record with no field @type@
    RecordWithoutType
  | -- | a field of a JSON record that is not a text: its name
    FieldNotText !Text
  | -- | an @xpub@ record with no field @ref@
    RecordWithoutKey
  | -- | an @xpub@ record whose key says no type, and that has no origin
    RecordWithoutOrigin
  | -- | an origin of a record that is not a descriptor without its key
    BadRecordOrigin
  deriving (Eq, Show)

-- | Why the input as a whole gives no account.
data InputRefusal
  = -- | a line of the input, by its number from 1, and why
    OnLine !Int !Refusal
  | -- | an input with no account of the network of the index, by its name
    NoAccount !String
  | -- | an input larger than the indexer reads, of this many MiB
    TooLarge !Int
  | -- | an input that is not text in UTF-8
    NotUtf8
  | -- | a file that its group or other users can read, change or run,
    -- with its mode
    OpenToOthers !FilePath !Int
  | -- | a file that cannot be read, and the reason of the system
    CannotRead !FilePath !String
  deriving (Eq, Show)

-- | The message of a reason, for the user. It names no key and no
-- address.
refusalText :: Refusal -> Text
refusalText refusal = case refusal of
  ChecksumLength n -> "The checksum after # has " <> count n <> " characters, and a checksum has 8."
  ChecksumWrong -> "The checksum after # does not match the descriptor: a character of the descriptor or of its checksum is wrong."
  SeveralChecksums -> "The descriptor has more than one #."
  ForeignCharacter -> "The descriptor holds a character that no descriptor uses."
  UnclosedParenthesis -> "A parenthesis of the descriptor does not close at its end."
  Taproot -> "This version of the indexer does not follow taproot accounts (tr)."
  Multisig -> "This version of the indexer does not follow multisig accounts."
  OtherScript names -> "This version of the indexer follows the descriptors pkh(KEY), wpkh(KEY) and sh(wpkh(KEY)) only, and this one is " <> nested names <> "."
  SegwitOnCash network -> "Bitcoin Cash has no segwit: on " <> Text.pack network <> " the indexer follows pkh descriptors only."
  TypesDisagree prefix says inside -> "The key is a " <> prefix <> ", which says " <> says <> ", inside a descriptor " <> inside <> ": the two types disagree."
  OriginNotClosed -> "The origin of the key opens with [ and does not close with ]."
  BadFingerprint -> "The fingerprint at the start of the origin must be 8 hexadecimal digits."
  BadOriginStep -> "A step of the origin must be a number below 2147483648, followed by h or ' when it is hardened."
  KeyMissing -> "The descriptor has no key."
  KeyDamaged -> "The extended key does not read: one of its characters is wrong, missing or extra."
  KeyNotExtended -> "The key is not an extended public key, such as an xpub or a tpub: the indexer follows accounts, not single keys."
  PrivateKey -> "The line holds a private key. Give the extended public key of the account instead: the indexer never needs a private key."
  UnknownVersion -> "The extended key has version bytes that the indexer does not know: it reads xpub, ypub, zpub, tpub, upub and vpub."
  KeyOfOtherNetwork True network -> "The key is a key of mainnet (xpub, ypub or zpub), and the index is of the test network " <> Text.pack network <> "."
  KeyOfOtherNetwork False network -> "The key is a key of the test networks (tpub, upub or vpub), and the index is of " <> Text.pack network <> "."
  KeyInvalid -> "The extended key does not hold a valid public key."
  ChainUnderivable branch -> "The key cannot derive the addresses of its chain /" <> count branch <> ": BIP 32 gives no key at that step, or the key is too deep (depth 254 or more)."
  BareKey -> "An xpub or a tpub alone does not say the type of its addresses. Write it as a descriptor: pkh(KEY/<0;1>/*) for legacy addresses, wpkh(KEY/<0;1>/*) for native segwit, sh(wpkh(KEY/<0;1>/*)) for nested segwit."
  HardenedAfterKey -> "A step after the key is hardened (h or '): the indexer holds no private key, so it derives only steps that are not hardened."
  NotAccountPath -> "After its key, a descriptor must end in /<0;1>/* for both chains of an account, or in /0/* or /1/* for one chain."
  OneChain branch -> "This line gives the " <> chainName branch <> " of an account, and no line gives its " <> chainName (1 - branch) <> ": give both, or write /<0;1>/*."
  BrokenJson -> "The line starts with { but is not a JSON object."
  RecordWithoutType -> "The JSON record has no type."
  FieldNotText field -> "The field " <> field <> " of the JSON record is not a text."
  RecordWithoutKey -> "The xpub record has no key in its field ref."
  RecordWithoutOrigin -> "The xpub record has no origin, and its key does not say the type of its addresses."
  BadRecordOrigin -> "The origin of the xpub record is not a descriptor without its key, such as wpkh([d34db33f/84h/0h/0h])."
  where
    count = Text.pack . show
    chainName :: Int -> Text
    chainName 0 = "receiving chain (/0/*)"
    chainName _ = "change chain (/1/*)"
    nested names = Text.concat (map (<> "(") names) <> "..." <> Text.replicate (length names) ")"

-- | The message of a reason about the input, for the user. It names no
-- key and no address.
inputRefusalText :: InputRefusal -> Text
inputRefusalText refusal = case refusal of
  OnLine number reason -> "Line " <> Text.pack (show number) <> ": " <> refusalText reason
  NoAccount network -> "The input holds no account of " <> Text.pack network <> ", the network of the index."
  TooLarge mib -> "The input is larger than " <> Text.pack (show mib) <> " MiB: it is neither a file of descriptors nor an export of hw."
  NotUtf8 -> "The input is not text in UTF-8."
  OpenToOthers path mode ->
    Text.pack path <> " is open to other users (mode " <> Text.pack (showOct mode "") <> "), and it holds the keys of the wallet: they could read them, or change the accounts. Make it private with chmod 600, or give the descriptors on standard input."
  CannotRead path reason -> Text.pack path <> " cannot be read (" <> Text.pack reason <> ")."
