{-# LANGUAGE OverloadedStrings #-}

-- | The manifest: one written out as text, the manifests that are
-- refused, the names that it can hold, and generated manifests.
module Haskoin.Indexer.Files.ManifestSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.Either (isLeft)
import Data.Maybe (fromJust, isNothing)
import Haskoin.Indexer.Files.Manifest
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHash)
import Sediment.Checksum (Checksum (..))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, arbitrary, chooseInt, elements, forAll, listOf1, oneof, (===))

spec :: Spec
spec = do
  describe "encodeManifest" $ do
    it "writes an index with its recent files as 15 lines of text" $
      encodeManifest withRecent `shouldBe` BC.unlines withRecentLines
    it "writes no line for the recent files of an index that the first build just wrote" $
      encodeManifest baseOnly `shouldBe` BC.unlines baseOnlyLines

  describe "decodeManifest" $ do
    it "reads an index with its recent files" $
      decodeManifest (BC.unlines withRecentLines) `shouldBe` Right withRecent
    it "reads an index without recent files" $
      decodeManifest (BC.unlines baseOnlyLines) `shouldBe` Right baseOnly
    it "refuses a manifest that was cut before its last line" $
      decodeManifest (BC.unlines (init baseOnlyLines)) `shouldSatisfy` isLeft
    it "refuses a manifest that was cut inside its last line" $
      decodeManifest (BC.init (BC.unlines baseOnlyLines)) `shouldSatisfy` isLeft
    it "refuses a file without a byte" $
      decodeManifest "" `shouldSatisfy` isLeft
    it "refuses version 2 of the format, the next one, which a later indexer writes, and asks to build the index again" $
      decodeManifest (BC.unlines ("haskoin-indexer-manifest 2" : drop 1 baseOnlyLines))
        `shouldBe` Left "the index is in version 2 of the format of its files, and this indexer reads version 1 only. Build the index again."
    it "refuses any other version, such as 3, with the same message" $
      decodeManifest (BC.unlines ("haskoin-indexer-manifest 3" : drop 1 baseOnlyLines))
        `shouldBe` Left "the index is in version 3 of the format of its files, and this indexer reads version 1 only. Build the index again."
    it "refuses a first line that is not the one of a manifest" $
      decodeManifest (BC.unlines ("haskoin-indexer-manifesto 1" : drop 1 baseOnlyLines)) `shouldBe` Left "not a manifest of this version"
    it "refuses a line that this version does not know" $
      decodeManifest (BC.unlines (init baseOnlyLines <> ["colour blue", "end"])) `shouldSatisfy` isLeft
    it "refuses a line that is there twice" $
      decodeManifest (BC.unlines (init baseOnlyLines <> ["height 5", "end"])) `shouldSatisfy` isLeft
    it "refuses a manifest without the line of the outputs" $
      decodeManifest (BC.unlines (filter (not . BC.isPrefixOf "outputs") baseOnlyLines)) `shouldSatisfy` isLeft
    it "refuses a height with a sign" $
      decodeManifest (BC.unlines (changed "height" "height -1")) `shouldSatisfy` isLeft
    it "refuses a count of transactions that 4 bytes do not hold" $
      -- 4,294,967,296 = 2^32
      decodeManifest (BC.unlines (changed "transactions" "transactions 4294967296")) `shouldSatisfy` isLeft
    it "refuses a number with a zero before it" $
      decodeManifest (BC.unlines (changed "height" "height 0978060")) `shouldSatisfy` isLeft
    it "refuses a hash that is not 32 bytes of hex" $
      decodeManifest (BC.unlines (changed "block" "block 00000000000000000001a0b2")) `shouldSatisfy` isLeft
    it "refuses a name with a folder in it" $
      decodeManifest (BC.unlines (changed "txs" "txs ../txs.dat")) `shouldSatisfy` isLeft
    it "refuses a sorted file without its size" $
      decodeManifest (BC.unlines (changed "txids-base" "txids-base txids.1 txids.1.keys")) `shouldSatisfy` isLeft
    it "refuses a sorted file without checksums: an index of before them" $
      wrongIds "txids-base txids.1 txids.1.keys 17870532408"
    it "refuses a sorted file without the checksum of its table" $
      wrongIds "txids-base txids.1 txids.1.keys 17870532408 41c0f8e2b7d3956a"
    it "refuses a sorted file with a value after its checksums" $
      wrongIds "txids-base txids.1 txids.1.keys 17870532408 41c0f8e2b7d3956a 9be07713a5c2d84f 0"
    it "refuses a checksum of the records of 15 digits" $
      wrongIds "txids-base txids.1 txids.1.keys 17870532408 1c0f8e2b7d3956a 9be07713a5c2d84f"
    it "refuses a checksum of the table of 17 digits" $
      wrongIds "txids-base txids.1 txids.1.keys 17870532408 41c0f8e2b7d3956a 09be07713a5c2d84f"
    it "refuses a checksum with capital letters" $
      wrongIds "txids-base txids.1 txids.1.keys 17870532408 41C0F8E2B7D3956A 9be07713a5c2d84f"
    it "refuses a manifest without the line of the table of ids" $
      decodeManifest (BC.unlines (filter (not . BC.isPrefixOf "ids ") baseOnlyLines)) `shouldBe` Left "the manifest has no line ids"
    it "refuses a table of ids with a second value" $
      decodeManifest (BC.unlines (changed "ids" "ids ids.dat 32")) `shouldBe` Left "the manifest has a wrong line ids"
    it "refuses a table of blocks whose line does not say that it has what each coinbase pays: an index of before it" $
      decodeManifest (BC.unlines (changed "blocks" "blocks blocks.dat")) `shouldBe` Left "the manifest has a wrong line blocks"
    it "refuses a file of spenders without the size of its records: an index whose records held no input" $
      decodeManifest (BC.unlines (changed "spenders" "spenders spenders.dat")) `shouldBe` Left "the manifest has a wrong line spenders"
    it "refuses a file of spenders with records of 4 bytes" $
      decodeManifest (BC.unlines (changed "spenders" "spenders spenders.dat 4")) `shouldBe` Left "the manifest has a wrong line spenders"
    it "refuses a manifest without the line of the undo groups" $
      decodeManifest (BC.unlines (filter (not . BC.isPrefixOf "undo-groups") baseOnlyLines)) `shouldSatisfy` isLeft
    it "refuses groups of no undo entry" $
      decodeManifest (BC.unlines (changed "undo-groups" "undo-groups undo-groups.dat 0 93765432")) `shouldSatisfy` isLeft
    it "refuses a file of undo groups without its count of groups" $
      decodeManifest (BC.unlines (changed "undo-groups" "undo-groups undo-groups.dat 16")) `shouldSatisfy` isLeft
    prop "reads back what encodeManifest wrote" $
      forAll manifests $
        \manifest -> decodeManifest (encodeManifest manifest) === Right manifest

  describe "sortedFiles and checksums" $
    it "give the records and the table of the base files and of the recent files, each with its checksum" $
      [(fileNameText file, checksum) | sorted <- sortedFiles withRecent, (file, checksum) <- checksums sorted]
        `shouldBe` [ ("txids.1", Checksum 0x41c0f8e2b7d3956a),
                     ("txids.1.keys", Checksum 0x9be07713a5c2d84f),
                     ("txids.2", Checksum 0x0d52ae99c7613fb8),
                     ("txids.2.keys", Checksum 0xe6f1048b3d7a25c0),
                     ("addresses.1", Checksum 0x73b8d60f1ea4c925),
                     ("addresses.1.keys", Checksum 0x2a95e3c47f08b16d),
                     ("addresses.2", Checksum 0xc81f5a720b96ed34),
                     ("addresses.2.keys", Checksum 0x5f3d0ae6918c47b2)
                   ]

  describe "fileName" $ do
    it "takes letters, digits, dots, dashes and underscores" $
      fmap fileNameText (fileName "addresses_Base-2.keys") `shouldBe` Just "addresses_Base-2.keys"
    it "refuses a name without a character" $
      fileName "" `shouldSatisfy` isNothing
    it "refuses the two names of folders, . and .." $
      map fileName [".", ".."] `shouldSatisfy` all isNothing
    it "refuses a name with a folder, a space or a line end" $
      map fileName ["a/b", "a b", "a\nb"] `shouldSatisfy` all isNothing
  where
    -- This line of the base file of ids is refused, by its name
    wrongIds line = decodeManifest (BC.unlines (changed "txids-base" line)) `shouldBe` Left "the manifest has a wrong line txids-base"
    -- The lines of the manifest without recent files, with the line of
    -- this name replaced
    changed label line = [if (label <> " ") `BC.isPrefixOf` l then line else l | l <- baseOnlyLines]

-- | The name of a file, which must be one that a manifest can hold.
name :: String -> FileName
name = fromJust . fileName

-- | An index at height 978,060 that the first build just wrote.
baseOnly :: Manifest
baseOnly =
  Manifest
    { height = 978060,
      hash = blockHash "00000000000000000001a0b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f6",
      txCount = 1489211034,
      outputCount = 4038170522,
      blocks = name "blocks.dat",
      txs = name "txs.dat",
      ids = name "ids.dat",
      spenders = name "spenders.dat",
      undoGroups = GroupsFile (name "undo-groups.dat") 16 93765432,
      txids = SortedFiles (SortedFile (name "txids.1") (name "txids.1.keys") 17870532408 (Checksum 0x41c0f8e2b7d3956a) (Checksum 0x9be07713a5c2d84f)) Nothing,
      addresses = SortedFiles (SortedFile (name "addresses.1") (name "addresses.1.keys") 52204117730 (Checksum 0x73b8d60f1ea4c925) (Checksum 0x2a95e3c47f08b16d)) Nothing
    }

-- | The lines of 'baseOnly'.
baseOnlyLines :: [ByteString]
baseOnlyLines =
  [ "haskoin-indexer-manifest 1",
    "height 978060",
    "block 00000000000000000001a0b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f6",
    "transactions 1489211034",
    "outputs 4038170522",
    "blocks blocks.dat minted",
    "txs txs.dat",
    "ids ids.dat",
    "spenders spenders.dat 6",
    "undo-groups undo-groups.dat 16 93765432",
    "txids-base txids.1 txids.1.keys 17870532408 41c0f8e2b7d3956a 9be07713a5c2d84f",
    "addresses-base addresses.1 addresses.1.keys 52204117730 73b8d60f1ea4c925 2a95e3c47f08b16d",
    "end"
  ]

-- | The same index after a fold, with its two recent files.
withRecent :: Manifest
withRecent =
  Manifest
    { height = 978060,
      hash = blockHash "00000000000000000001a0b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f6",
      txCount = 1489211034,
      outputCount = 4038170522,
      blocks = name "blocks.dat",
      txs = name "txs.dat",
      ids = name "ids.dat",
      spenders = name "spenders.dat",
      undoGroups = GroupsFile (name "undo-groups.dat") 16 93765432,
      txids = SortedFiles (SortedFile (name "txids.1") (name "txids.1.keys") 17870532408 (Checksum 0x41c0f8e2b7d3956a) (Checksum 0x9be07713a5c2d84f)) (Just (SortedFile (name "txids.2") (name "txids.2.keys") 20740512 (Checksum 0x0d52ae99c7613fb8) (Checksum 0xe6f1048b3d7a25c0))),
      addresses = SortedFiles (SortedFile (name "addresses.1") (name "addresses.1.keys") 52204117730 (Checksum 0x73b8d60f1ea4c925) (Checksum 0x2a95e3c47f08b16d)) (Just (SortedFile (name "addresses.2") (name "addresses.2.keys") 80112997 (Checksum 0xc81f5a720b96ed34) (Checksum 0x5f3d0ae6918c47b2)))
    }

-- | The lines of 'withRecent'.
withRecentLines :: [ByteString]
withRecentLines =
  [ "haskoin-indexer-manifest 1",
    "height 978060",
    "block 00000000000000000001a0b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f6",
    "transactions 1489211034",
    "outputs 4038170522",
    "blocks blocks.dat minted",
    "txs txs.dat",
    "ids ids.dat",
    "spenders spenders.dat 6",
    "undo-groups undo-groups.dat 16 93765432",
    "txids-base txids.1 txids.1.keys 17870532408 41c0f8e2b7d3956a 9be07713a5c2d84f",
    "txids-recent txids.2 txids.2.keys 20740512 0d52ae99c7613fb8 e6f1048b3d7a25c0",
    "addresses-base addresses.1 addresses.1.keys 52204117730 73b8d60f1ea4c925 2a95e3c47f08b16d",
    "addresses-recent addresses.2 addresses.2.keys 80112997 c81f5a720b96ed34 5f3d0ae6918c47b2",
    "end"
  ]

-- | Manifests with any numbers and any names that a manifest can hold,
-- with and without recent files.
manifests :: Gen Manifest
manifests =
  Manifest
    <$> arbitrary
    <*> arbitraryBlockHash
    <*> arbitrary
    <*> arbitrary
    <*> names
    <*> names
    <*> names
    <*> names
    <*> (GroupsFile <$> names <*> chooseInt (1, 4294967295) <*> arbitrary)
    <*> baseAndRecent
    <*> baseAndRecent
  where
    names = name <$> listOf1 (elements (['a' .. 'z'] <> ['A' .. 'Z'] <> ['0' .. '9'] <> "_-")) :: Gen FileName
    sortedFile = SortedFile <$> names <*> names <*> chooseInt (0, maxBound) <*> sums <*> sums
    sums = Checksum <$> arbitrary
    baseAndRecent = SortedFiles <$> sortedFile <*> oneof [pure Nothing, Just <$> sortedFile]
