-- |
-- Module      : Haskoin.Indexer.Exceptions
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The failures that the program catches, apart from the stops that it
-- must let through.
--
-- A stop of the program, on Ctrl-C or SIGTERM, comes to the thread that
-- runs as an exception thrown from another thread. A @try@ that catches
-- every exception, around a step that can fail, also takes that stop for
-- a failure of the step: the program then reports a failure where the
-- user asked it to stop, and may go on. 'trySync' catches the step's own
-- failures only. A step that cannot fail but by input\/output catches
-- 'Control.Exception.IOException' instead.
--
-- A close that fails, in a list of closes, must not leave open the files
-- after it: 'closeEach' runs them all. It does not run a failed close
-- again: Linux releases the descriptor even when its close fails, and a
-- second close could close a file that another thread opened under the
-- same number meanwhile.
--
-- The closes after an action run also when the action fails, as in a
-- @finally@; but a close that fails then must not hide the action's
-- failure, which says what went wrong: 'finallyEach'.
module Haskoin.Indexer.Exceptions
  ( trySync,
    closeEach,
    finallyEach,
  )
where

import Control.Exception (SomeAsyncException, SomeException, fromException, mask, throwIO, try)

-- | An action, or the exception that it threw, unless the exception came
-- from another thread: a stop is not caught.
trySync :: IO a -> IO (Either SomeException a)
trySync action =
  try action >>= \case
    Left e | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
    other -> pure other

-- | Runs each close of a list, once, also after a close that threw, then
-- throws the failure of the first that threw. A stop from another thread
-- goes through at once ('trySync').
closeEach :: [IO ()] -> IO ()
closeEach closes =
  mapM trySync closes >>= \outcomes -> case [failure | Left failure <- outcomes] of
    first : _ -> throwIO first
    [] -> pure ()

-- | Runs an action, then each close of a list ('closeEach'), also when the
-- action threw, a stop included. The action's failure is thrown after the
-- closes, whatever they did; the failure of a close only after an action
-- that did not fail.
finallyEach :: IO a -> [IO ()] -> IO a
finallyEach action closes =
  mask $ \restore ->
    try (restore action) >>= \case
      Left (failure :: SomeException) -> trySync (closeEach closes) >> throwIO failure
      Right value -> value <$ closeEach closes
