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
module Haskoin.Indexer.Exceptions
  ( trySync,
  )
where

import Control.Exception (SomeAsyncException, SomeException, fromException, throwIO, try)

-- | An action, or the exception that it threw, unless the exception came
-- from another thread: a stop is not caught.
trySync :: IO a -> IO (Either SomeException a)
trySync action =
  try action >>= \case
    Left e | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
    other -> pure other
