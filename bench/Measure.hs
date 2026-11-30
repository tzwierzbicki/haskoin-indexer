-- | What the benchmarks share: the lines that they print, the time of an
-- action, the memory and the reads of the process as the system counts
-- them, and a size of the command line.
module Measure
  ( line,
    seconds,
    timed,
    statusBytes,
    meminfoBytes,
    bytesReadSoFar,
    sizeBytes,
  )
where

import Data.Char (isDigit)
import GHC.Clock (getMonotonicTime)
import System.Exit (die)
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | A line of a name and a number.
line :: (Integral a) => String -> a -> IO ()
line name value = printf "%s: %d\n" name (toInteger value)

-- | A line of a name and a time.
seconds :: String -> Double -> IO ()
seconds name = printf "%s: %.2f\n" name

-- | The result of an action and the time it took, in seconds.
timed :: IO a -> IO (a, Double)
timed action = do
  start <- getMonotonicTime
  result <- action
  end <- getMonotonicTime
  pure (result, end - start)

-- | A size of @\/proc\/self\/status@, such as @VmHWM@, in bytes.
statusBytes :: String -> IO Int
statusBytes = kibField "/proc/self/status"

-- | The bytes that the process read so far, from files and from anything
-- else: @rchar@ of @\/proc\/self\/io@. For the account of what a run
-- reads from the files of a node.
bytesReadSoFar :: IO Int
bytesReadSoFar = do
  content <- readFile "/proc/self/io"
  case [value | ["rchar:", value] <- map words (lines content)] of
    value : _ | Just bytes <- readMaybe value -> pure bytes
    _ -> die "/proc/self/io has no rchar"

-- | A size of @\/proc\/meminfo@, such as @MemAvailable@, in bytes.
meminfoBytes :: String -> IO Int
meminfoBytes = kibField "/proc/meminfo"

-- | The field of a file of @\/proc@ that gives a size in kB, which are
-- KiB: @VmHWM:   1234 kB@.
kibField :: FilePath -> String -> IO Int
kibField file name = do
  content <- readFile file
  case [value | field : value : _ <- map words (lines content), field == name <> ":"] of
    value : _ | Just kib <- readMaybe value -> pure (kib * 1024)
    _ -> die (file <> " has no " <> name)

-- | A size in bytes, or in MiB or GiB with the suffix M or G.
sizeBytes :: String -> Maybe Int
sizeBytes size = case span isDigit size of
  (digits, suffix) -> (*) <$> readMaybe digits <*> lookup suffix [("", 1), ("M", 2 ^ (20 :: Int)), ("G", 2 ^ (30 :: Int))]
