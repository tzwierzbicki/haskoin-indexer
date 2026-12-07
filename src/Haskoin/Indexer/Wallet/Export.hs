{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Export
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The accounts of a record of the file that @hw exportwallet@ writes.
--
-- == The problem
--
-- @hw exportwallet@ writes a wallet as JSON lines of BIP 329, one record
-- a line. Among the labels of addresses, it writes an @xpub@ record for
-- each account of every portfolio, on each of its networks, used or not:
-- one command gives every account of the wallet, which is the defence
-- against an account added later with a past. Its record names
-- the account by its key in @ref@, by its origin without the key in
-- @origin@, such as @pkh([0d434833\/44'\/0'\/0'])@, which says the type,
-- and by the network of @hw@ in @network@, a field that @hw@ adds to BIP
-- 329. One key of the test networks serves six of them.
--
-- == The design
--
-- 'recordDescriptor' reads one line and gives the descriptor of its
-- record when the indexer takes it, and nothing when it leaves it: a
-- record of another type, or of another network. Only the fields @type@,
-- @ref@, @origin@ and @network@ are read; every other field of the record
-- is left alone, and the indexer keeps nothing of the file but the
-- descriptors. The descriptor is the origin with the key and
-- @\/\<0;1\>\/*@ put before its first @)@, read as any line of
-- descriptors is ("Haskoin.Indexer.Wallet.Descriptor"), so that its
-- refusals are the same. A record with no origin is its key alone, which
-- a key of SLIP-132 can be.
--
-- A record with no @network@, as another wallet writes it, is taken when
-- its key and its type can be of the network of the index: a key of the
-- right side, mainnet or the test networks, and no segwit on Bitcoin Cash.
-- The test networks share their keys, so such a record is taken on each
-- of them. A record of the network of the index that cannot be read is
-- refused, not left: an account of the wallet left out would be the worst
-- case of wallet mode.
module Haskoin.Indexer.Wallet.Export
  ( recordDescriptor,
  )
where

import Data.Aeson qualified as Json
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Text (Text)
import Data.Text qualified as Text
import Haskoin.Indexer.Wallet.Descriptor (Descriptor, parseDescriptor)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (Refusal (..))
import Haskoin.Network.Data (Network (..))

-- | The descriptor of a JSON line, for a network: 'Nothing' for a record
-- that the indexer leaves, the descriptor of an @xpub@ record that it
-- takes, or why the line is refused.
recordDescriptor :: Network -> Text -> Either Refusal (Maybe Descriptor)
recordDescriptor network line = do
  record <- maybe (Left BrokenJson) Right (Json.decodeStrictText line)
  kind <- field record "type" >>= maybe (Left RecordWithoutType) Right
  recordNetwork <- field record "network"
  if kind /= "xpub" || maybe False (/= Text.pack network.name) recordNetwork
    then Right Nothing
    else do
      key <- field record "ref" >>= maybe (Left RecordWithoutKey) Right
      origin <- field record "origin"
      text <- maybe (Right key) (withKey key) origin
      case parseDescriptor network text of
        Right descriptor -> Right (Just descriptor)
        Left refusal
          | Nothing <- recordNetwork, notOfNetwork refusal -> Right Nothing
          | Nothing <- origin, refusal == BareKey -> Left RecordWithoutOrigin
          | otherwise -> Left refusal
  where
    notOfNetwork refusal = case refusal of
      KeyOfOtherNetwork {} -> True
      SegwitOnCash {} -> True
      _ -> False

-- | A field of text of a record, or 'Nothing' when the record has none.
field :: Json.Object -> Text -> Either Refusal (Maybe Text)
field record name = case KeyMap.lookup (Key.fromText name) record of
  Nothing -> Right Nothing
  Just Json.Null -> Right Nothing
  Just (Json.String text) -> Right (Just text)
  Just _ -> Left (FieldNotText name)

-- | The descriptor of an origin and a key: the key and @\/\<0;1\>\/*@ put
-- before the first @)@ of the origin, as in @pkh([0d434833\/44'\/0'\/0']KEY\/\<0;1\>\/*)@.
withKey :: Text -> Text -> Either Refusal Text
withKey key origin = case Text.breakOn ")" origin of
  (_, "") -> Left BadRecordOrigin
  (before, after) -> Right (before <> key <> "/<0;1>/*" <> after)
