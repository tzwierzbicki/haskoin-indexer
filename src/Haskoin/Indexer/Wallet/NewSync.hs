{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.NewSync
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The start of a new first sync of wallet mode: a new generation of the
-- wallet index, made from the one before, that reads the chain again from
-- its first block.
--
-- == The problem
--
-- A wallet index refuses an address that a block paid before the address
-- entered the window, or before its account was added: the index does not
-- read a folded block again, and does not have its past (an unknown
-- address, "Haskoin.Indexer.Wallet.Index").
-- An index whose node forked below what it can undo, or deleted blocks
-- that it had not read, cannot go on at all. The way out of both is to
-- read the chain again from the first block, with every address watched
-- whose past the index needs. The node gives the blocks again: a node
-- that keeps its blocks reads them out, and a pruned node downloads them
-- with @-reindex@.
--
-- == The design
--
-- 'newGeneration' writes a new generation folder beside the one before,
-- which the mode file does not name yet ("Haskoin.Indexer.Wallet.Mode.File"):
-- the caller makes it the live one by a rewrite of the mode file, and a
-- start deletes a generation folder that the mode file does not name. So
-- a stop at any moment leaves the generation before, whole, or the new
-- one, whole.
--
-- * __Where each chain starts.__ From the @u@ of the generation before,
--   @u@ is raised to the highest index at most 'gap' past it whose key a
--   block has paid, again and again until it stops ('fixedPoint'). During
--   the sync, @u@ moves only to a use at most 'gap' past it, and every use
--   in an old block has its key in the seen set: so no address enters the
--   window late for a block that the generation before read, and the
--   window, 'lookahead' past that start, watches from the first block
--   every address whose past the sync can find. Without it, @u@ would
--   start at -1, and every address past the first window would enter late
--   and be refused again. Steps of 'gap', not of 'lookahead': with
--   steps of 'lookahead', a stranger with the extended key could make a
--   window of millions of addresses with a few outputs of dust.
--
--   The fixed point reads the seen set of the generation before: the
--   sync starts with the program, whose tip layer and mempool are still
--   empty. A use that only a block not yet folded or the mempool held is
--   then not seen, and its address can enter the window late, during the
--   sync. It is then refused, as any address whose key the seen set holds
--   when it enters; never answered without its past.
-- * __The seen set__ of the generation before is linked, not copied
--   ('Haskoin.Indexer.Wallet.Seen.Writer.linkInto'): the new generation
--   starts with every key that the old blocks paid, and adds only the
--   keys of blocks that differ from those that the generation before had
--   read: their lines are the frozen lines ('Haskoin.Indexer.Wallet.Store.frozenName').
-- * __The ids__ that the client may hold: the id of every record of the
--   generation before, its recent ids and those that it still carried,
--   are carried ('Haskoin.Indexer.Wallet.Store.Small.Carried'), until the
--   sync has read the chain again past the folded height of the
--   generation before. The file of the carried ids is written also when
--   there is none: it marks the sync until its end. Its left ids stay
--   left ids.
-- * __Deleted__ with the generation before: its wallet store, its
--   journal and its unknown addresses.
-- * __The room__ that the start writes is asked of the drive before the
--   first write ('startBytes', 'startShort'): the frozen lines, the
--   keys and the ids, which are known once each chain has its start. The
--   generation before is deleted once the new one is live, and the new
--   store then grows back to the size of the old one: at its peak, the
--   sync needs no more room than the start wrote, besides the blocks
--   that the chain gains meanwhile. A write that fails all the same, as
--   when another program fills the drive, leaves a folder that the mode
--   file does not name, which the next start deletes ('startFailed').
--
-- The accounts are the caller's: it writes their file into the new
-- folder before the mode file names it.
module Haskoin.Indexer.Wallet.NewSync
  ( -- * Where each chain starts
    fixedPoint,
    highestHeld,

    Held,

    -- * The new generation
    newGeneration,

    -- * The room of its start
    startBytes,
    startShort,
    startFailed,
  )
where

import Control.Exception (bracket)
import Control.Monad (forM, forM_, unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Set (Set)
import Data.Set qualified as Set
import Haskoin.Indexer.Build.Drive (freeBytes, writeDurably)
import Haskoin.Indexer.Files.Blocks qualified as Blocks
import Haskoin.Indexer.Scan.AddressKey (AddressKey, addressKeySize)
import Haskoin.Indexer.Wallet.Index (ChainSetting (..), WalletSettings (..))
import Haskoin.Indexer.Wallet.KeyTable (bytesWords, wordsKey)
import Haskoin.Indexer.Wallet.Seen.Coder (Width)
import Haskoin.Indexer.Wallet.Seen.Snapshot (closeSnapshot, openSnapshot, seenAmong)
import Haskoin.Indexer.Wallet.Seen.Writer (linkInto)
import Haskoin.Indexer.Wallet.Store (closeStore, createStore, frozenName, openStore, storeHeight, storeManifest, storeSeen, storeTxids)
import Haskoin.Indexer.Wallet.Store.Manifest (StoreManifest (..))
import Haskoin.Indexer.Wallet.Store.Small
import Haskoin.Indexer.Wallet.Window (KeySource, WindowSettings (..), deriveKeys)
import System.Directory (createDirectory, doesFileExist)
import System.FilePath (takeDirectory, (</>))
import System.IO.Error (isFullError)
import System.Posix.Files (setFileMode)

-- | Which keys among these a block paid, as far as the source tells: in
-- a new first sync, the seen set of the generation before.
type Held = [AddressKey] -> IO (Either String (Set AddressKey))

-- | The @u@ where a chain starts: from a @u@, the highest index at most
-- a gap past it whose key the source holds, again until none is (see the
-- head of the module). Given the keys of so many indexes from an index.
fixedPoint :: Int -> KeySource -> Held -> Int -> IO (Either String Int)
fixedPoint gap keys held = runExceptT . go
  where
    go u = do
      let ahead = keys (u + 1) gap
      found <- ExceptT (held (map snd ahead))
      maybe (pure u) go (highestHeld ahead found)

-- | The highest index among keys whose key is held.
highestHeld :: [(Int, AddressKey)] -> Set AddressKey -> Maybe Int
highestHeld keys found = case [index | (index, key) <- keys, Set.member key found] of
  [] -> Nothing
  indexes -> Just (maximum indexes)

-- | Writes the generation of a new first sync into a new folder, from the
-- generation before in its folder, for chains given in their order. A
-- chain is known by its label: one that the generation before did not
-- have starts at -1. The folder must not exist. Refused, with the
-- reason: a generation before that does not open, and a link of the seen
-- set that the filesystem refuses. The caller then writes the accounts
-- into the folder, and makes it live with the mode file.
newGeneration :: WalletSettings -> Width -> FilePath -> FilePath -> [ChainSetting] -> IO (Either String ())
newGeneration settings width before after chains =
  bracket (openStore settings.seenPolicy width before) (either (const (pure ())) closeStore) $ \case
    Left why -> pure (Left why)
    Right store -> runExceptT $ do
      saved <- maybe [] id <$> ExceptT (readWindow before)
      starts <- forM chains $ \chain -> case [(n, line) | (n, line) <- zip [0 ..] saved, line.label == chain.label] of
        (n, line) : _ -> do
          old <- ExceptT (readKeys before n line.end)
          pure (line.used, old)
        [] -> pure (-1, BS.empty)
      let held keys = fmap Set.fromList <$> bracket (openSnapshot (storeSeen store)) closeSnapshot (`seenAmong` keys)
          window = settings.window
      lines' <- forM (zip chains starts) $ \(chain, (used, old)) -> do
        let keys = keysWith old chain.source
        u <- ExceptT (fixedPoint window.gap keys held used)
        pure (chain, old, u)
      left <- ExceptT (readIds before "left-ids")
      recent <- ExceptT (readIds before "recent-ids")
      still <- ExceptT (readCarried before)
      stored <- lift (storeTxids store)
      frozen <- lift (frozenOf before (storeManifest store).blocks)
      let ids = Set.unions [Set.fromList stored, recent, maybe Set.empty (\c -> c.ids) still]
          reach = max (storeHeight store) (maybe (-1) (\c -> c.reach) still)
          need = startBytes (BS.length frozen) [u + window.lookahead | (_, _, u) <- lines'] (Set.size left + Set.size ids)
      free <- lift (freeBytes (takeDirectory after))
      maybe (pure ()) throwE (startShort need (toInteger free))
      -- Its owner's only, as every folder of wallet mode
      lift (createDirectory after >> setFileMode after 0o700)
      linked <- ExceptT (linkInto (storeSeen store) after)
      _ <- lift (createStore after linked)
      unless (BS.null frozen) (lift (writeDurably (after </> frozenName) frozen))
      forM_ (zip [0 ..] lines') $ \(n, (chain, old, u)) -> lift $ do
        let end = u + window.lookahead
            kept = BS.take ((end + 1) * addressKeySize) old
            count = BS.length kept `div` addressKeySize
        derived <- deriveKeys settings.cores chain.source count (end + 1 - count)
        appendKeys after n 0 (kept <> derived)
      lift (writeWindow after [ChainLine {label = chain.label, used = u, end = u + window.lookahead} | (chain, _, u) <- lines'])
      lift (writeIds after "left-ids" left)
      -- Also with no id: the file marks the sync, whose end the follower
      -- then looks for and tells, also on a node of the user's, which no
      -- field of the mode file marks
      lift (writeCarried after Carried {reach, ids})

-- | The keys of a chain from an index: those of the generation before
-- while it has them (12 bytes a key, as its file holds them), then
-- derived.
keysWith :: ByteString -> KeySource -> KeySource
keysWith old source from count =
  let have = [(i, wordsKey (bytesWords old (i * addressKeySize))) | i <- [from .. min (from + count) (BS.length old `div` addressKeySize) - 1]]
   in have <> source (from + length have) (count - length have)

-- | The frozen lines of a new generation: the lines of @blocks.dat@ that
-- the store of the generation before counts, then its own frozen lines
-- past them, if it was a new first sync that had not read so far: the
-- linked seen set holds the keys of those blocks too.
frozenOf :: FilePath -> Int -> IO ByteString
frozenOf before blocks = do
  lines' <- BS.take (blocks * Blocks.entrySize) <$> BS.readFile (before </> "blocks.dat")
  older <- doesFileExist (before </> frozenName)
  past <- if older then BS.drop (blocks * Blocks.entrySize) <$> BS.readFile (before </> frozenName) else pure BS.empty
  pure (lines' <> past)

-- | The bytes that the start of a new first sync writes, given the bytes
-- of its frozen lines, the last index of the window of each chain, and
-- the count of the ids that it writes, left and carried: the keys of each
-- chain from its index 0, 12 bytes each; 32 bytes for each id and 8 for
-- the height of the carried ids; and 1 MiB for the small files, the
-- window, the files of an empty store, the accounts and the mode file,
-- with the blocks of the drive that each file fills up.
startBytes :: Int -> [Int] -> Int -> Integer
startBytes frozen ends ids =
  toInteger frozen + sum [toInteger ((end + 1) * addressKeySize) | end <- ends] + 32 * toInteger ids + 8 + smallFiles
  where
    smallFiles = 1024 * 1024

-- | The refusal of a start of a new first sync that its drive has no
-- room for, given the bytes that it writes and the bytes free; with the
-- folder of the index, the caller names the sync. A proposal.
startShort :: Integer -> Integer -> Maybe String
startShort need free
  | free < need = Just ("its drive has " <> megabytes (free `div` million) <> " free, and the start of the sync writes " <> megabytes ((need + million - 1) `div` million) <> " there. Nothing was changed: free some room, then start the indexer again")
  | otherwise = Nothing
  where
    -- Down for the room free, up for the room needed: the two never look
    -- equal when one is short
    million = 1000000
    megabytes count = show count <> " MB"

-- | Why a start of a new first sync failed in a write, after its check of
-- the room: the drive is full, or the reason of the system. The folder
-- that it wrote is not live, and the next start deletes it. A proposal.
startFailed :: IOError -> String
startFailed failure
  | isFullError failure = "the drive is full. Nothing was changed, and the next start deletes what was written: free some room, then start the indexer again"
  | otherwise = "a write failed (" <> show failure <> "). Nothing was changed, and the next start deletes what was written"
