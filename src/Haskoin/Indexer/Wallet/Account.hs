{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Account
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- When two descriptors are the same account, and the accounts of a list
-- of descriptors.
--
-- == The problem
--
-- The user may give one account in several forms: a @zpub@ and the
-- @wpkh(xpub...)@ of the same key, @h@ for @'@ in the origin, two lines
-- @\/0\/*@ and @\/1\/*@ for one @\/\<0;1\>\/*@, or the same file twice.
-- The indexer must follow each account once, and must know when a
-- descriptor added later is an account that it already follows: then the
-- keys that it watches keep their state, and the account is not checked
-- again. So descriptors are
-- compared by the addresses that they derive, never by their text. And
-- two accounts that are not the same must never compare equal, or the
-- second would not be watched.
--
-- == The design
--
-- An account is the same account when it has the same t'AccountId': the
-- type of its addresses, and the public key and the chain code of its
-- extended key. These are exactly what derives its addresses
-- ("Haskoin.Indexer.Wallet.Derive"): the keys of its chains, and the
-- scripts of their keys. So two descriptors with the same identity
-- derive the same addresses, whatever their text. What the text of an
-- extended key holds besides is left out: its version bytes (a @zpub@ or
-- an @xpub@), its depth, the fingerprint of its parent and its index
-- change no address, and a file may write them as it likes. The origin
-- is left out too: it is a note for the log, which nothing checks. The
-- same key reached through another origin is the same account.
--
-- Two descriptors with different identities are different accounts. With
-- another type, the same key pays other scripts: @pkh@ and @wpkh@ of one
-- key share no address, so they are two accounts to follow. With another
-- public key or chain code, the keys below are other keys, as BIP 32
-- makes them.
--
-- t'ChainId' is the same for one chain: the type and the key of the
-- chain. A chain is the same chain exactly when it is the same branch of
-- the same account, since its key is its account's key one step down.
--
-- 'accounts' merges the descriptors of one input into its accounts, in
-- the order where each comes first. The merged account has the chains of
-- all its forms, the key as its first form writes it, and the first
-- origin given. An account of which the input gives one chain only is
-- refused: a wallet uses both, and a change chain added later, once it
-- has a past in blocks that the node has deleted, costs a new first sync.
--
-- 'chainLabel' names a chain in the files of a wallet index by the same
-- identity, through a hash: a start whose descriptors derive other keys
-- than the files hold is refused, whatever their text, and the files name
-- no key.
module Haskoin.Indexer.Wallet.Account
  ( AccountId,
    accountId,
    ChainId,
    chainId,
    chainLabel,
    accounts,
  )
where

import Data.ByteString qualified as BS
import Data.ByteString.Short (ShortByteString, fromShort, toShort)
import Data.List (nubBy, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Serialize (encode)
import Data.Text (Text)
import Data.Text qualified as Text
import Haskoin.Crypto.Hash (sha256)
import Haskoin.Crypto.Keys.Common (wrapPubKey)
import Haskoin.Crypto.Keys.Extended (XPubKey (..))
import Haskoin.Indexer.Wallet.Descriptor (Chain (..), Descriptor (..), ScriptType, branchIndex, scriptName)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (InputRefusal (..), Refusal (..))
import Haskoin.Util (encodeHex, encodeSerial)

-- | What makes an account the same account: the type of its addresses,
-- and the public key and the chain code of its extended key.
data AccountId = AccountId !ScriptType !ShortByteString
  deriving (Eq, Ord)

-- | The type only: the key would give every address.
instance Show AccountId where
  showsPrec d (AccountId script _) = showParen (d > 10) (showString ("AccountId " <> Text.unpack (scriptName script)))

-- | The identity of the account of a descriptor.
accountId :: Descriptor -> AccountId
accountId descriptor = AccountId descriptor.script (keyMaterial descriptor.key)

-- | What makes a chain the same chain: the type of its addresses, and
-- the public key and the chain code of its key.
data ChainId = ChainId !ScriptType !ShortByteString
  deriving (Eq, Ord)

-- | The type only: the key would give every address.
instance Show ChainId where
  showsPrec d (ChainId script _) = showParen (d > 10) (showString ("ChainId " <> Text.unpack (scriptName script)))

-- | The identity of a chain.
chainId :: Chain -> ChainId
chainId chain = ChainId chain.script (keyMaterial chain.key)

-- | The name of a chain in the files of a wallet index: the name of its
-- type, its branch, and the first 8 bytes of the SHA-256 of what derives
-- it, its public key and chain code, in hex, such as
-- @wpkh-0-1f2e3d4c5b6a7988@. Two chains have the same name exactly when
-- they are the same chain ('chainId'), but once in 2^64 for chains that
-- differ; the name gives no key, nor any address.
chainLabel :: Chain -> Text
chainLabel chain =
  scriptName chain.script <> Text.pack ("-" <> show (branchIndex chain.branch) <> "-") <> encodeHex (BS.take 8 (encode (sha256 (fromShort (keyMaterial chain.key)))))

-- | The 65 bytes of an extended key that derive its children: its public
-- key, compressed, and its chain code.
keyMaterial :: XPubKey -> ShortByteString
keyMaterial key = toShort (encodeSerial (wrapPubKey True key.key) <> encode key.chain)

-- | The accounts of the descriptors of an input, each with the number of
-- its line, merged by identity, in the order where each comes first; or
-- the line of each account that has one chain only.
accounts :: [(Int, Descriptor)] -> Either [InputRefusal] [Descriptor]
accounts numbered
  | null lone = Right (map snd merged)
  | otherwise = Left lone
  where
    merged = [(line, mergeForms first (map snd forms)) | forms@((line, first) : _) <- groupedInOrder numbered]
    lone = [OnLine line (OneChain (fromIntegral (branchIndex chain.branch))) | (line, Descriptor {chains = [chain]}) <- merged]

-- | The descriptors of one account: its forms, with their lines, in the
-- order of the input.
groupedInOrder :: [(Int, Descriptor)] -> [[(Int, Descriptor)]]
groupedInOrder numbered = map snd (sortOn fst (Map.elems groups))
  where
    groups = Map.fromListWith (\new old -> (fst old, snd old <> snd new)) [(accountId d, (line, [(line, d)])) | (line, d) <- numbered]

-- | One account from its first form and all its forms: the key of the
-- first, the first origin given, and every chain of every form, receiving
-- before change.
mergeForms :: Descriptor -> [Descriptor] -> Descriptor
mergeForms first forms =
  Descriptor
    { script = first.script,
      origin = listToMaybe (mapMaybe (.origin) forms),
      key = first.key,
      chains = nubBy (\a b -> a.branch == b.branch) (sortOn (.branch) (concatMap (.chains) forms))
    }
