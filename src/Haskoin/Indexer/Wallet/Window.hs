{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Window
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The watched addresses of wallet mode: for each chain of the wallet, the
-- keys of its addresses from index 0 to past its last used index, how
-- that last used index moves, and how the window grows.
--
-- == The problem
--
-- @hw@ never asks about an address more than its gap (1000 at most) past
-- the last used index of a chain, @u@. Wallet mode must have followed
-- every address that @hw@ may ask about since the first block, so it
-- watches far more: indexes 0 to @u@ + 100,000 (the __lookahead__). A
-- payment past @u@ is a __use__ of the chain, which moves @u@ and makes
-- more addresses watched. But someone who holds the account's public key
-- could pay the last watched address, then the last of the new window,
-- and so on, and make the window grow without end. So a use moves @u@
-- only when it is at most the __gap__ (1000) past it: @u@ is the highest
-- used index that can be reached from -1 by steps of at most the gap
-- through used indexes. A use further on is a __far use__: watched and
-- recorded, and it moves @u@ once @u@ comes within the gap of it. @u@
-- never goes down.
--
-- == The design
--
-- Each chain watches indexes 0 to its __end__, with @end@ >= @u@ +
-- lookahead. When @u@ passes that, the window grows by whole steps of
-- 'growth' keys (1000): the new keys are derived, added to the table of
-- watched keys, and given to the caller, which checks them all at once
-- against the tip layer and the seen set ('Haskoin.Indexer.Wallet.Index.enterKeys',
-- @architecture.md@, "The wallet index"). A growth by one key for each use
-- would run that check, which can read the blocks of the tip layer again,
-- at each new address that the wallet hands out.
--
-- The keys of every chain are in one 'KeyTable', each with a rank; the
-- chain and the index of a rank come from the __runs__ of the table: each
-- growth of a chain adds one run of ranks of consecutive indexes. A key
-- that several chains derive (two descriptors of one account) has a rank
-- for each, and a use of it counts for each ('ownersOf'). A key
-- __enters__ the window when it becomes watched for the first time: one
-- that another chain watched already does not enter again.
--
-- Deriving a key of an extended public key costs 20 µs on one core
-- (measured on 2026-12-08), so the first window of a chain, 100,000
-- keys, takes 2 s on one core and 0.75 s on four ('deriveKeys'), and a
-- start reads it from the drive ("Haskoin.Indexer.Wallet.Store.Small");
-- a growth derives its 1000 keys here, with the chain's 'KeySource', in
-- 20 ms.
--
-- Everything here is pure: the follower is the one thread that changes
-- the window, and the answers read the one that it publishes.
module Haskoin.Indexer.Wallet.Window
  ( -- * Settings
    WindowSettings (..),
    windowSettings,

    -- * A window
    KeySource,
    deriveKeys,
    ChainStart (..),
    Window,
    newWindow,
    windowTable,
    windowSettingsOf,
    chainCount,
    chainUsed,
    chainEnd,
    chainKeys,
    windowBytes,

    -- * Lookups
    isWatched,
    ownersOf,
    watchedOutput,
    watchedSpent,

    -- * Uses
    Grown (..),
    noteUses,
  )
where

import Data.IntSet qualified as IntSet
import Control.Concurrent.Async (forConcurrently)
import Control.Exception (evaluate)
import Data.Containers.ListUtils (nubOrd)

import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word8)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Haskoin.Indexer.Wallet.KeyTable

-- | How far the window reaches and how it grows.
data WindowSettings = WindowSettings
  { -- | how far past @u@ a chain is watched: 100,000
    lookahead :: !Int,
    -- | the largest step of @u@ to a used index: 1000, @hw@'s largest gap
    gap :: !Int,
    -- | the keys that a chain adds at once when it grows: 1000
    growth :: !Int
  }
  deriving (Eq, Show)

-- | The settings of wallet mode.
windowSettings :: WindowSettings
windowSettings = WindowSettings {lookahead = 100000, gap = 1000, growth = 1000}

-- | The keys of a chain from an index on: each with its index, rising,
-- from that index to so many indexes after it. An index that BIP 32 gives
-- no key is left out ('Haskoin.Indexer.Wallet.Derive.addressKeys').
type KeySource = Int -> Int -> [(Int, AddressKey)]

-- | A chain as the window starts with it: its keys, its @u@ (-1 when no
-- index is used), and its first keys, from index 0 to its end, which must
-- reach @u@ + lookahead.
data ChainStart = ChainStart
  { source :: KeySource,
    used :: !Int,
    keys :: ![(Int, AddressKey)]
  }

-- | The keys of so many indexes of a chain from an index, derived on
-- so many cores at once, each a part of the indexes: the first window of
-- a chain, 100,001 keys of an extended public key, takes seconds on one
-- core. The keys of a part are evaluated on its core.
deriveKeys :: Int -> KeySource -> Int -> Int -> IO [(Int, AddressKey)]
deriveKeys cores source from count = do
  let size = max 1 ((count + cores - 1) `div` max 1 cores)
      parts = [(start, min size (from + count - start)) | start <- [from, from + size .. from + count - 1]]
  concat <$> forConcurrently parts (\(start, n) -> let keys = source start n in evaluate (foldr (\(i, AddressKey key) done -> i `seq` key `seq` done) () keys) >> pure keys)

-- | A chain of the window.
data ChainState = ChainState
  { used :: !Int,
    -- | the last watched index
    end :: !Int,
    -- | the used indexes past @u@
    far :: !IntSet.IntSet
  }

-- | The watched keys: see the head of the module.
data Window = Window
  { settings :: !WindowSettings,
    sources :: !(V.Vector KeySource),
    chains :: !(V.Vector ChainState),
    table :: !KeyTable,
    -- | for each run of ranks: its first rank, its chain and the index of
    -- its first rank, by rising first rank
    runRanks :: !(VU.Vector Int),
    runChains :: !(VU.Vector Int),
    runIndexes :: !(VU.Vector Int)
  }

-- | A window of chains. The end of a chain is the last index of its keys
-- (or @u@ + lookahead, if its keys stop before).
newWindow :: WindowSettings -> [ChainStart] -> Window
newWindow settings starts =
  foldl' addRuns empty (zip [0 ..] [start.keys | start <- starts])
  where
    empty =
      Window
        { settings,
          sources = V.fromList [start.source | start <- starts],
          -- Each state is evaluated here: a lazy one would hold the keys
          -- of its chain until the first use
          chains = V.fromList (foldr (\state rest -> state `seq` state : rest) [] [ChainState {used = start.used, end = max (start.used + settings.lookahead) (lastIndex start.keys), far = IntSet.empty} | start <- starts]),
          table = emptyTable,
          runRanks = VU.empty,
          runChains = VU.empty,
          runIndexes = VU.empty
        }
    lastIndex keys = if null keys then -1 else fst (last keys)
    addRuns window (chain, keys) = addKeys chain keys window

-- | The window with keys of a chain added, each with the next rank: a
-- new run at each index that does not follow the one before.
addKeys :: Int -> [(Int, AddressKey)] -> Window -> Window
addKeys chain keys window =
  window
    { table = insertKeys window.table (map (keyWords . snd) keys),
      runRanks = window.runRanks VU.++ VU.fromList [rank | (rank, _) <- starts],
      runChains = window.runChains VU.++ VU.fromList [chain | _ <- starts],
      runIndexes = window.runIndexes VU.++ VU.fromList [index | (_, index) <- starts]
    }
  where
    first = tableCount window.table
    indexes = map fst keys
    -- The rank and the index of each key that does not follow the one
    -- before it
    starts = [(first + n, index) | (n, index, before) <- zip3 [0 ..] indexes (Nothing : map Just indexes), before /= Just (index - 1)]

-- | The table of the watched keys.
windowTable :: Window -> KeyTable
windowTable window = window.table

-- | The settings of a window.
windowSettingsOf :: Window -> WindowSettings
windowSettingsOf window = window.settings

-- | How many chains a window has.
chainCount :: Window -> Int
chainCount window = V.length window.chains

-- | The @u@ of a chain: -1 when none of its indexes is used.
chainUsed :: Window -> Int -> Int
chainUsed window chain = (window.chains V.! chain).used

-- | The last watched index of a chain.
chainEnd :: Window -> Int -> Int
chainEnd window chain = (window.chains V.! chain).end

-- | The watched keys of a chain, with their indexes, rising.
chainKeys :: Window -> Int -> [(Int, AddressKey)]
chainKeys window chain =
  [ (index + n, keyOfRank (rank + n))
  | (run, rank) <- zip [0 ..] (VU.toList window.runRanks),
    window.runChains VU.! run == chain,
    let index = window.runIndexes VU.! run
        next = if run + 1 < VU.length window.runRanks then window.runRanks VU.! (run + 1) else tableCount window.table,
    n <- [0 .. next - rank - 1]
  ]
  where
    keyOfRank = wordsKey . rankKey window.table

-- | The bytes of memory of the table of a window.
windowBytes :: Window -> Int
windowBytes window = tableBytes window.table

-- | Whether the window watches an address key.
isWatched :: Window -> AddressKey -> Bool
isWatched window = memberKey window.table

-- | The chain and the index of each watched address of a key: none when
-- the window does not watch it.
ownersOf :: Window -> AddressKey -> [(Int, Int)]
ownersOf window key = map ownerOf (ranksOf window.table (keyWords key))
  where
    ownerOf rank =
      let run = lastAtOrBelow rank
       in (window.runChains VU.! run, window.runIndexes VU.! run + rank - window.runRanks VU.! run)
    -- The last run whose first rank is not above a rank
    lastAtOrBelow rank = go 0 (VU.length window.runRanks)
      where
        go low high
          | high - low <= 1 = low
          | window.runRanks VU.! middle <= rank = go middle high
          | otherwise = go low middle
          where
            middle = (low + high) `div` 2

-- | Whether the output at a position of the array of outputs of a block,
-- as "Haskoin.Indexer.Wallet.Rest.Block" makes it and seen as its bytes,
-- pays a watched key: its kind byte is not 0 and its key is watched. No
-- value of the heap is made: this runs for every output of every block.
watchedOutput :: Window -> VS.Vector Word8 -> Int -> Bool
watchedOutput window bytes at = keyedAt window.table bytes (32 * at)
{-# INLINE watchedOutput #-}

-- | 'watchedOutput' for the output that the input at a position of the
-- array of inputs of a block spends.
watchedSpent :: Window -> VS.Vector Word8 -> Int -> Bool
watchedSpent window bytes at = keyedAt window.table bytes (40 * at)
{-# INLINE watchedSpent #-}

-- | Whether the output of 32 bytes at an offset of an array has a key,
-- and a key that a table holds.
keyedAt :: KeyTable -> VS.Vector Word8 -> Int -> Bool
keyedAt table bytes start =
  VS.unsafeIndex bytes (start + 28) /= 0
    && let (a, b, c) = vectorWords bytes (start + 16) in firstRank table a b c >= 0
{-# INLINE keyedAt #-}

-- | A window after uses: the new window, whether a @u@ moved, and the
-- keys that entered it, each once, in the order of the chains and of
-- their indexes.
data Grown = Grown
  { window :: !Window,
    moved :: !Bool,
    entered :: ![AddressKey]
  }

-- | The window after uses of addresses: each key paid by a wallet
-- transaction counts as a use of every chain that watches it. @u@ of
-- each chain moves as far as its used indexes reach by steps of at most
-- the gap; a chain whose end falls short of @u@ + lookahead grows by
-- whole steps of 'growth'.
noteUses :: Window -> [AddressKey] -> Grown
noteUses window keys = foldl' grow Grown {window = window {chains = advanced}, moved, entered = []} [0 .. V.length advanced - 1]
  where
    settings = window.settings
    uses = foldl' (\acc (chain, index) -> IntSet.insert (index * width + chain) acc) IntSet.empty (concatMap (ownersOf window) keys)
    width = V.length window.chains
    usesOf chain = [code `div` width | code <- IntSet.toList uses, code `mod` width == chain]
    advanced = V.imap (\chain state -> advance state (usesOf chain)) window.chains
    moved = or (V.zipWith (\before after -> before.used /= after.used) window.chains advanced)
    advance state used =
      let far = IntSet.union state.far (IntSet.fromList (filter (> state.used) used))
          step u rest = case IntSet.lookupLE (u + settings.gap) rest of
            Just next | next > u -> step next rest
            _ -> u
          u' = step state.used far
       in state {used = u', far = snd (IntSet.split u' far)}
    grow acc chain =
      let state = acc.window.chains V.! chain
          short = state.used + settings.lookahead - state.end
          steps = (short + settings.growth - 1) `div` settings.growth
          end' = state.end + steps * settings.growth
          new = (acc.window.sources V.! chain) (state.end + 1) (end' - state.end)
          fresh = nubOrd [key | (_, key) <- new, not (isWatched acc.window key)]
          window' = (addKeys chain new acc.window) {chains = acc.window.chains V.// [(chain, state {end = end'})]}
       in if short <= 0 then acc else Grown {window = window', moved = acc.moved, entered = acc.entered <> fresh}
