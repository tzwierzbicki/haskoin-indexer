{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Kept
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The accounts that a wallet index keeps, and the chains that it follows
-- of them.
--
-- == The problem
--
-- The user gives the accounts once, at the first start of wallet mode,
-- in a file that the user may then delete, or on standard input
-- ("Haskoin.Indexer.Wallet.Input"). Every later start must derive the
-- same addresses again: the window grows from the keys of its chains as
-- the wallet uses them, and only an extended public key derives the next
-- ones. So the index keeps the accounts itself. They give every address
-- of the wallet, so the copy is as private as the input was: only its
-- owner may read it.
--
-- == The design
--
-- The file @descriptors@ of the folder of the index holds one descriptor
-- a line, as Bitcoin Core writes them, with their checksums
-- ('Haskoin.Indexer.Wallet.Descriptor.descriptorText'), after a line of
-- comment: the input form, read back by the reader of the input, whose
-- checks it passes again, the mode of the file included. Wallet mode
-- makes its files with the mode 0600 and its folders with 0700, as @hw@
-- keeps @~\/.hw@, and this file has 0600 whatever the mask of the
-- process. It is written once, before the mode file of the first start,
-- under another name, synced, then renamed.
--
-- 'chainSettings' gives the chains of the wallet index, receiving then
-- change for each account in the order of the file, each named by
-- 'Haskoin.Indexer.Wallet.Account.chainLabel': the files of the window
-- name the chains that they hold, so a file of descriptors that derives
-- other keys than the files hold is refused by the index at its open,
-- and never followed with the keys of other chains.
--
-- 'givenAgain' compares the accounts that a later start gives with the
-- ones kept, by what derives their addresses
-- ("Haskoin.Indexer.Wallet.Account"): an account given again in another
-- form is the same account.
module Haskoin.Indexer.Wallet.Kept
  ( -- * The file
    keptPath,
    keptText,
    writeKept,
    readKept,

    -- * The chains
    chainSettings,

    -- * Accounts given again
    Given (..),
    givenAgain,
    describeGiven,
  )
where

import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.List (intercalate, partition)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.Encoding (encodeUtf8)
import Haskoin.Indexer.Build.Drive (writeDurably)
import Haskoin.Indexer.Wallet.Account (accountId, chainLabel)
import Haskoin.Indexer.Wallet.Derive (addressKeys, chainScript)
import Haskoin.Indexer.Wallet.Descriptor (Chain, Descriptor (..), accountLabel, descriptorText)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (inputRefusalText)
import Haskoin.Indexer.Wallet.Index (ChainSetting (..))
import Haskoin.Indexer.Wallet.Input (Source (..), inputAccounts, readSource)
import Haskoin.Network.Data (Network)
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)

-- | The file of the accounts of the index in its folder.
keptPath :: FilePath -> FilePath
keptPath folder = folder </> "descriptors"

-- | The text of the file of the accounts: a line of comment, then one
-- descriptor a line.
keptText :: Network -> [Descriptor] -> Text
keptText network descriptors =
  Text.unlines ("# The accounts of this wallet index, one output descriptor a line." : map (descriptorText network) descriptors)

-- | Writes the file of the accounts of the index in its folder, whole
-- after a loss of power, with the mode 0600 whatever the mask of the
-- process: 'readKept' refuses a file that others may read. In the folder
-- of mode 0700 of wallet mode, nobody else reaches the file meanwhile.
writeKept :: Network -> FilePath -> [Descriptor] -> IO ()
writeKept network folder descriptors = do
  writeDurably (keptPath folder) (encodeUtf8 (keptText network descriptors))
  setFileMode (keptPath folder) 0o600

-- | The accounts that the index keeps in its folder, read as an input is
-- read, or why they cannot be.
readKept :: Network -> FilePath -> IO (Either String [Descriptor])
readKept network folder = do
  read' <- readSource (FromFile (keptPath folder))
  pure . first describe $ either (Left . pure) (inputAccounts network) read'
  where
    describe refusals = "the file " <> keptPath folder <> " of its accounts is refused: " <> Text.unpack (Text.intercalate " " (map inputRefusalText refusals))

-- | The chains that the index follows of its accounts, on a network:
-- for each account, its receiving chain, then its change chain.
chainSettings :: Network -> [Descriptor] -> [ChainSetting]
chainSettings network descriptors = [setting chain | descriptor <- descriptors, chain <- descriptor.chains]
  where
    setting :: Chain -> ChainSetting
    setting chain =
      ChainSetting
        { label = labelBytes chain,
          source = \from count -> [(fromIntegral index, key) | (index, key) <- addressKeys network chain (fromIntegral from) (fromIntegral (from + count - 1))],
          scripts = chainScript chain . fromIntegral
        }
    labelBytes :: Chain -> ByteString
    labelBytes = encodeUtf8 . chainLabel

-- | The accounts that a later start gives, against those that the index
-- keeps.
data Given = Given
  { -- | the accounts that the index follows already, in another form or
    -- not
    followed :: ![Descriptor],
    -- | the accounts that the index does not follow
    new :: ![Descriptor]
  }
  deriving (Eq, Show)

-- | The accounts that a later start gives, by whether the index keeps
-- them: compared by what derives their addresses, never by their text.
givenAgain :: [Descriptor] -> [Descriptor] -> Given
givenAgain kept given = uncurry Given (partition ((`Set.member` keptIds) . accountId) given)
  where
    keptIds = Set.fromList (map accountId kept)

-- | What a later start says of the accounts that it gives: they are
-- followed already, which goes on, or some are not, which refuses the
-- start, since this version cannot add an account to an index. A
-- refusal names the accounts that the index does not follow, by their
-- type and origin. Says which with 'Left' for a refusal.
describeGiven :: Given -> Either String String
describeGiven given = case given.new of
  [] -> Right "The accounts of --descriptors are those that the index follows already."
  new ->
    Left ("The index follows the accounts of its first start, and this version cannot add one: " <> intercalate ", " (map (Text.unpack . accountLabel) new) <> ". Start without --descriptors, or build a new index of every account in another folder with --dir.")
