-- | A command line of the program, read as the program reads it, for the
-- specs of what the options ask.
module Haskoin.Indexer.CommandLine (readLine) where

import Haskoin.Indexer.Options (Options, parser)
import Options.Applicative (ParserResult (..), defaultPrefs, execParserPure, info, renderFailure)

-- | The options of a command line, or the first line of the error that
-- the program would print.
readLine :: [String] -> Either String Options
readLine arguments = case execParserPure defaultPrefs (info parser mempty) arguments of
  Success options -> Right options
  Failure failure -> Left (takeWhile (/= '\n') (fst (renderFailure failure "haskoin-indexer")))
  CompletionInvoked _ -> Left "completion"
