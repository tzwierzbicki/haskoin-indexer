{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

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
-- process. It is written before the mode file of the first start, into
-- the generation of each new first sync, and again when a later start
-- adds accounts: each time whole, under another name, synced, then
-- renamed.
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
-- form is the same account. The new ones are added after the others, so
-- that the chains of the accounts followed keep their places, which the
-- files of the window name in their order: the program asks first
-- ("Haskoin.Indexer.Wallet.Mode.Question.addQuestion"), then writes the
-- file again with them, and the open of the index adds their chains
-- ('Haskoin.Indexer.Wallet.Index.openWallet').
--
-- No account is ever removed: an account that a later start leaves out
-- of @--descriptors@ stays in the file, and the index goes on following
-- it ('leftOut' names it, for the start to say so). An account left in
-- the index costs little, and tells the node nothing, since the index
-- reads whole blocks; the way to drop one is a new index of the others,
-- in another folder.
--
-- The file is often the only copy of the accounts beside the wallet
-- itself, so the advice to build a damaged index again
-- ('rebuildAdvice') starts with a copy of it.
module Haskoin.Indexer.Wallet.Kept
  ( -- * The file
    keptPath,
    keptText,
    writeKept,
    readKept,
    rebuildAdvice,

    -- * The chains
    chainSettings,

    -- * Accounts given again
    Given (..),
    givenAgain,
    leftOut,
    followedAlready,
  )
where

import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.List (partition)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.Encoding (encodeUtf8)
import Haskoin.Indexer.Audience (Audience, byAudience)
import Haskoin.Indexer.Wallet.Account (accountId, chainLabel)
import Haskoin.Indexer.Wallet.Derive (addressKeys, chainScript)
import Haskoin.Indexer.Wallet.Descriptor (Chain, Descriptor (..), descriptorText)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (inputRefusalText)
import Haskoin.Indexer.Wallet.Index (ChainSetting (..))
import Haskoin.Indexer.Wallet.Input (Source (..), inputAccounts, readSource)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Network)
import Sediment.Drive (writePrivately)
import System.FilePath ((</>))

-- | The file of the accounts of the index in its folder.
keptPath :: FilePath -> FilePath
keptPath folder = folder </> "descriptors"

-- | The text of the file of the accounts: a line of comment, then one
-- descriptor a line.
keptText :: Network n -> [Descriptor] -> Text
keptText network descriptors =
  Text.unlines ("# The accounts of this wallet index, one output descriptor a line." : map (descriptorText network) descriptors)

-- | Writes the file of the accounts of the index in its folder, whole
-- after a loss of power, with the mode 0600 at every step whatever the
-- mask of the process: 'readKept' refuses a file that others may read.
writeKept :: Network n -> FilePath -> [Descriptor] -> IO ()
writeKept network folder descriptors = writePrivately (keptPath folder) (encodeUtf8 (keptText network descriptors))

-- | The accounts that the index keeps in its folder, read as an input is
-- read, or why they cannot be.
readKept :: Network n -> FilePath -> IO (Either String [Descriptor])
readKept network folder = do
  read' <- readSource (FromFile (keptPath folder))
  pure . first describe $ either (Left . pure) (inputAccounts network) read'
  where
    describe refusals = "the file " <> keptPath folder <> " of its accounts is refused: " <> Text.unpack (Text.intercalate " " (map inputRefusalText refusals))

-- | How the user builds again an index whose files cannot be used, given
-- the folder of its live generation, which holds the file of the
-- accounts: the copy of that file first, since the folder of the index
-- must go. The folder of the node that the indexer ran must go too: the
-- first sync reads every block, and that node has deleted those that the
-- index read.
rebuildAdvice :: Audience -> FilePath -> String
rebuildAdvice audience folder =
  byAudience
    audience
    ("The index must be built again. First copy the file " <> keptPath folder <> ", which holds its accounts, to another folder, and keep the copy. Then stop the indexer, delete the folder of the index, and the folder of --node-data if you gave one, as its node has deleted its blocks, and start it again with --wallet --descriptors and the copy.")
    ("The index must be deleted and built again. The file " <> keptPath folder <> " holds its accounts: keep a copy of it first.")

-- | The chains that the index follows of its accounts, on a network:
-- for each account, its receiving chain, then its change chain.
chainSettings :: (KnownNetwork n) => Network n -> [Descriptor] -> [ChainSetting]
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

-- | The accounts that the index keeps and that a later start does not
-- give, in the order of the index, compared as 'givenAgain' compares
-- them. The index goes on following them: no account is removed.
leftOut :: [Descriptor] -> [Descriptor] -> [Descriptor]
leftOut kept given = filter ((`Set.notMember` givenIds) . accountId) kept
  where
    givenIds = Set.fromList (map accountId given)

-- | What a later start says when the accounts that it gives are those
-- that the index follows already, no more and no fewer, for a reader.
followedAlready :: Audience -> String
followedAlready audience = byAudience audience "The accounts of --descriptors are" "The accounts given are" <> " those that the index follows already."
