-- | The lines of the program, in both modes: what it says, warns, logs
-- and asks, and how it ends on a failure.
--
-- No line of the program ever stops what the program does ('written'): a
-- line that its output refuses is lost, and one that its output does not
-- take within a second is given up. The lines of the start, the build, the
-- first sync, the download and the stop go to the standard output
-- ('say'), the warnings and the message of a failure to the standard
-- error ('warn', 'failWith'), and what happens while the indexer serves
-- to the log, on the standard error too ('logLine'). So on an output whose
-- reader has ended, as after @| tee@ that the same Ctrl-C stopped, the
-- stop goes on, its node included, prints no error, and the program ends
-- with the code 0. With a log that nobody reads, the indexer follows its
-- node, starts it again when it ends, and answers the requests that write
-- a line; a failure of the follower still stops the server, with the code
-- 1. On an output that a reader does not read, as a full pipe, a line is
-- given up after a second, and the end of the process waits for the
-- reader, after the node has stopped.
module Lines
  ( say,
    warn,
    failWith,
    askLine,
    ask,
    stoppingThen,
    Log,
    newLog,
    logLine,
  )
where

import Control.Concurrent (MVar, modifyMVar_, newMVar)
import Control.Exception (try)
import Control.Monad (void)
import Data.Functor ((<&>))
import GHC.Clock (getMonotonicTime)
import GHC.IO.Exception (IOException)
import System.Exit (exitFailure)
import System.IO (hFlush, hPutStrLn, stderr, stdout)
import System.IO.Error (catchIOError)
import System.Timeout (timeout)

-- | Writes a line of the program on the standard output: its start, its
-- build, its first sync, the download of its node, its stop. The line is
-- given up when the output does not take it ('written'), and the program
-- goes on.
say :: String -> IO ()
say = void . written . putStrLn

-- | Writes a line on the standard error outside the log of the server, as
-- a warning of the start or the message of a failure, given up as 'say'
-- gives a line up.
warn :: String -> IO ()
warn = void . written . hPutStrLn stderr

-- | Ends the program with a message on the standard error ('warn'): the
-- node, if any, then stops, whatever the message does.
failWith :: String -> IO a
failWith message = warn message >> exitFailure

-- | Asks a question on the standard output, and reads the answer on the
-- same line: 'Nothing' when the input ends before an answer, or when the
-- output does not take the question ('written').
askLine :: String -> IO (Maybe String)
askLine text = do
  -- A question that cannot be shown gets no answer
  shown <- written (putStr text >> hFlush stdout)
  if shown /= Written then pure Nothing else (Just <$> getLine) `catchIOError` const (pure Nothing)

-- | Asks a question whose answer is a no when none comes.
ask :: String -> IO String
ask text = maybe "" id <$> askLine text

-- | Says that a signal stops the program, then stops it with an action,
-- which the line never holds back ('say'): on a standard output whose
-- reader had ended, the line threw, and the program went on serving with
-- no signal left to stop it.
stoppingThen :: IO () -> IO ()
stoppingThen action = say "Stopping." >> action

-- | What became of a line that the program wrote.
data Written
  = -- | the output took it
    Written
  | -- | the output took nothing for a second
    GivenUp
  | -- | the output refused it
    Failed
  deriving (Eq)

-- | Writes on an output, one second at most, and gives up what the output
-- does not take: no line of the program ever stops what the program does,
-- as its stop, its node, the follower of the chain, a request or the
-- build. A line is information for a reader, and a reader that left or
-- sleeps must not stop the indexer, nor leave half of it running.
--
-- An output whose reader has ended, or that is closed, refuses a write at
-- once: GHC ignores SIGPIPE, so the write fails with EPIPE, or EBADF. The
-- line is lost. On an output that takes nothing, as a full pipe whose
-- reader sleeps, the write waits: it is given up after a second. In the
-- runs, the lines of a stop given up so came out once the reader read
-- again, and a line of the log given up was lost; the end of the process
-- waited for the reader. Only the failures of the write itself are
-- caught: any other failure is seen.
written :: IO () -> IO Written
written write =
  try (timeout 1000000 write) <&> \case
    Right (Just ()) -> Written
    Right Nothing -> GivenUp
    Left (_ :: IOException) -> Failed

-- | The log of the server, on the standard error: what the follower, the
-- watch of the node and the requests say while the indexer serves. It
-- holds the time until which it gives its lines up ('logLine').
newtype Log = Log (MVar Double)

-- | A log that writes its lines.
newLog :: IO Log
newLog = Log <$> newMVar 0

-- | Writes a line in the log, one line at a time, as 'written' writes a
-- line: a log that cannot be written never stops the follower, the watch
-- of the node or a request. A failure of the follower still closes the
-- server, whatever its line does.
--
-- Once the output has taken nothing for a second, the log gives its lines
-- up at once for 'quietSeconds', then tries again. Else, while the reader
-- sleeps, each line would hold the thread that writes it for a second,
-- and each thread that waits for its turn after it: a burst of lines, as
-- the blocks of a reorganisation, would hold the follower that many
-- seconds. So a reader that sleeps costs a writer one second every
-- 'quietSeconds' at most, and the lines of those seconds are lost. A
-- broken output refuses each line at once, for the cost of a write.
logLine :: Log -> String -> IO ()
logLine (Log quiet) line = modifyMVar_ quiet $ \until' -> do
  now <- getMonotonicTime
  if now < until'
    then pure until'
    else
      written (hPutStrLn stderr line) <&> \case
        GivenUp -> now + quietSeconds
        _ -> until'

-- | The seconds for which the log gives its lines up after one that the
-- output did not take: see 'logLine'.
quietSeconds :: Double
quietSeconds = 10
