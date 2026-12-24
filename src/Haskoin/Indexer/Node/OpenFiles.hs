{-# LANGUAGE CApiFFI #-}
{-# LANGUAGE MagicHash #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE UnboxedTuples #-}

-- |
-- Module      : Haskoin.Indexer.Node.OpenFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The files of the node kept open between reads at a place, so many at
-- most: "Haskoin.Indexer.Node.BlocksFolder" reads a block or undo record
-- through them.
--
-- == The problem
--
-- A full transaction reads 4 to 5 places of the node's files, and 100 of
-- them about 500. A read opened its file by its name, asked its size and
-- closed it: on testnet4 and on mainnet, warm, 2.6 µs a read, of which
-- the opening and the closing took 1.7 µs and the name of the file 0.7
-- µs, where the read itself took 0.45 µs (2026-12-05).
--
-- == The design
--
-- A file is opened by its name once, and its descriptor kept for the
-- next reads. A node has thousands of files, two for each 128 MB of
-- blocks: 11,800 for mainnet in 2026. A process may open only so many,
-- so the count of files kept is bounded ('keptBound'), and a file is let
-- go when another must be kept: of 8 drawn at random, the one read the
-- longest ago. A file in use by a read is never let go: a descriptor that
-- is closed while another thread reads it could be given by the system to
-- another file at once. The answers read the files at random: a bound of
-- 1,024 files kept saved only 3 opens of 10 on mainnet. So the process
-- raises its limit, as the first build does, and the bound is a quarter
-- of it: the whole node, on most systems.
--
-- The system holds the descriptors of a process in a table that it makes
-- twice as large when a descriptor gets a number past its end: at 64,
-- 128, 256 and so on. In a process of several threads, the system then
-- waits until no processor may still read the old table, and so do the
-- threads that open a file meanwhile: 5 to 7 ms at each step on mainnet,
-- 8 steps to keep the whole node, which made the first answers of a
-- process up to 40 ms slower (2026-12-05). So the table is made large
-- enough for the bound once, when the files are first kept
-- ('newOpenFiles'), for 8 to 16 bytes of the kernel a file of the bound.
--
-- == A file deleted or replaced
--
-- The node only appends to its files, also in a reorganisation, whose
-- blocks go at the end of its last files: a descriptor kept open reads
-- the same bytes as a file opened again by its name. A file that the
-- node writes again in place, as a reindex does its undo files, is the
-- same file, whose new bytes the descriptor reads. The only change that a
-- kept descriptor would not see is a name that names another file: a file
-- deleted, by a node that prunes, or replaced by another. Its descriptor
-- keeps reading the old bytes, and keeps them on the drive. The system
-- says so in the count of names of the file, which 'withOpenFile' asks at
-- each read, with its size: a file with none is let go once no read uses
-- it, and the read opens the name again, which fails as before when the
-- file is gone. The readers in Haskell read so, and the follower of the
-- chain needs it: it takes a place from the new file, by its name, and
-- must not read it in the old one.
--
-- The question costs a call of the system: 0.18 µs, beside 0.45 µs for a
-- warm read of 300 bytes. The kernel that answers the settled transactions
-- in memory ("Haskoin.Indexer.Kernel.Fetch") does not need it
-- ('withOpenFileUnasked'). It needs no size: the memory that it takes has
-- a bound, and a read that comes back short proves nothing. It gives a
-- transaction only when its bytes hash to the id asked, and its undo
-- entries only when they have the checksum of the index. So the bytes of
-- a file deleted or replaced since give the same right answer, or none,
-- and the readers in Haskell then ask the system. Only the witness of a
-- transaction is under neither check: it is then that of the old file. No
-- size is remembered, and no rule depends on the time since the last
-- question: on mainnet 100 transactions touch 200 files, and such a rule
-- would nearly always ask.
--
-- A sweep lets go the files without a name that no read asks about: 32
-- of the files kept, 16 times a second at most, at a read. So a deleted
-- file leaves the drive, and the kernel no longer reads it, after 23
-- seconds of reads at most on mainnet. A file that has a second name, a
-- hard link made by another program, still has a name when the node
-- deletes it, and so does a file in a folder that was moved: the indexer
-- then reads its old bytes.
--
-- == Reads at once
--
-- A read of a kept file takes no lock and builds no value that another
-- read evaluates: it reads the map of the kept files, an evaluated value,
-- and counts itself among the users of its file in one atomic word. A
-- first version kept the files in stripes, each a map changed with
-- 'atomicModifyIORef\'' at each read: on testnet4, where most reads go to
-- the last few files, the sync of a wallet lost 4 to 13 % of its answers
-- with 4 to 64 clients, with cores idle; a read that was pre-empted while
-- it computed the new map left a black hole there, which blocked every
-- other read of the stripe. Without a lock, on testnet4, full
-- transactions get 22 to 48 % more answers than with an opening at each
-- read, and the sync of a wallet 5 to 18 %, with 1 to 16 clients
-- (2026-12-05; the numbers in @docs\/design\/cost-of-questions.md@).
--
-- Only a read that opens its file takes a lock ('MVar'), to change the
-- map, and only when no other read holds it: else it reads through its
-- own descriptor, which it closes after, and a later read keeps the
-- file. A read that waited for the lock waited for long: a thread woken
-- from an 'MVar' runs only when the thread that runs on its core stops,
-- and threads that read kept files stop seldom, since a read of a kept
-- file makes no call that hands the core over. With 64 threads that ask
-- single transactions of mainnet in a new process, which opens the
-- 11,650 files of the node, the questions waited 10 to 14 ms at their
-- 99th centile in 10 runs of 13 then, and 0.1 to 1.3 ms in 4 runs since
-- (2026-12-05).
--
-- The word of a kept file says whether it is kept, let go or closed, and
-- how many reads use it. Each change of the word is a pure function of
-- the word before ('changeWord'), made atomic by a compare-and-swap. A
-- read that finds the file let go, in a map that was out of date, changes
-- nothing: the count of users of a file let go only falls, and exactly one
-- change closes the descriptor, the one that takes its last user away, or
-- that lets it go with none. The word once added 2 for a read and 1 for
-- the letting go, and closed at 1: a read that found the file closed
-- already brought the word from 1 to 3 and back to 1, and closed a second
-- time a number that the system may have given to another file.
module Haskoin.Indexer.Node.OpenFiles
  ( -- * Files kept open
    OpenFiles,
    newOpenFiles,
    keptBound,
    raiseOpenFiles,
    withOpenFile,
    withOpenFileUnasked,

    -- * The choices, as pure functions
    oldestUnused,
    Change (..),
    changeWord,
  )
where

import Control.Concurrent.MVar (MVar, newMVar, putMVar, tryTakeMVar, withMVar)
import Control.Exception (IOException, bracket, finally, onException, throwIO, try)
import Control.Monad (forM, forM_, unless, void, when)
import Data.Bits (shiftR, testBit, xor)
import Data.Int (Int64)
import Data.IORef (IORef, mkWeakIORef, newIORef, readIORef, writeIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Word (Word64)
import Foreign.C.Error (throwErrnoIfMinus1)
import Foreign.C.Types (CInt (..))
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Exts (Int (..), MutableByteArray#, RealWorld, atomicReadIntArray#, casIntArray#, isTrue#, newByteArray#, readIntArray#, sameMutableByteArray#, writeIntArray#, (==#))
import GHC.IO (IO (..))
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Resource (Resource (ResourceOpenFiles), ResourceLimit (..), ResourceLimits (..), getResourceLimit, setResourceLimit)
import System.Posix.Types (Fd (..))

-- | The files kept open.
data OpenFiles = OpenFiles
  { -- | the files kept: an evaluated value, which only a holder of
    -- 'changing' replaces
    kept :: !(IORef Kepts),
    changing :: !(MVar ()),
    -- | the most files kept
    bound :: !Int,
    -- | the time of the last sweep, and the key from which the next one
    -- looks
    swept :: !(IORef Sweep)
  }

-- | The time of the last sweep, in nanoseconds, and the key from which
-- the next one looks ('sweepIfDue').
data Sweep = Sweep !Word64 !Int

-- | The files kept, by their key, and their count: 'IntMap.size' would
-- walk the whole map at each opening.
data Kepts = Kepts {count :: !Int, byKey :: !(IntMap Kept)}

-- | A file kept open, with its word of users, a t'Cell'.
data Kept = Kept {descriptor :: !Fd, cell :: !Cell}

-- | Two words: the word of users of a kept file, which only 'changeWord'
-- changes; and when a read last took the file, in nanoseconds.
data Cell = Cell (MutableByteArray# RealWorld)

-- | The cell of a file just kept, with one user, the read that opened it,
-- taken now.
newCell :: Word64 -> IO Cell
newCell used = IO $ \s -> case newByteArray# 16# s of
  (# s1, bytes #) -> case writeIntArray# bytes 0# 2# s1 of
    s2 -> case writeIntArray# bytes 1# (unI (fromIntegral used)) s2 of
      s3 -> (# s3, Cell bytes #)
  where
    unI (I# i) = i

-- | Whether two cells are the same, and so the same entry kept: the
-- number of a descriptor may name a file opened again after another
-- closed.
sameCell :: Cell -> Cell -> Bool
sameCell (Cell one) (Cell other) = isTrue# (sameMutableByteArray# one other)

-- | Makes a change of the word of a cell, atomically, and gives what
-- 'changeWord' says that the party must do. The word is read, then
-- swapped for the new one if no other party changed it meanwhile, else
-- read again.
change :: Cell -> Change -> IO Bool
change (Cell bytes) what = IO loop
  where
    loop s = case atomicReadIntArray# bytes 0# s of
      (# s1, old #) -> case changeWord what (I# old) of
        (I# new, act)
          -- A read refused leaves the word as it read it
          | isTrue# (new ==# old) -> (# s1, act #)
          | otherwise -> case casIntArray# bytes 0# old new s1 of
              (# s2, seen #)
                | isTrue# (seen ==# old) -> (# s2, act #)
                | otherwise -> loop s2

-- | Notes when a read took the file. Reads that take it at once may
-- write in any order: the time is only for the choice of a file to let
-- go.
touchCell :: Cell -> Word64 -> IO ()
touchCell (Cell bytes) used = IO $ \s -> case fromIntegral used of
  I# at -> (# writeIntArray# bytes 1# at s, () #)

-- | The word of users and the time of the last read.
readCell :: Cell -> IO (Int, Word64)
readCell (Cell bytes) = IO $ \s -> case readIntArray# bytes 0# s of
  (# s1, state #) -> case readIntArray# bytes 1# s1 of
    (# s2, used #) -> (# s2, (I# state, fromIntegral (I# used)) #)

-- | A change of the word of users of a kept file.
data Change
  = -- | a read asks to use the file
    Enter
  | -- | a read gives back the file that it used
    Leave
  | -- | the file is let go, taken out of the map of the files kept
    Retire
  deriving (Eq, Show)

-- | The word of users of a kept file after a change, and what the party
-- that made it must do: use the file, after 'Enter', or close it, after
-- 'Leave' or 'Retire'. A word is one of three kinds:
--
-- * twice the count of the reads that use the file, while it is kept;
--
-- * that plus 1, once it is let go, while reads still use it;
--
-- * -1, once it is closed.
--
-- A read that finds the file let go or closed is refused, and opens the
-- file by its name: it changes nothing. So the count of users of a file
-- let go only falls, and one change only closes the file: the one that
-- takes its last user away, or that lets it go with none. A file let go
-- already stays as it is.
changeWord :: Change -> Int -> (Int, Bool)
changeWord what word = case what of
  Enter
    | even word -> (word + 2, True)
    | otherwise -> (word, False)
  Leave
    | word == 3 -> (closed, True)
    | otherwise -> (word - 2, False)
  Retire
    | word == 0 -> (closed, True)
    | odd word -> (word, False)
    | otherwise -> (word + 1, False)
  where
    closed = -1

-- | Files kept open, so many at most. They are closed once nothing holds
-- them any more, as a 'System.IO.Handle' is: a folder opened for a while,
-- such as by a test or by a first build before the server starts, holds
-- no descriptor after it. The table of the descriptors of the process is
-- made large enough for the bound now: the module head says why.
newOpenFiles :: Int -> IO OpenFiles
newOpenFiles bound = do
  makeRoomFor bound
  kept <- newIORef (Kepts 0 IntMap.empty)
  changing <- newMVar ()
  swept <- newIORef (Sweep 0 0)
  -- A read holds this reference until it has given its descriptor back,
  -- since it may take the file again after ('withOpenFile')
  _ <- mkWeakIORef kept (readIORef kept >>= mapM_ (closeFd . (.descriptor)) . (.byKey))
  pure OpenFiles {kept, changing, bound = max 1 bound, swept}

-- | Makes the table of the descriptors of the process large enough for
-- numbers up to a count, at once, instead of in steps at the first reads
-- (the module head). A copy of a descriptor numbered @count - 1@ or more
-- makes the system grow the table to hold it, which it never shrinks;
-- the copy is closed at once. A system that refuses leaves the table as
-- it was: the reads then pay for its steps, as before.
makeRoomFor :: Int -> IO ()
makeRoomFor count =
  void . try @IOException . bracket (openFd "/dev/null" ReadOnly defaultFileFlags) closeFd $ \(Fd source) -> do
    copy <- c_fcntl source dupCloseOnExec (fromIntegral count - 1)
    when (copy >= 0) (closeFd (Fd copy))

foreign import capi unsafe "fcntl.h fcntl" c_fcntl :: CInt -> CInt -> CInt -> IO CInt

foreign import capi "fcntl.h value F_DUPFD_CLOEXEC" dupCloseOnExec :: CInt

-- | How many files of the node to keep open: a quarter of the files that
-- the system lets the process open, once it has raised its limit
-- ('raiseOpenFiles'), from 16 to 65,536. The other three quarters stay
-- for the files of the index, which a fold or a join may hold twice, and
-- for the connections of the clients. Most systems let a process raise
-- its limit to 524,288 files, or more, and keep the whole node, whose
-- files take some hundreds of bytes of the kernel each. A system that
-- keeps it at 1,024 keeps 256 files.
keptBound :: IO Int
keptBound = max 16 . min 65536 . (`div` 4) <$> raiseOpenFiles

-- | Raises the limit of the open files of the process to the most that
-- the system allows it, and gives that limit: for the files of the node
-- kept open ('keptBound'), and for the buckets of the first build
-- ('Haskoin.Indexer.Build.ScanPlan.openFiles'). The usual limit of 1,024
-- is one that a process may raise by itself, to its hard limit. A limit
-- that the system does not tell is given as 1,024.
raiseOpenFiles :: IO Int
raiseOpenFiles = do
  limits <- getResourceLimit ResourceOpenFiles
  -- A system that refuses leaves the limit as it was
  _ <- try (setResourceLimit ResourceOpenFiles limits {softLimit = limits.hardLimit}) :: IO (Either IOException ())
  count . (.softLimit) <$> getResourceLimit ResourceOpenFiles
  where
    count = \case
      ResourceLimit files -> fromIntegral (min files 1000000000)
      ResourceLimitInfinity -> 1000000000
      ResourceLimitUnknown -> 1024

-- | Runs an action on the file of a key, open for reading, with its size
-- now, which the system is asked: a kept descriptor whose file still has a
-- name, or the file opened by its name, then kept when the bound allows.
-- The action must not close the descriptor. A file that cannot be opened
-- throws the 'IOError' of the system, as an opening by its name always did.
withOpenFile :: OpenFiles -> Int -> FilePath -> (Fd -> Int -> IO a) -> IO a
withOpenFile files key path action =
  taking files key path asked >>= maybe (withOpenFile files key path action) pure
  where
    asked descriptor before = do
      state <- try (stateOf descriptor)
      case before of
        Just entry | not (stillNamed state) -> Nothing <$ letGo files key entry
        _ -> either throwIO (fmap Just . action descriptor . (.size)) state

-- | 'withOpenFile' without the question to the system: the file may have
-- lost its name since a sweep looked at it, and its size is not told. Only
-- for an action that proves the bytes that it reads, and whose caller reads
-- again through 'withOpenFile' when they are not proven (the module head).
withOpenFileUnasked :: OpenFiles -> Int -> FilePath -> (Fd -> IO a) -> IO a
withOpenFileUnasked files key path action = taking files key path (\descriptor _ -> action descriptor)

-- | A file that a read uses.
data Taken
  = -- | one that was kept before the read
    Before !Kept
  | -- | one that the read opened, with its entry if it is now kept
    Opened !Fd !(Maybe Kept)

-- | Runs an action on the descriptor of the file of a key, with its entry
-- when the file was kept before this read.
taking :: OpenFiles -> Int -> FilePath -> (Fd -> Maybe Kept -> IO a) -> IO a
taking files key path action = do
  now <- getMonotonicTimeNSec
  sweepIfDue files now
  bracket (acquire now) release $ \case
    Before entry -> action entry.descriptor (Just entry)
    Opened descriptor _ -> action descriptor Nothing
  where
    acquire now = takeKept files now key >>= maybe (open now) (pure . Before)
    open now = do
      descriptor <- openFd path ReadOnly defaultFileFlags
      Opened descriptor <$> keepOpened files now key descriptor `onException` closeFd descriptor
    release = \case
      Before entry -> giveBack entry
      Opened descriptor kept -> maybe (closeFd descriptor) giveBack kept

-- | What the system says of an open file.
data State = State
  { -- | whether a name names the file: not one that was deleted
    named :: !Bool,
    size :: !Int
  }

-- | Asks the system for the state of an open file. The accessors of
-- 'System.Posix.Files.FileStatus' cost more than the call itself: the
-- header of the C file has the measure.
stateOf :: Fd -> IO State
stateOf (Fd descriptor) = do
  state <- throwErrnoIfMinus1 "fstat" (c_state descriptor)
  pure State {named = testBit state 0, size = fromIntegral (state `shiftR` 1)}

-- | Whether a name still names a file, from what the system said of it. A
-- file that the system no longer knows, as after its deletion on a file
-- system over a network, has none.
stillNamed :: Either IOException State -> Bool
stillNamed = either (const False) (.named)

foreign import ccall unsafe "haskoin_indexer_open_file_state" c_state :: CInt -> IO Int64

-- | The kept entry of a key, which the read then uses: 'Nothing' when no
-- file of the key is kept, or when it is let go. The map may be out of
-- date: the word of the entry says.
takeKept :: OpenFiles -> Word64 -> Int -> IO (Maybe Kept)
takeKept files now key =
  IntMap.lookup key . (.byKey) <$> readIORef files.kept >>= \case
    Nothing -> pure Nothing
    Just entry -> do
      entered <- change entry.cell Enter
      if entered then Just entry <$ touchCell entry.cell now else pure Nothing

-- | A read gives back a kept entry; the last one closes a file let go
-- ('changeWord').
giveBack :: Kept -> IO ()
giveBack = closingAfter Leave

-- | Makes a change of the word of an entry, and closes its descriptor
-- when the change says so: once only.
closingAfter :: Change -> Kept -> IO ()
closingAfter what entry = do
  closes <- change entry.cell what
  when closes (closeFd entry.descriptor)

-- | Keeps a descriptor just opened for a read, which uses it, and gives
-- its entry: when the bound has room, or when a file that no read uses
-- can be let go for it, and when no other read is changing the map (the
-- module head). A key kept already by another read keeps its descriptor.
--
-- The file let go is the one read the longest ago that no read uses
-- among 8 kept files drawn at random, not among all of them: at the
-- bound, nearly every opening lets a file go, and a look at every file,
-- under the lock, gave one client 91 to 189 questions of 100 transactions
-- a second on mainnet with a bound of 1,024, where 8 files drawn give 568
-- to 580 (2026-12-05).
keepOpened :: OpenFiles -> Word64 -> Int -> Fd -> IO (Maybe Kept)
keepOpened files now key descriptor = bracket (tryTakeMVar files.changing) (mapM_ (putMVar files.changing)) $ \case
  Nothing -> pure Nothing
  Just () -> keepWithLock files now key descriptor

-- | 'keepOpened', by the read that holds the lock.
keepWithLock :: OpenFiles -> Word64 -> Int -> Fd -> IO (Maybe Kept)
keepWithLock files now key descriptor = do
  Kepts {count, byKey} <- readIORef files.kept
  room <-
    if IntMap.member key byKey
      then pure Nothing
      else
        if count < files.bound
          then pure (Just (count, byKey))
          else do
            states <- forM (drawn now byKey) $ \(other, entry) -> (\(state, used) -> (other, state, used)) <$> readCell entry.cell
            forM (oldestUnused states) $ \oldest -> (count - 1, IntMap.delete oldest byKey) <$ retire (byKey IntMap.! oldest)
  forM room $ \(others, entries) -> do
    cell <- newCell now
    let entry = Kept {descriptor, cell}
    writeIORef files.kept $! Kepts (others + 1) (IntMap.insert key entry entries)
    pure entry

-- | 8 entries of a map drawn at random, some maybe twice: those at or
-- after 8 keys that a seed spreads over the range of the keys.
drawn :: Word64 -> IntMap a -> [(Int, a)]
drawn seed entries = case IntMap.lookupMax entries of
  Nothing -> []
  Just (largest, _) ->
    [ found
    | step <- [1 .. 8],
      let at = mix (seed + step * 0x9e3779b97f4a7c15),
      Just found <- [IntMap.lookupGE (fromIntegral (at `mod` (fromIntegral largest + 1))) entries]
    ]
  where
    -- The output function of SplitMix64
    mix z0 =
      let z1 = (z0 `xor` (z0 `shiftR` 30)) * 0xbf58476d1ce4e5b9
          z2 = (z1 `xor` (z1 `shiftR` 27)) * 0x94d049bb133111eb
       in z2 `xor` (z2 `shiftR` 31)

-- | The key of the file read the longest ago that no read uses, among
-- keys with their word of users and the time of their last read.
oldestUnused :: [(Int, Int, Word64)] -> Maybe Int
oldestUnused files = fst <$> foldl' older Nothing [(key, used) | (key, state, used) <- files, state == 0]
  where
    older best this = case best of
      Just kept | snd kept <= snd this -> best
      _ -> Just this

-- | Lets a kept file go, taken out of the map already: closed now when
-- no read uses it, or by the last read that does ('changeWord').
retire :: Kept -> IO ()
retire = closingAfter Retire

-- | Lets the kept file of a key go, if it is this entry still: its name
-- named no file at a read.
letGo :: OpenFiles -> Int -> Kept -> IO ()
letGo files key entry = withMVar files.changing $ \_ -> do
  Kepts {count, byKey} <- readIORef files.kept
  case IntMap.lookup key byKey of
    Just current
      | sameCell current.cell entry.cell -> do
          writeIORef files.kept $! Kepts (count - 1) (IntMap.delete key byKey)
          retire current
    _ -> pure ()

-- | The time between two sweeps, in nanoseconds: a sixteenth of a
-- second.
sweepEvery :: Word64
sweepEvery = 62500000

-- | The most files that one sweep looks at.
sweepCount :: Int
sweepCount = 32

-- | Looks, given the time, 16 times a second at most, at the next 32 files kept, in the
-- order of their keys, and lets go those whose name names another file
-- now, or none: 512 files a second, the 11,800 of mainnet within 23
-- seconds of reads. The read that finds a sweep due pays for it: a sweep
-- of a sixteenth of the files once a second cost that read 0.6 to 1.8 ms
-- on mainnet, where 32 files cost nothing that shows: 0.14 to 0.36 ms,
-- as a read after a pause took before the files were kept (2026-12-05).
-- The state is read and written whole, never
-- changed in place, so that no read meets a value under evaluation; two
-- reads that find a sweep due at once both sweep, which is harmless.
sweepIfDue :: OpenFiles -> Word64 -> IO ()
sweepIfDue files now = do
  Sweep last' from <- readIORef files.swept
  when (now - last' >= sweepEvery) $ do
    entries <- (.byKey) <$> readIORef files.kept
    let next = take sweepCount (IntMap.toAscList (snd (IntMap.split (from - 1) entries)))
        -- After the last key, the next sweep starts again from the first
        from' = case drop (sweepCount - 1) next of
          (key, _) : _ -> key + 1
          [] -> 0
    writeIORef files.swept $! Sweep now from'
    forM_ next $ \(key, entry) -> do
      -- The sweep uses the file as a read does, so that its descriptor
      -- stays open, and its number names it, while the system is asked
      entered <- change entry.cell Enter
      when entered $ do
        state <- try (stateOf entry.descriptor) `finally` giveBack entry
        unless (stillNamed state) (letGo files key entry)
