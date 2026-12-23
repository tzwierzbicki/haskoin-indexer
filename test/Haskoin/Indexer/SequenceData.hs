{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The ZeroMQ messages that a regtest node published, as
-- @test\/data\/sequence\/README.md@ (Bitcoin Core, channel @sequence@) and
-- @test\/data\/bch-notify\/README.md@ (Bitcoin Cash Node, every topic) say
-- they were recorded. This module only loads them: the body stays the hex
-- that the recorder wrote.
module Haskoin.Indexer.SequenceData
  ( Recorded (..),
    loadRecorded,
    loadRecordedIn,
  )
where

import Data.ByteString.Char8 qualified as C
import Data.Bytewise.Json (FromJSON (..), eitherDecodeStrict, withObject, (.:), (.:?))
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Word (Word32)

-- | A message as the recorder wrote it.
data Recorded = Recorded
  { -- | its topic, such as @sequence@ or @hashtx@
    topic :: Text,
    -- | its body, in hex
    body :: Text,
    counter :: Word32
  }
  deriving (Eq, Show)

-- | A line of the recording: a message, or the line of the subscription.
newtype Line = Line (Maybe Recorded)

instance FromJSON Line where
  parseJSON = withObject "line" $ \line -> do
    body <- line .:? "body"
    case body of
      Nothing -> pure (Line Nothing)
      Just hex -> (\topic counter -> Line (Just Recorded {topic, body = hex, counter})) <$> line .: "topic" <*> line .: "counter"

-- | The messages of the recording of the channel @sequence@, in the order
-- in which they came.
loadRecorded :: IO [Recorded]
loadRecorded = loadRecordedIn "test/data/sequence"

-- | The messages of the recording of a folder of @test\/data@, in the
-- order in which they came.
loadRecordedIn :: FilePath -> IO [Recorded]
loadRecordedIn folder = do
  content <- C.readFile (folder <> "/messages.jsonl")
  catMaybes <$> mapM (either fail (\(Line message) -> pure message) . eitherDecodeStrict) (C.lines content)
