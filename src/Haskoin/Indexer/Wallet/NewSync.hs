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
--   The caller gives the sources that the fixed point reads: the seen set
--   of the generation before, and what holds the keys of blocks and
--   transactions that it has not folded. At a start of the program, the
--   tip layer and the mempool are empty, and the seen set is all there
--   is: a use that only an unfolded block or the mempool held is then not
--   seen, and its address can enter the window late, during the sync. It
--   is then refused, as any address whose key the seen set holds when it
--   enters; never answered without its past.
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
--
-- The accounts are the caller's: it writes their file into the new
-- folder before the mode file names it.
module Haskoin.Indexer.Wallet.NewSync
  ( -- * Where each chain starts
    fixedPoint,
    highestHeld,

    -- * The new generation
    Held,
    seenOnly,
    newGeneration,
  )
where

import Control.Exception (bracket)
import Control.Monad (forM, forM_, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Set (Set)
import Data.Set qualified as Set
import Haskoin.Indexer.Build.Drive (writeDurably)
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
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)

-- | Which keys among these the sources hold: a block or a transaction of
-- the mempool paid them, as far as the sources tell.
type Held = [AddressKey] -> IO (Either String (Set AddressKey))

-- | The @u@ where a chain starts: from a @u@, the highest index at most
-- a gap past it whose key the sources hold, again until none is (see the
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

-- | The sources of a start of the program: the seen set alone, the rest
-- given by the caller (none, at a start).
seenOnly :: Held
seenOnly _ = pure (Right Set.empty)

-- | Writes the generation of a new first sync into a new folder, from the
-- generation before in its folder, for chains given in their order, with
-- the keys of another source that the fixed point reads beside the seen
-- set. A chain is known by its label: one that the generation before did
-- not have starts at -1. The folder must not exist. Refused, with the
-- reason: a generation before that does not open, and a link of the seen
-- set that the filesystem refuses. The caller then writes the accounts
-- into the folder, and makes it live with the mode file.
newGeneration :: WalletSettings -> Width -> FilePath -> FilePath -> [ChainSetting] -> Held -> IO (Either String ())
newGeneration settings width before after chains others =
  bracket (openStore width before) (either (const (pure ())) closeStore) $ \case
    Left why -> pure (Left why)
    Right store -> runExceptT $ do
      saved <- maybe [] id <$> ExceptT (readWindow before)
      starts <- forM chains $ \chain -> case [(n, line) | (n, line) <- zip [0 ..] saved, line.label == chain.label] of
        (n, line) : _ -> do
          old <- ExceptT (readKeys before n line.end)
          pure (line.used, old)
        [] -> pure (-1, BS.empty)
      let held keys = do
            seen <- bracket (openSnapshot (storeSeen store)) closeSnapshot (`seenAmong` keys)
            other <- others keys
            pure (Set.union <$> (Set.fromList <$> seen) <*> other)
          window = settings.window
      lines' <- forM (zip chains starts) $ \(chain, (used, old)) -> do
        let keys = keysWith old chain.source
        u <- ExceptT (fixedPoint window.gap keys held used)
        pure (chain, old, u)
      -- Its owner's only, as every folder of wallet mode
      lift (createDirectory after >> setFileMode after 0o700)
      linked <- ExceptT (linkInto (storeSeen store) after)
      _ <- lift (createStore after linked)
      lift (writeFrozen before after (storeManifest store).blocks)
      forM_ (zip [0 ..] lines') $ \(n, (chain, old, u)) -> lift $ do
        let end = u + window.lookahead
            kept = BS.take ((end + 1) * addressKeySize) old
            count = BS.length kept `div` addressKeySize
        derived <- deriveKeys settings.cores chain.source count (end + 1 - count)
        appendKeys after n 0 (kept <> derived)
      lift (writeWindow after [ChainLine {label = chain.label, used = u, end = u + window.lookahead} | (chain, _, u) <- lines'])
      left <- ExceptT (readIds before "left-ids")
      recent <- ExceptT (readIds before "recent-ids")
      still <- ExceptT (readCarried before)
      stored <- lift (storeTxids store)
      let ids = Set.unions [Set.fromList stored, recent, maybe Set.empty (\c -> c.ids) still]
          reach = max (storeHeight store) (maybe (-1) (\c -> c.reach) still)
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

-- | Writes the frozen lines of a new generation: the lines of
-- @blocks.dat@ that the store of the generation before counts, then its
-- own frozen lines past them, if it was a new first sync that had not
-- read so far: the linked seen set holds the keys of those blocks too.
writeFrozen :: FilePath -> FilePath -> Int -> IO ()
writeFrozen before after blocks = do
  lines' <- BS.take (blocks * Blocks.entrySize) <$> BS.readFile (before </> "blocks.dat")
  older <- doesFileExist (before </> frozenName)
  past <- if older then BS.drop (blocks * Blocks.entrySize) <$> BS.readFile (before </> frozenName) else pure BS.empty
  let frozen = lines' <> past
  when (not (BS.null frozen)) (writeDurably (after </> frozenName) frozen)
