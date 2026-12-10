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
-- that several addresses have has a rank for each, and a use of it
-- counts for each ('ownersOf'). An address __enters__ the window when its
-- chain reaches it, whatever other address had its key before: so the
-- @u@ of a chain never depends on which chain watched a key first. A key
-- that no address had is __new__: the caller looks for its past in the
-- blocks. A key that another address had has __joined__: the wallet
-- holds its past, whose uses the caller counts again for the new
-- address, as a start counts them from the records. A growth gives both
-- kinds as an t'Entered'. The descriptors
-- give no two chains one address (one account given twice is followed
-- once, "Haskoin.Indexer.Wallet.Account"), but the window does not rely
-- on it.
--
-- == The whole script
--
-- A key is the first 12 bytes of the SHA-256 of a script. A stranger's
-- script with the key of a watched address is unlikely (4 billion
-- outputs of a chain against 200,000 keys of an account: 1 in 10^14)
-- and takes some 2^96 hashes to make on purpose, but it would add to the
-- wallet a payment that the wallet cannot spend.
-- So an output is the wallet's only when its key is watched and its
-- script, after the token prefix of Bitcoin Cash, is the script of every
-- watched address of that key ('isWatchedScript'). The window keeps no
-- script: when a key matches, the script of each index that has the key
-- is derived again with the chain's 'ScriptSource': a match costs 25 µs
-- (measured on 2026-12-08). A key matches only at an output of the
-- wallet, or of a spend of one; a miss costs what it cost before. Keeping the scripts would cost 20 bytes a
-- key, 2 MB a chain in memory and on the drive.
--
-- Two watched addresses with different scripts and one key cannot share
-- one record of the store (about 1 in 10^18 for four chains, and nobody
-- can choose the addresses of a wallet). 'sharedAmong' finds such a key
-- among keys added to the window, even when the key was watched before,
-- and the caller refuses it. No script matches a key whose addresses
-- have different scripts, so no output is counted for it from then on,
-- and it counts for no use ('noteUses'): the uses that it had moved @u@
-- where they reached, and its far uses are dropped. A start, which counts
-- the uses again from the records, then finds the same @u@.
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
    ScriptSource,
    deriveKeys,
    ChainStart (..),
    Window,
    newWindow,
    addChains,
    windowTable,
    windowSettingsOf,
    chainCount,
    chainUsed,
    chainEnd,
    chainKeys,
    chainKeysFrom,
    windowBytes,

    -- * Lookups
    isWatched,
    ownersOf,
    scriptOfOwner,
    isWatchedScript,
    watchedKeyOf,
    watchedOutput,
    watchedSpent,
    sharedAmong,

    -- * Uses
    Grown (..),
    Entered (..),
    noneEntered,
    noteUses,
  )
where

import Data.IntSet qualified as IntSet
import Control.Concurrent.Async (forConcurrently)
import Control.Exception (evaluate)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Containers.ListUtils (nubOrd)
import Data.List (partition)
import Data.Maybe (isJust)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word8)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, outputKey)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Wallet.KeyTable
import Haskoin.Script.CashToken (splitTokenData)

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

-- | The output script of an index of a chain, whose key the 'KeySource'
-- gives: 'Nothing' where the chain has no key
-- ('Haskoin.Indexer.Wallet.Derive.chainScript').
type ScriptSource = Int -> Maybe ByteString

-- | A chain as the window starts with it: its keys and its scripts, its
-- @u@ (-1 when no index is used), and its first keys, of indexes 0 to its
-- end, which must reach @u@ + lookahead: 12 bytes a key ('packKeys'), as
-- the file of the chain holds them. Not a list: a start of 6 chains of
-- 100,000 keys held 77 MB of them (measured on 2026-12-09).
data ChainStart = ChainStart
  { source :: KeySource,
    scripts :: ScriptSource,
    used :: !Int,
    keys :: !ByteString
  }

-- | The keys of so many indexes of a chain from an index, 12 bytes a key
-- ('packKeys'), derived on so many cores at once, each a part of the
-- indexes: the first window of a chain, 100,000 keys of an extended
-- public key, takes seconds on one core. Each part packs its keys on its
-- core as it derives them, so that no list of them stays. An index that
-- BIP 32 gives no key (1 in 2^127) has no bytes: the keys after it then
-- stand one index lower, as the file of the chain and a later start have
-- them.
deriveKeys :: Int -> KeySource -> Int -> Int -> IO ByteString
deriveKeys cores source from count = do
  let size = max 1 ((count + cores - 1) `div` max 1 cores)
      parts = [(start, min size (from + count - start)) | start <- [from, from + size .. from + count - 1]]
  BS.concat <$> forConcurrently parts (\(start, n) -> evaluate (packKeys (map snd (source start n))))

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
    scriptSources :: !(V.Vector ScriptSource),
    chains :: !(V.Vector ChainState),
    table :: !KeyTable,
    -- | for each run of ranks: its first rank, its chain and the index of
    -- its first rank, by rising first rank
    runRanks :: !(VU.Vector Int),
    runChains :: !(VU.Vector Int),
    runIndexes :: !(VU.Vector Int)
  }

-- | A window of chains. The end of a chain is the last index of its keys
-- (or @u@ + lookahead, if its keys stop before). The keys of every chain
-- go into the table at once, which is made at its size: one run of ranks
-- for each chain that has keys.
newWindow :: WindowSettings -> [ChainStart] -> Window
newWindow settings = appendChains empty
  where
    empty =
      Window
        { settings,
          sources = V.empty,
          scriptSources = V.empty,
          chains = V.empty,
          table = emptyTable,
          runRanks = VU.empty,
          runChains = VU.empty,
          runIndexes = VU.empty
        }

-- | A window with chains added after its own, as 'newWindow' starts them:
-- the accounts that a later start adds to an index. It gives the keys of
-- the added chains that addresses of the window had already, with one
-- script: their uses so far count for the new addresses too (the
-- @joined@ keys of an t'Entered'). A key that an added address shares
-- with a watched address of another script counts for no use, as after a
-- growth. The other keys are new to the window, and stay packed in the
-- starts: the caller checks them against the seen set as they are
-- ('Haskoin.Indexer.Wallet.Seen.Snapshot.seenAmongBytes'), with no list
-- of the 100,000 keys of each chain.
addChains :: Window -> [ChainStart] -> (Window, [AddressKey])
addChains window starts = (withoutFarUses added shared, joined)
  where
    added = appendChains window starts
    known = nubOrd [key | start <- starts, key <- unpackKeys start.keys, isWatched window key]
    (shared, joined) = partition (isShared added) known

-- | A window with chains after its own, each with its keys: one run of
-- ranks for each chain that has keys, and the keys of every chain into
-- the table at once.
appendChains :: Window -> [ChainStart] -> Window
appendChains window starts =
  window
    { sources = window.sources V.++ V.fromList [start.source | start <- starts],
      scriptSources = window.scriptSources V.++ V.fromList [start.scripts | start <- starts],
      -- Each state is evaluated here: a lazy one would hold the keys of
      -- its chain until the first use
      chains = window.chains V.++ V.fromList (foldr (\state rest -> state `seq` state : rest) [] [ChainState {used = start.used, end = max (start.used + settings.lookahead) (count - 1), far = IntSet.empty} | (start, count) <- zip starts counts]),
      table = insertBytes window.table [start.keys | start <- starts],
      runRanks = window.runRanks VU.++ VU.fromList [first | (_, first) <- runs],
      runChains = window.runChains VU.++ VU.fromList [chain | (chain, _) <- runs],
      runIndexes = window.runIndexes VU.++ VU.fromList [0 | _ <- runs]
    }
  where
    settings = window.settings
    counts = [BS.length start.keys `div` addressKeySize | start <- starts]
    runs = [(chain, first) | (chain, first, count) <- zip3 [V.length window.chains ..] (scanl (+) (tableCount window.table) counts) counts, count > 0]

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
chainKeys window chain = chainKeysFrom window chain 0

-- | The watched keys of a chain from an index on, with their indexes,
-- rising. The keys below the index are not listed: the keys that a
-- growth added cost their own count, not that of the whole chain.
chainKeysFrom :: Window -> Int -> Int -> [(Int, AddressKey)]
chainKeysFrom window chain from =
  [ (index + n, keyOfRank (rank + n))
  | (run, rank) <- zip [0 ..] (VU.toList window.runRanks),
    window.runChains VU.! run == chain,
    let index = window.runIndexes VU.! run
        next = if run + 1 < VU.length window.runRanks then window.runRanks VU.! (run + 1) else tableCount window.table,
    n <- [max 0 (from - index) .. next - rank - 1]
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

-- | Whether a script field, token prefix included, pays the wallet: its
-- address key, as the scanner computes it, is watched, and its script
-- after the token prefix is the script of every watched address of that
-- key (the head of the module). For the outputs of a transaction and the
-- outputs that it spends, wherever their scripts are: in the mempool, and
-- the script of an address that a client asks about.
isWatchedScript :: AddressKinds -> Window -> ByteString -> Bool
isWatchedScript kinds window = isJust . watchedKeyOf kinds window

-- | 'isWatchedScript', with what the scanner gives of the script: its
-- key, and whether it holds tokens.
watchedKeyOf :: AddressKinds -> Window -> ByteString -> Maybe (AddressKey, Bool)
watchedKeyOf kinds window field = case outputKey kinds field of
  Just found@(key, tokens) | ownsScript window key (plainScript tokens field) -> Just found
  _ -> Nothing

-- | Whether a script is the script of the watched addresses of a key:
-- the window watches the key, and each of its addresses has that script,
-- derived again. A key that addresses with different scripts share has
-- none ('sharedAmong').
ownsScript :: Window -> AddressKey -> ByteString -> Bool
ownsScript window key plain = case ownersOf window key of
  [] -> False
  owners -> all (\owner -> scriptOfOwner window owner == Just plain) owners

-- | The script of an index of a chain.
scriptOfOwner :: Window -> (Int, Int) -> Maybe ByteString
scriptOfOwner window (chain, index) = (window.scriptSources V.! chain) index

-- | The script after the token prefix of a script field, which its key is
-- the key of: the field itself when it holds no tokens. The prefix is
-- read as haskoin-core reads it ('splitTokenData'), which is the
-- definition that the scanner is tested against; a field that the
-- scanner says holds tokens and that haskoin-core cannot split is kept
-- whole, and then matches no script.
plainScript :: Bool -> ByteString -> ByteString
plainScript tokens field
  | tokens = either (const field) snd (splitTokenData field)
  | otherwise = field

-- | Whether the output at a position of the array of outputs of a block,
-- as "Haskoin.Indexer.Wallet.Rest.Block" makes it and seen as its bytes,
-- pays the wallet, given the bytes that its scripts are in (those of the
-- block): its kind byte is not 0, its key is watched, and its script is
-- the script of the watched addresses of its key. A miss makes no value
-- of the heap: this runs for every output of every block.
watchedOutput :: Window -> ByteString -> VS.Vector Word8 -> Int -> Bool
watchedOutput window scripts bytes at = keyedAt window scripts bytes (32 * at)
{-# INLINE watchedOutput #-}

-- | 'watchedOutput' for the output that the input at a position of the
-- array of inputs of a block spends, whose script is in the spent
-- outputs that the node gave.
watchedSpent :: Window -> ByteString -> VS.Vector Word8 -> Int -> Bool
watchedSpent window scripts bytes at = keyedAt window scripts bytes (40 * at)
{-# INLINE watchedSpent #-}

-- | Whether the output of 32 bytes at an offset of an array has a key,
-- a key that the window watches, and the script of its addresses.
keyedAt :: Window -> ByteString -> VS.Vector Word8 -> Int -> Bool
keyedAt window scripts bytes start =
  VS.unsafeIndex bytes (start + 28) /= 0
    && let (a, b, c) = vectorWords bytes (start + 16) in firstRank window.table a b c >= 0 && scriptAt window scripts bytes start
{-# INLINE keyedAt #-}

-- | Whether the script of the output of 32 bytes at an offset of an
-- array, whose key the window watches, is the script of its addresses:
-- its place and its size are at bytes 8 and 12 of the output, and its
-- kind byte says whether it holds tokens. Not inlined: it runs only for
-- the outputs of the wallet, and costs a derivation.
scriptAt :: Window -> ByteString -> VS.Vector Word8 -> Int -> Bool
scriptAt window scripts bytes start = ownsScript window key (plainScript (VS.unsafeIndex bytes (start + 28) == 2) field)
  where
    key = wordsKey (vectorWords bytes (start + 16))
    word at = fromIntegral (VS.unsafeIndex (VS.unsafeCast bytes :: VS.Vector Word32) ((start + at) `div` 4))
    field = BS.take (word 12) (BS.drop (word 8) scripts)
{-# NOINLINE scriptAt #-}

-- | Of keys of the window, each once, those that watched addresses with
-- different scripts share: none of them can have a record, and the caller
-- refuses them. Costs a derivation for each address of a key that more
-- than one address has, and a lookup for the others.
sharedAmong :: Window -> [AddressKey] -> [AddressKey]
sharedAmong window keys = nubOrd [key | key <- keys, isShared window key]

-- | Whether the watched addresses of a key have different scripts.
-- Derives the script of each when the key has several addresses.
isShared :: Window -> AddressKey -> Bool
isShared window key = case map (scriptOfOwner window) (ownersOf window key) of
  first : rest@(_ : _) -> any (/= first) rest
  _ -> False

-- | A window after uses: the new window, whether a @u@ moved, and the
-- keys that addresses brought into it.
data Grown = Grown
  { window :: !Window,
    moved :: !Bool,
    entered :: !Entered
  }

-- | The keys that addresses brought into a window (the head of the
-- module), each once in a growth, in the order of the chains and of
-- their indexes.
data Entered = Entered
  { -- | keys that no address of the window had: the caller looks for
    -- their past in the blocks
    new :: ![AddressKey],
    -- | keys that other addresses had already, with one script: the
    -- caller counts their uses so far for the new addresses too. Not
    -- the keys that the new addresses share with other scripts, which
    -- count for no use.
    joined :: ![AddressKey]
  }
  deriving (Eq, Show)

instance Semigroup Entered where
  a <> b = Entered {new = a.new <> b.new, joined = a.joined <> b.joined}

instance Monoid Entered where
  mempty = Entered {new = [], joined = []}

-- | Whether no key entered.
noneEntered :: Entered -> Bool
noneEntered entered = null entered.new && null entered.joined

-- | The window after uses of addresses: each key paid by a wallet
-- transaction counts as a use of every address that has it, but a key
-- that addresses with different scripts share ('sharedAmong'). @u@ of
-- each chain moves as far as its used indexes reach by steps of at most
-- the gap; a chain whose end falls short of @u@ + lookahead grows by
-- whole steps of 'growth'.
noteUses :: Window -> [AddressKey] -> Grown
noteUses window keys = foldl' grow Grown {window = window {chains = advanced}, moved, entered = mempty} [0 .. V.length advanced - 1]
  where
    settings = window.settings
    owners = [owner | key <- keys, not (isShared window key), owner <- ownersOf window key]
    uses = foldl' (\acc (chain, index) -> IntSet.insert (index * width + chain) acc) IntSet.empty owners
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
          added = (acc.window.sources V.! chain) (state.end + 1) (end' - state.end)
          (fresh, known) = partition (not . isWatched acc.window) (nubOrd (map snd added))
          window' = (addKeys chain added acc.window) {chains = acc.window.chains V.// [(chain, state {end = end'})]}
          (shared, joined) = partition (isShared window') known
       in if short <= 0 then acc else Grown {window = withoutFarUses window' shared, moved = acc.moved, entered = acc.entered <> Entered {new = fresh, joined}}

-- | A window whose chains forget the far uses of the addresses of keys:
-- of keys that addresses with different scripts came to share, which
-- count for no use from then on. An index of a chain has one key, so its
-- far use came from that key.
withoutFarUses :: Window -> [AddressKey] -> Window
withoutFarUses window keys = window {chains = V.imap forget window.chains}
  where
    dropped = [(chain, index) | key <- keys, (chain, index) <- ownersOf window key]
    forget chain state = state {far = foldr IntSet.delete state.far [index | (c, index) <- dropped, c == chain]}
