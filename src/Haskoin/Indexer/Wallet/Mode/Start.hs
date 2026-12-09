{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Mode.Start
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Which mode a start runs in, the whole index or wallet mode, or why the
-- start is refused.
--
-- == The problem
--
-- One folder for each network holds either index: the whole index, which
-- a start builds when nothing is said, as before wallet mode, or a wallet
-- index, which a first start asks for with an option, and whose folder
-- then says so in its mode file ("Haskoin.Indexer.Wallet.Mode.File"). A
-- start must never build a whole index in a folder of wallet mode, nor a
-- wallet index over a whole index, and must find out before it starts a
-- node: the node of the whole index keeps every block, and a node of
-- wallet mode deletes them.
--
-- == The design
--
-- 'startOf' decides from what the folder holds, its t'Holds', and what
-- the start asks, its t'Asked', and is pure. The program reads the folder, which
-- costs a look for two files, calls it right after it has locked the
-- folder ("Haskoin.Indexer.FolderLock"), and acts:
--
-- * A folder with both a manifest and a mode file is refused: the
--   indexer deletes neither, the user chooses.
-- * A mode file that this version cannot read is refused with its
--   reason, never taken for no file, and so is one with a field that
--   this version does not act on: a newer version made it.
-- * A wallet index runs in wallet mode, with the network, the width and
--   the generation of its mode file. A start with another network,
--   another width, or an option that only the whole index takes
--   (@--build-memory@, @--build-cores@, @--temp@) is refused.
-- * A whole index refuses wallet mode: it needs a folder of its own.
-- * A folder with neither runs the mode that the start asks: the whole
--   index when nothing is said. The options of wallet mode alone,
--   without @--wallet@, ask for nothing there, and are refused: an
--   index remembers its mode from its first start, which must say it.
--   The first start of wallet mode needs the accounts (@--descriptors@),
--   and refuses a new first sync, which is for an index that has had
--   its first one.
-- * Wallet mode listens on 127.0.0.1 only: its answers are those of one
--   wallet, and no other machine may ask them. Another @--host@ is
--   refused, at every start.
--
-- The width of a fingerprint is given at the first start only, and
-- holds for the life of the index: a wider one needs every block again.
-- The first start of wallet mode also tests that the filesystem of the
-- folder makes hard links ("Haskoin.Indexer.Wallet.Mode.Folder"), which a
-- new first sync needs, and its refusal is 'NoHardLinks'.
module Haskoin.Indexer.Wallet.Mode.Start
  ( Holds (..),
    Asked (..),
    askedOf,
    Start (..),
    startOf,
    Refusal (..),
    describeRefusal,
    walletHost,
  )
where

import Data.List (intercalate)
import Data.Maybe (fromMaybe, isJust)
import Haskoin.Indexer.Options (Options (..), newSyncInPlaceOption)
import Haskoin.Indexer.Wallet.Mode.File (ModeFile (..), ModeFileError (..), Width, defaultWidth, describeModeFileError, notActedOn, widthBits)
import Haskoin.Network.Data (Network (..))

-- | What the folder of the index holds, for a start.
data Holds = Holds
  { -- | whether it has the manifest of a whole index
    manifest :: !Bool,
    -- | its mode file, if any, read or refused
    modeFile :: !(Maybe (Either ModeFileError ModeFile))
  }
  deriving (Eq, Show)

-- | What a start asks.
data Asked = Asked
  { -- | whether it asks for wallet mode, with @--wallet@
    wallet :: !Bool,
    -- | the width of a fingerprint that it gives, if any
    width :: !(Maybe Width),
    network :: !Network,
    -- | the options given that only the whole index takes
    wholeOnly :: ![String],
    -- | the options given that only wallet mode takes, but @--wallet@
    walletOnly :: ![String],
    -- | whether it gives the accounts of wallet mode
    accounts :: !Bool,
    -- | whether it asks for a new first sync in place
    newSync :: !Bool,
    -- | the address that the server listens on
    host :: !String
  }
  deriving (Eq, Show)

-- | What the command line asks.
askedOf :: Options -> Asked
askedOf options =
  Asked
    { wallet = options.wallet,
      width = options.fingerprintBits,
      network = options.network,
      wholeOnly =
        [name | (name, True) <- [("--build-memory", isJust options.buildMemory), ("--build-cores", isJust options.buildCores), ("--temp", isJust options.temporary)]],
      walletOnly =
        [name | (name, True) <- [("--descriptors", isJust options.descriptors), ("--fingerprint-bits", isJust options.fingerprintBits), ("--yes", options.yes), (newSyncInPlaceOption, options.newSyncInPlace)]],
      accounts = isJust options.descriptors,
      newSync = options.newSyncInPlace,
      host = options.host
    }

-- | The only address that wallet mode listens on: this machine, in IPv4.
walletHost :: String
walletHost = "127.0.0.1"

-- | What a start does.
data Start
  = -- | builds the whole index if it is not there, and serves it
    WholeIndex
  | -- | the first start of wallet mode, with this width
    FirstWalletStart !Width
  | -- | wallet mode, on the index of this mode file
    WalletStart !ModeFile
  | Refused !Refusal
  deriving (Eq, Show)

-- | Why a start is refused.
data Refusal
  = -- | wallet mode, on a folder that holds a whole index
    WholeIndexThere
  | -- | the folder holds a whole index and a wallet index
    BothIndexes
  | -- | the mode file cannot be read
    DamagedModeFile !ModeFileError
  | -- | the wallet index is of this network, and the start asks this one
    OtherNetwork !Network !Network
  | -- | the start asks another width than the one of the index, this one
    OtherWidth !Width
  | -- | options of the whole index only, on a folder of a wallet index
    WholeOnlyHere ![String]
  | -- | options of the whole index only, at the first start of wallet
    -- mode
    WholeOnlyAsked ![String]
  | -- | the filesystem of the folder makes no hard link, with the reason
    NoHardLinks !String
  | -- | options of wallet mode only, without @--wallet@, on a folder of no
    -- wallet index
    WalletOnlyAsked ![String]
  | -- | the first start of wallet mode, without the accounts
    NoAccounts
  | -- | the first start of wallet mode, with a new first sync
    NewSyncAtFirst
  | -- | wallet mode, asked to listen on this other address
    OtherHost !String
  deriving (Eq, Show)

-- | What a start does, from what the folder holds and what the start
-- asks: see the head of the module.
startOf :: Holds -> Asked -> Start
startOf holds asked = case holds.modeFile of
  Just _ | holds.manifest -> Refused BothIndexes
  Just (Left failure) -> Refused (DamagedModeFile failure)
  Just (Right mode)
    | field : _ <- notActedOn mode -> Refused (DamagedModeFile (NotActedOn field))
    | mode.network.name /= asked.network.name -> Refused (OtherNetwork mode.network asked.network)
    | not (null asked.wholeOnly) -> Refused (WholeOnlyHere asked.wholeOnly)
    | Just width <- asked.width, width /= mode.width -> Refused (OtherWidth mode.width)
    | asked.host /= walletHost -> Refused (OtherHost asked.host)
    | otherwise -> WalletStart mode
  Nothing
    | not asked.wallet -> if null asked.walletOnly then WholeIndex else Refused (WalletOnlyAsked asked.walletOnly)
    | holds.manifest -> Refused WholeIndexThere
    | not (null asked.wholeOnly) -> Refused (WholeOnlyAsked asked.wholeOnly)
    | not asked.accounts -> Refused NoAccounts
    | asked.newSync -> Refused NewSyncAtFirst
    | asked.host /= walletHost -> Refused (OtherHost asked.host)
    | otherwise -> FirstWalletStart (fromMaybe defaultWidth asked.width)

-- | The sentence of a refusal, given the folder of the index.
describeRefusal :: FilePath -> Refusal -> String
describeRefusal folder = \case
  WholeIndexThere -> "The folder " <> folder <> " holds a whole index: wallet mode needs a folder of its own. Give another folder with --dir."
  BothIndexes -> "The folder " <> folder <> " holds both a whole index, in its file manifest, and a wallet index, in its file wallet. The indexer deletes neither: keep the one that you want, or give another folder with --dir."
  DamagedModeFile failure -> "The folder " <> folder <> " holds a wallet index, and its file wallet is refused: " <> describeModeFileError failure <> ". Another version of the indexer made it, or the file is damaged: start the version that made it, or build a new index in another folder with --dir."
  OtherNetwork index asked -> "The folder " <> folder <> " holds a wallet index of " <> index.name <> ", and --net is " <> asked.name <> ": it is the index of another network. Give the folder of an index of " <> asked.name <> " with --dir, or a new folder, or the network of the index with --net."
  OtherWidth width -> "This index keeps fingerprints of " <> show (widthBits width) <> " bits, chosen at its first start, and cannot change them. Start without the option, or build a new index in another folder with --dir."
  WholeOnlyHere options -> "The folder " <> folder <> " holds a wallet index, which does not take " <> wholeOnly options
  WholeOnlyAsked options -> "Wallet mode does not take " <> wholeOnly options
  NoHardLinks why -> "The filesystem of " <> folder <> " makes no hard link: " <> why <> ". Wallet mode needs hard links for a new first sync beside the index that answers. Give a folder on another filesystem with --dir."
  WalletOnlyAsked options -> walletOnly options
  NoAccounts -> "Wallet mode needs the accounts of the wallet at its first start: give them with --descriptors FILE, a file of descriptors or the file of hw exportwallet, or with --descriptors - on standard input."
  NewSyncAtFirst -> "The first start of wallet mode reads the whole chain: " <> newSyncInPlaceOption <> " is for an index that has done so already. Start without it."
  OtherHost host -> "Wallet mode listens on " <> walletHost <> " only, and --host is " <> host <> ": its answers are those of one wallet, which no other machine may ask. Start without --host."
  where
    wholeOnly = \case
      [one] -> one <> ", an option of the whole index only. Start without it."
      options -> listed "or" options <> ", options of the whole index only. Start without them."
    walletOnly = \case
      [one] -> one <> " is an option of wallet mode, which the first start of an index asks for with --wallet. Give --wallet with it, in a folder of its own, or start without it."
      options -> listed "and" options <> " are options of wallet mode, which the first start of an index asks for with --wallet. Give --wallet with them, in a folder of its own, or start without them."
    listed word options = intercalate ", " (init options) <> " " <> word <> " " <> last options
