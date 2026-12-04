{-# LANGUAGE OverloadedStrings #-}

-- | One file out of a tar archive, on archives that GNU tar wrote:
-- @test\/data\/managed\/README.md@ says what they hold.
module Haskoin.Indexer.Managed.ArchiveSpec (spec) where

import Data.ByteString.Lazy qualified as L
import Haskoin.Indexer.Managed.Archive
import Test.Hspec

spec :: Spec
spec = describe "tarFile" $ do
  it "gives the bytes of the file at a path, after the files before it" $
    (tarFile "bitcoin-32.1/bin/bitcoind" <$> L.readFile "test/data/managed/release.tar")
      `shouldReturn` Right "#!/bin/sh\necho not a node\n"
  it "gives the first file of the archive too" $
    (tarFile "bitcoin-32.1/README.md" <$> L.readFile "test/data/managed/release.tar")
      `shouldReturn` Right "A release that is not one, for the tests of haskoin-indexer.\n"
  it "says that the archive has no file at a path that it lacks" $
    (tarFile "bitcoin-32.1/bin/bitcoin-qt" <$> L.readFile "test/data/managed/release.tar")
      `shouldReturn` Left "the archive has no file bitcoin-32.1/bin/bitcoin-qt"
  it "does not take a folder for a file" $
    (tarFile "bitcoin-32.1/bin/" <$> L.readFile "test/data/managed/release.tar")
      `shouldReturn` Left "the archive has no file bitcoin-32.1/bin/"
  it "refuses an archive that ends inside the file" $
    -- bitcoind is the last file: its header is the block at 3072, and its
    -- 26 bytes start at 3584
    (tarFile "bitcoin-32.1/bin/bitcoind" . L.take 3600 <$> L.readFile "test/data/managed/release.tar")
      `shouldReturn` Left "the archive ends inside the file"
  it "finds nothing in an archive cut before the header of the file" $
    (tarFile "bitcoin-32.1/bin/bitcoind" . L.take 3072 <$> L.readFile "test/data/managed/release.tar")
      `shouldReturn` Left "the archive has no file bitcoin-32.1/bin/bitcoind"
  it "joins the prefix and the name of a long path of an archive of the layout of POSIX" $
    (tarFile "a-folder-with-a-name-of-fifty-bytes-0123456789abcd/a-folder-with-a-name-of-fifty-bytes-0123456789abcd/the-file" <$> L.readFile "test/data/managed/ustar.tar")
      `shouldReturn` Right "deep\n"
  it "finds a short path of an archive of the layout of POSIX" $
    (tarFile "bitcoin-32.1/bin/bitcoind" <$> L.readFile "test/data/managed/ustar.tar")
      `shouldReturn` Right "#!/bin/sh\necho not a node\n"
