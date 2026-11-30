{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The messages that a regtest node published on its channel @sequence@,
-- as @test\/data\/sequence\/README.md@ says they were recorded. This
-- module only loads them: the body stays the hex that the recorder wrote.
module Haskoin.Indexer.SequenceData
  ( Recorded (..),
    loadRecorded,
  )
where

import Data.Aeson (FromJSON (..), eitherDecodeStrict, withObject, (.:), (.:?))
import Data.ByteString.Char8 qualified as C
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Word (Word32)

-- | A message as the recorder wrote it.
data Recorded = Recorded
  { -- | its body, in hex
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
      Just hex -> Line . Just . Recorded hex <$> line .: "counter"

-- | The messages of the recording, in the order in which they came.
loadRecorded :: IO [Recorded]
loadRecorded = do
  content <- C.readFile "test/data/sequence/messages.jsonl"
  catMaybes <$> mapM (either fail (\(Line message) -> pure message) . eitherDecodeStrict) (C.lines content)
