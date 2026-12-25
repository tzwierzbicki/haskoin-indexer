{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The bytes of every format that the indexer writes or hashes itself,
-- frozen: the files of an index, of a build, of the follower and of
-- wallet mode, and the bytes that it hashes for names and checksums.
--
-- The hex strings are the bytes that master wrote on 21 December 2026,
-- when the binary formats went through cereal and the Serialize
-- instances of haskoin-core 4, before the move to persist. They keep the
-- files of an index that exists readable after the move: a hex string is
-- never changed. A format that must change gets a new version, and a
-- case of its own beside the old one.
--
-- Each sample has numbers of several bytes, so that the order of their
-- bytes shows, byte strings that are not empty, lists of two or more
-- and, where a field may be missing, both forms. Each case calls the
-- module's own encoder or writer, never a serialiser itself, so this
-- file compiles unchanged whatever the encoders use. The round trips
-- below the table check that each decoder reads its bytes back.
module Haskoin.Indexer.GoldenSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (Builder, toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short qualified as SBS
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as Text
import Data.Text.Encoding (encodeUtf8)
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHash, BlockHeader (..))
import Haskoin.Indexer.Build.AddressesFiles (AddressesMarker (..), decodeAddressesMarker, encodeAddressesMarker)
import Haskoin.Indexer.Build.ScanFiles
  ( Marker (..),
    ScanPart (..),
    SettledUndo (..),
    decodeMarker,
    decodeSettled,
    encodeMarker,
    encodeSettled,
  )
import Haskoin.Indexer.Build.SpendersFiles (SpendersMarker (..), decodeSpendersMarker, encodeSpendersMarker)
import Haskoin.Indexer.Build.TxidsFiles
  ( TxidsMarker (..),
    decodeSameStarts,
    decodeTxidsMarker,
    encodeSameStarts,
    encodeTxidsMarker,
  )
import Haskoin.Indexer.Files.Address.Fold (Changes (..))
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Kind (..), Output (..), Start (..), decodeStart)
import Haskoin.Indexer.Files.Address.Record qualified as Address
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), decodeEntry, encodeEntry)
import Haskoin.Indexer.Files.IdTable (decodeIdRecord)
import Haskoin.Indexer.Files.Manifest
  ( FileName,
    GroupsFile (..),
    Manifest (..),
    SortedFile (..),
    SortedFiles (..),
    decodeManifest,
    encodeManifest,
    fileName,
  )
import Haskoin.Indexer.Files.Spenders (SpendingInput (..), decodeSpender, encodeSpender)
import Haskoin.Indexer.Files.Txids (decodeTxid, encodeTxid, idPrefix)
import Haskoin.Indexer.Files.Txs (decodeTxPlace, encodeTxPlace)
import Haskoin.Indexer.Files.UndoGroups (decodeUndoGroup, encodeUndoGroup)
import Haskoin.Indexer.Follow.Remembered
  ( NodeKey (..),
    Remembered (..),
    RememberedFile (..),
    decodeRemembered,
    encodeRemembered,
    readRemembered,
    walkPath,
    writeRemembered,
  )
import Haskoin.Indexer.Follow.Summaries
  ( SummaryKey (..),
    decodeSummary,
    encodeSummary,
    readSummary,
    summaryPath,
    writeSummary,
  )
import Haskoin.Indexer.Hex (blockHash, hex, txHash)
import Haskoin.Indexer.Node.BlockFiles (BlockRecord (..), Place (..))
import Haskoin.Indexer.Node.BlocksFolder (FileStamp (..))
import Haskoin.Indexer.Node.UndoFiles (UndoRecord (..))
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), scriptKey)
import Haskoin.Indexer.Scan.BuildRecord (TxPlace (..), UndoGroup (..))
import Haskoin.Indexer.Scan.Record (TxRecord (..))
import Haskoin.Indexer.Scan.Summary
  ( Spent (..),
    Summary (..),
    decodeSpenderRecord,
    decodeSpent,
    spenderRecord,
    spentRecord,
    storedBytes,
    storedRecords,
  )
import Haskoin.Indexer.Wallet.Account (chainLabel)
import Haskoin.Indexer.Wallet.Descriptor (Branch (..), Descriptor)
import Haskoin.Indexer.Wallet.Journal (JournalEntry (..), decodeJournal, encodeJournal)
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..))
import Haskoin.Indexer.Wallet.Record qualified as WalletRecord
import Haskoin.Indexer.Wallet.Seen.Coder (defaultWidth)
import Haskoin.Indexer.Wallet.Seen.State (Run (..), RunFile (..), SeenState (..), Tier (Fresh), wholeRange)
import Haskoin.Indexer.Wallet.Store.Manifest (Numbered (..), StoreManifest (..), decodeStoreManifest, encodeStoreManifest)
import Haskoin.Indexer.Wallet.Store.Small
  ( Carried (..),
    ChainLine (..),
    Unknown (..),
    carriedName,
    readCarried,
    readIds,
    readUnknown,
    readWindow,
    writeCarried,
    writeIds,
    writeUnknown,
    writeWindow,
  )
import Haskoin.Indexer.Wallet.TestKeys (bip84Zpub, chainOf, parsed)
import Haskoin.Network.Constants (btc)
import Haskoin.Store.Data (Prev (..))
import Haskoin.Transaction.Common (Satoshi (..), TxHash)
import Haskoin.Util (encodeHex)
import Sediment.Checksum (Checksum (..))
import System.FilePath ((</>))
import Test.Hspec

-- | A format: its name, its bytes as the module of the format makes them,
-- and the hex that master made of them before persist.
data Case = Case String (IO ByteString) String

spec :: Spec
spec = do
  describe "the bytes of each format, as master wrote them before persist" $
    forM_ cases $ \(Case title made expected) ->
      it title $ (hexOf <$> made) `shouldReturn` expected
  describe "each format reads back what its encoder wrote" $ do
    it "addresses marker" $
      decodeAddressesMarker (encodeAddressesMarker sampleAddressesMarker) `shouldBe` Right sampleAddressesMarker
    it "scan marker" $
      decodeMarker (encodeMarker sampleScanMarker) `shouldBe` Right sampleScanMarker
    it "txids marker" $
      decodeTxidsMarker (encodeTxidsMarker sampleTxidsMarker) `shouldBe` Right sampleTxidsMarker
    it "spenders marker" $
      decodeSpendersMarker (encodeSpendersMarker sampleSpendersMarker) `shouldBe` Right sampleSpendersMarker
    it "settled undo file" $
      decodeSettled (encodeSettled sampleSettled) `shouldBe` Right sampleSettled
    it "same starts file" $
      decodeSameStarts (encodeSameStarts sampleSameStarts) `shouldBe` Right sampleSameStarts
    it "tx place" $
      decodeTxPlace (encodeTxPlace sampleTxPlace) `shouldBe` Right sampleTxPlace
    it "undo group" $
      decodeUndoGroup (encodeUndoGroup sampleUndoGroup) `shouldBe` Right sampleUndoGroup
    it "txid record" $
      decodeTxid (encodeTxid (idPrefix sampleTxid) 0x01020304) `shouldBe` Right (idPrefix sampleTxid, 0x01020304)
    it "id table record, which is the id in the order of its hash" $
      decodeIdRecord (hex "3d3bb9f126a22948b95ef3469431c6ab228dc0ff7fd80403927a6dd6bab4d50b")
        `shouldBe` Right sampleTxid
    it "spender with an input" $
      decodeSpender 0x7fffffff (encodeSpender (Just sampleSpendingInput)) `shouldBe` Right (Just sampleSpendingInput)
    it "spender of an unspent output" $
      decodeSpender 0x7fffffff (encodeSpender Nothing) `shouldBe` Right Nothing
    it "block entry with undo data" $
      (encodeEntry (sampleEntry (Just sampleUndoPlace)) >>= decodeEntry)
        `shouldBe` Right (sampleEntry (Just sampleUndoPlace))
    it "block entry without undo data" $
      (encodeEntry (sampleEntry Nothing) >>= decodeEntry) `shouldBe` Right (sampleEntry Nothing)
    it "base address record" $
      (Address.encodeRecord Base sampleBaseAddress >>= Address.decodeRecord Base)
        `shouldBe` Right (sampleBaseAddress, "")
    it "recent address record" $
      (Address.encodeRecord Recent sampleRecentAddress >>= Address.decodeRecord Recent)
        `shouldBe` Right (sampleRecentAddress, "")
    it "address record with a table of history blocks" $
      (Address.encodeRecord Base sampleLongAddress >>= Address.decodeRecord Base)
        `shouldBe` Right (sampleLongAddress, "")
    it "kernel tx records" $
      storedRecords (storedBytes sampleTxRecords) `shouldBe` sampleTxRecords
    it "spender record" $
      decodeSpenderRecord (built (spenderRecord 0x0102030405060708 sampleSpendingInput))
        `shouldBe` Right (0x0102030405060708, sampleSpendingInput)
    it "spent record" $
      decodeSpent (built (spentRecord sampleSpent)) `shouldBe` Right sampleSpent
    it "summary" $ do
      encoded <- summaryBytes
      case decodeSummary encoded of
        Left problem -> expectationFailure problem
        Right (readKey, decoded) -> do
          readKey `shouldBe` sampleSummaryKey
          encodeSummary readKey decoded `shouldBe` Just encoded
    it "summary file" $
      withFolderOf [] $ \folder -> do
        writeSummary folder sampleSummaryKey sampleSummary
        found <- readSummary folder sampleSummaryKey
        fmap (encodeSummary sampleSummaryKey) found `shouldBe` Just (encodeSummary sampleSummaryKey sampleSummary)
    it "remembered walk" $
      decodeRemembered (encodeRemembered sampleRemembered) `shouldBe` Right sampleRemembered
    it "remembered walk file" $
      withFolderOf [] $ \folder -> do
        writeRemembered folder sampleRemembered
        readRemembered folder `shouldReturn` Just sampleRemembered
    it "manifest" $
      decodeManifest (encodeManifest sampleManifest) `shouldBe` Right sampleManifest
    it "wallet record" $
      WalletRecord.decodeRecord (WalletRecord.encodeRecord sampleRecord) `shouldBe` Right sampleRecord
    it "wallet journal" $
      decodeJournal (encodeJournal sampleJournal) `shouldBe` Right sampleJournal
    it "wallet store manifest" $
      decodeStoreManifest (encodeStoreManifest sampleStoreManifest) `shouldBe` Right sampleStoreManifest
    it "window file" $
      withFolderOf [] $ \folder -> do
        writeWindow folder sampleWindow
        readWindow folder `shouldReturn` Right (Just sampleWindow)
    it "unknown file" $
      withFolderOf [] $ \folder -> do
        writeUnknown folder sampleUnknown
        readUnknown folder `shouldReturn` Right sampleUnknown
    it "ids file" $
      withFolderOf [] $ \folder -> do
        writeIds folder "recent-ids" sampleIds
        readIds folder "recent-ids" `shouldReturn` Right sampleIds
    it "carried ids file" $
      withFolderOf [] $ \folder -> do
        writeCarried folder sampleCarried
        readCarried folder `shouldReturn` Right (Just sampleCarried)

-- | Every format, with the hex of its bytes. The bytes of a case are
-- made in a new folder when the format is a file that a writer makes.
cases :: [Case]
cases =
  [ Case
      "addresses marker"
      (pure (encodeAddressesMarker sampleAddressesMarker))
      ( concat
          [ "6861736b6f696e2d696e64657865722061646472657373657320310a0302010017161514131211100f0e0d0c0b0a0908",
            "0706050403020100000000000000000005040302010000000a090807060000000c0b00000000000011100f0e0d000000",
            "13120000000000000807060504030201151413121100000003000000000000001817161514131211201f1e1d1c1b1a19"
          ]
      ),
    Case
      "scan marker"
      (pure (encodeMarker sampleScanMarker))
      ( concat
          [ "6861736b6f696e2d696e6465786572207363616e20320a0302010017161514131211100f0e0d0c0b0a09080706050403",
            "0201000000000000000000000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f0504030201",
            "00000008070600000000000b0a09000000000010000000000000000d0c00000000000002000000000000000302010002",
            "000000010000000000000005040302010000000300000002000000000000000300000000000000050400000000000000",
            "000000",
            -- One size of a file of each kind: 6, 7 and 8
            "010000000600000000000000" <> "010000000700000000000000" <> "010000000800000000000000",
            "020100000000000016000000000000003800000000000000020000000001"
          ]
      ),
    Case
      "txids marker"
      (pure (encodeTxidsMarker sampleTxidsMarker))
      ( concat
          [ "6861736b6f696e2d696e646578657220747869647320320a0302010017161514131211100f0e0d0c0b0a090807060504",
            "030201000000000000000000050403020100000007060000000000000a09080000000000020000000000000018171615",
            "14131211201f1e1d1c1b1a19"
          ]
      ),
    Case
      "spenders marker"
      (pure (encodeSpendersMarker sampleSpendersMarker))
      ( concat
          [ "6861736b6f696e2d696e6465786572207370656e6465727320310a0302010017161514131211100f0e0d0c0b0a090807",
            "060504030201000000000000000000050403020100000008070600000000000a09000000000000"
          ]
      ),
    Case
      "settled undo file"
      (pure (encodeSettled sampleSettled))
      ( concat
          [ "6861736b6f696e2d696e646578657220736574746c656420310a03020100070605040908000007000000000000000100",
            "0000"
          ]
      ),
    Case
      "same starts file"
      (pure (encodeSameStarts sampleSameStarts))
      ( concat
          [ "6861736b6f696e2d696e64657865722073616d652073746172747320310a020000000403020105000000030000000600",
            "0000070000000b0a0908"
          ]
      ),
    Case "tx place" (pure (encodeTxPlace sampleTxPlace)) "0403020108070605",
    Case "undo group" (pure (encodeUndoGroup sampleUndoGroup)) "04030201efbeadde",
    Case "txid record" (pure (encodeTxid (idPrefix sampleTxid) 0x01020304)) "3d3bb9f126a2294801020304",
    Case "spender with an input" (pure (encodeSpender (Just sampleSpendingInput))) "040302010605",
    Case "spender of an unspent output" (pure (encodeSpender Nothing)) "ffffffffffff",
    Case
      "block entry with undo data"
      (rightOr (encodeEntry (sampleEntry (Just sampleUndoPlace))))
      ( concat
          [ "00000020ffeeddccbbaa99887766554433221100ffeeddccbbaa00000000000000000000f0e1d2c3b4a5968778695a4b",
            "3c2d1e0f00112233445566778899aabbccddeeffb2a167675b2503170403020103000000040302010605000003000000",
            "080700000a09000004030201020000000300000003000000080706050403020112110000000000002524232221000000",
            "323100000c0b0a0908070605040302010000000000000000000000002928272600000000"
          ]
      ),
    Case
      "block entry without undo data"
      (rightOr (encodeEntry (sampleEntry Nothing)))
      ( concat
          [ "00000020ffeeddccbbaa99887766554433221100ffeeddccbbaa00000000000000000000f0e1d2c3b4a5968778695a4b",
            "3c2d1e0f00112233445566778899aabbccddeeffb2a167675b2503170403020103000000040302010605000000000000",
            "000000000000000004030201020000000300000003000000080706050403020112110000000000002524232221000000",
            "323100000c0b0a0908070605040302010000000000000000000000002928272600000000"
          ]
      ),
    Case
      "base address record"
      (rightOr (Address.encodeRecord Base sampleBaseAddress))
      ( concat
          [ "0102030405060708090a0b0c36030290908c8a0090908c88070102030400000001000000010203040500000102000000",
            "0000000000000000020102030488888402817b"
          ]
      ),
    Case
      "recent address record"
      (rightOr (Address.encodeRecord Recent sampleRecentAddress))
      ( concat
          [ "f1f2f3f4f5f6f7f8f9fafbfc440201a098908a0682230282030102030400000000400000000000012300000102000000",
            "020000000000000102000001020000000300000000000000010102030488888402"
          ]
      ),
    Case "table of history blocks of an address record" (rightOr historyTable) "00000bb803bb000008000403000004000403",
    Case "address key of a script" (pure (keyBytes (scriptKey sampleScript))) "8838f796bf4970b148779c05",
    Case
      "kernel tx records"
      (pure (storedBytes sampleTxRecords))
      ( concat
          [ "3d3bb9f126a22948b95ef3469431c6ab228dc0ff7fd80403927a6dd6bab4d50b04030201720000007200000002000000",
            "02000000d8d7d6d5d4d3d2d1c8c7c6c5c4c3c2c1b8b7b6b5b4b3b2b1a8a7a6a5a4a3a2a1060500000807000007060000",
            "0201000001000000"
          ]
      ),
    Case
      "spender record"
      (pure (built (spenderRecord 0x0102030405060708 sampleSpendingInput)))
      "0102030405060708010203040506",
    Case
      "spent record"
      (pure (built (spentRecord sampleSpent)))
      ( concat
          [ "0102030405060708090a0b0c0102030400000005000000060708090a0b0c0d0e"
          ]
      ),
    Case
      "summary"
      summaryBytes
      ( concat
          [ "48495853554d4d3217161514131211100f0e0d0c0b0a0908070605040302010000000000000000000300000004030201",
            "000000000605000000000000020000000300000008070000000000000a09000000000000040000000302010000000000",
            "0a090000000000001000000000000020ffeeddccbbaa99887766554433221100ffeeddccbbaa00000000000000000000",
            "f0e1d2c3b4a5968778695a4b3c2d1e0f00112233445566778899aabbccddeeffb2a167675b2503170403020103000000",
            "040302010605000003000000080700000a09000004030201020000000300000003000000080706050403020112110000",
            "000000002524232221000000323100000c0b0a0908070605040302010000000000000000000000002928272600000000",
            "10000000000000000201000000000000040302010100000040000000000000003d3bb9f126a22948b95ef3469431c6ab",
            "228dc0ff7fd80403927a6dd6bab4d50bd8d7d6d5d4d3d2d1c8c7c6c5c4c3c2c1b8b7b6b5b4b3b2b1a8a7a6a5a4a3a2a1",
            "080000000000000004030201efbeadde18000000000000003d3bb9f126a2294800000000d8d7d6d5d4d3d2d100000001",
            "1c00000000000000000000010203040501020304050600000000000000070000000100011c0000000000000001020304",
            "05060708090a0b0c0d0e0f101112131415161718191a1b1c20000000000000000102030405060708090a0b0c01020304",
            "00000005000000060708090a0b0c0d0e"
          ]
      ),
    Case
      "summary file"
      (written (\folder -> writeSummary folder sampleSummaryKey sampleSummary) summaryFile)
      ( concat
          [ "48495853554d4d3217161514131211100f0e0d0c0b0a0908070605040302010000000000000000000300000004030201",
            "000000000605000000000000020000000300000008070000000000000a09000000000000040000000302010000000000",
            "0a090000000000001000000000000020ffeeddccbbaa99887766554433221100ffeeddccbbaa00000000000000000000",
            "f0e1d2c3b4a5968778695a4b3c2d1e0f00112233445566778899aabbccddeeffb2a167675b2503170403020103000000",
            "040302010605000003000000080700000a09000004030201020000000300000003000000080706050403020112110000",
            "000000002524232221000000323100000c0b0a0908070605040302010000000000000000000000002928272600000000",
            "10000000000000000201000000000000040302010100000040000000000000003d3bb9f126a22948b95ef3469431c6ab",
            "228dc0ff7fd80403927a6dd6bab4d50bd8d7d6d5d4d3d2d1c8c7c6c5c4c3c2c1b8b7b6b5b4b3b2b1a8a7a6a5a4a3a2a1",
            "080000000000000004030201efbeadde18000000000000003d3bb9f126a2294800000000d8d7d6d5d4d3d2d100000001",
            "1c00000000000000000000010203040501020304050600000000000000070000000100011c0000000000000001020304",
            "05060708090a0b0c0d0e0f101112131415161718191a1b1c20000000000000000102030405060708090a0b0c01020304",
            "00000005000000060708090a0b0c0d0e8d0774922c5d6188a0d393b288797f0e252eaad56df13a157c4aa471308bb0e3"
          ]
      ),
    Case
      "remembered walk file"
      (written (`writeRemembered` sampleRemembered) walkPath)
      ( concat
          [ "48495857414c4b3108070605040302011514131211000000f9beb4d90800000001020304050607080403020100000000",
            "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f02000000000000000807060504030201",
            "12110000000000000403020100000000158d21ea7d288318b128a41d7e28831804030201000000000200000003000000",
            "04030201000000000605000000000000000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
            "202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f404142434445464748494a4b4c4d4e4f",
            "02000000000000000000000008000000000000000201000000000000505152535455565758595a5b5c5d5e5f60616263",
            "6465666768696a6b6c6d6e6f707172737475767778797a7b7c7d7e7f808182838485868788898a8b8c8d8e8f90919293",
            "9495969798999a9b9c9d9e9f020100000000000002010000080706050403020112110000000000000403020100000000",
            "158d21ea7d288318b128a41d7e2883180000000000000000000000000100000003000000080706050403020112110000",
            "000000000403020100000000158d21ea7d288318b128a41d7e2883180605000000000000010000000300000008070000",
            "000000000a09000000000000010000000000000002000000000000000800000000000000020100000000000000000000",
            "0300000004030201000000000605000000000000020000000300000008070000000000000a0900000000000004000000",
            "0000000000000000010000000000000059e9cc7545667bb3f0d52b9454245b59573c5677fe9fc31600ddd26130db3778"
          ]
      ),
    Case
      "manifest"
      (pure (encodeManifest sampleManifest))
      ( concat
          [ "6861736b6f696e2d696e64657865722d6d616e696665737420310a6865696768742036363035310a626c6f636b203030",
            "303030303030303030303030303030303031303230333034303530363037303830393061306230633064306530663130",
            "31313132313331343135313631370a7472616e73616374696f6e732031363930393036300a6f75747075747320343332",
            "383731393336350a626c6f636b7320626c6f636b732d332e646174206d696e7465640a747873207478732d332e6461740a696473206964",
            "732d332e6461740a7370656e64657273207370656e646572732d332e64617420360a756e646f2d67726f75707320756e",
            "646f2d67726f7570732d332e646174203136203235380a74786964732d626173652074786964732d332e646174207478",
            "6964732d6b6579732d332e64617420363630353120313131323133313431353136313731382031393161316231633164",
            "3165316632300a6164647265737365732d62617365206164647265737365732d332e64617420616464726573732d6b65",
            "79732d332e64617420343332383731393336352031313132313331343135313631373138203139316131623163316431",
            "65316632300a6164647265737365732d726563656e74206164647265737365732d342e64617420616464726573732d6b",
            "6579732d342e64617420323538203131313231333134313531363137313820313931613162316331643165316632300a",
            "656e640a"
          ]
      ),
    Case
      "wallet record"
      (pure (WalletRecord.encodeRecord sampleRecord))
      ( concat
          [ "01020304b100000001020000000605000072000000020000000211111111111111111111111111111111111111111111",
            "11111111111111111111010000000151feffffff22222222222222222222222222222222222222222222222222222222",
            "222222220203000000ffffffff0250c3000000000000015105040302010000000200510a000000020000000504030201",
            "000000160000000014751e76e8199196d454941c45d1b3a323f1433bd6010000000000000000000000"
          ]
      ),
    Case "wallet record number" (pure (WalletRecord.numberBytes 0x01020304)) "01020304",
    Case
      "wallet journal"
      (pure (encodeJournal sampleJournal))
      ( concat
          [ "7c0000000302010008070605040000000a090000000000000c0b000000000000020000000102030405060708090a0b0c",
            "0200000004030201050000000a0908070600000004030201060000000100000000000000010000000201000000000000",
            "040300000000000004030201f1f2f3f4f5f6f7f8f9fafbfc000000000000000020000000040201000008060504000000",
            "0b090000000000000c0b00000000000000000000"
          ]
      ),
    Case
      "wallet store manifest"
      (pure (encodeStoreManifest sampleStoreManifest))
      ( concat
          [ "6861736b6f696e2d696e64657865722d77616c6c65742d73746f726520310a636f6d6d69742031320a626c6f636b7320",
            "3234310a7265636f72647320343332383731393336352033302031373938300a74786964732031322032362030313032",
            "3033303430353036303730380a7370656e64657273203131203420313131323133313431353136313731380a61646472",
            "657373657320313220363630353120323132323233323432353236323732380a6a6f75726e616c203130203737206666",
            "66656664666366626661663966380a7365656e0a6861736b6f696e2d696e64657865722d7365656e20310a7769647468",
            "2036340a6c696e6561676520300a6e6578742d72756e20370a6e6578742d66696c6520370a72756e2034206672657368",
            "20310a66696c65207365656e2d302d3420302030203132203120303730363035303430333032303130630a72756e2036",
            "20667265736820300a66696c65207365656e2d302d36203020302033203120303730363035303430333032303130330a",
            "656e640a"
          ]
      ),
    Case
      "window file"
      (written (`writeWindow` sampleWindow) (</> "window"))
      ( concat
          [ "6861736b6f696e2d696e64657865722d77616c6c65742d77696e646f7720310a636861696e2033203235382077706b68",
            "2d302d303130323033303430353036303730380a636861696e203020323020706b682d312d6131613261336134613561",
            "36613761380a"
          ]
      ),
    Case
      "unknown file"
      (written (`writeUnknown` sampleUnknown) (</> "unknown"))
      "0102030405060708090a0b0c00f1f2f3f4f5f6f7f8f9fafbfc01",
    Case
      "ids file"
      (written (\folder -> writeIds folder "recent-ids" sampleIds) (</> "recent-ids"))
      ( concat
          [ "3d3bb9f126a22948b95ef3469431c6ab228dc0ff7fd80403927a6dd6bab4d50bd8d7d6d5d4d3d2d1c8c7c6c5c4c3c2c1",
            "b8b7b6b5b4b3b2b1a8a7a6a5a4a3a2a1"
          ]
      ),
    Case
      "carried ids file"
      (written (`writeCarried` sampleCarried) (</> carriedName))
      ( concat
          [ "00000000010203043d3bb9f126a22948b95ef3469431c6ab228dc0ff7fd80403927a6dd6bab4d50bd8d7d6d5d4d3d2d1",
            "c8c7c6c5c4c3c2c1b8b7b6b5b4b3b2b1a8a7a6a5a4a3a2a1"
          ]
      ),
    Case
      "chain label of a receiving chain"
      (pure (encodeUtf8 (chainLabel (chainOf Receiving sampleDescriptor))))
      "77706b682d302d34346233663037313031646132613435",
    Case
      "chain label of a change chain"
      (pure (encodeUtf8 (chainLabel (chainOf Change sampleDescriptor))))
      "77706b682d312d33333666303636366531346336393536"
  ]

-- | The hex of bytes, as the table gives them.
hexOf :: ByteString -> String
hexOf = Text.unpack . encodeHex

-- | The bytes of a value that its encoder refused fail the case.
rightOr :: Either String a -> IO a
rightOr = either fail pure

-- | The bytes of the sample summary.
summaryBytes :: IO ByteString
summaryBytes = maybe (fail "the sample summary does not encode") pure (encodeSummary sampleSummaryKey sampleSummary)

-- | The bytes of a builder.
built :: Builder -> ByteString
built = BL.toStrict . toLazyByteString

-- | The bytes of a file that a writer makes in a new folder, given where
-- the file is in the folder.
written :: (FilePath -> IO ()) -> (FilePath -> FilePath) -> IO ByteString
written writer pathIn = withFolderOf [] $ \folder -> writer folder >> BS.readFile (pathIn folder)

-- | The bytes of an address key.
keyBytes :: AddressKey -> ByteString
keyBytes (AddressKey short) = SBS.fromShort short

-- | A name of a file of the manifest.
named :: String -> FileName
named given = fromMaybe (error ("not a name of a file: " <> given)) (fileName given)

-- The samples, with numbers of several bytes each.

sampleBlockHash :: BlockHash
sampleBlockHash = blockHash "0000000000000000000102030405060708090a0b0c0d0e0f1011121314151617"

-- | The id of 'sampleRaw'.
sampleTxid :: TxHash
sampleTxid = txHash "0bd5b4bad66d7a920304d87fffc08d22abc6319446f35eb94829a226f1b93b3d"

otherTxid :: TxHash
otherTxid = txHash "a1a2a3a4a5a6a7a8b1b2b3b4b5b6b7b8c1c2c3c4c5c6c7c8d1d2d3d4d5d6d7d8"

firstKey :: AddressKey
firstKey = "0102030405060708090a0b0c"

secondKey :: AddressKey
secondKey = "f1f2f3f4f5f6f7f8f9fafbfc"

-- | A script of P2WPKH.
sampleScript :: ByteString
sampleScript = hex "0014751e76e8199196d454941c45d1b3a323f1433bd6"

sampleAddressesMarker :: AddressesMarker
sampleAddressesMarker =
  AddressesMarker
    { tipHeight = 0x010203,
      tipHash = sampleBlockHash,
      addresses = 0x0102030405,
      bytes = 0x060708090a,
      keysBytes = 0x0b0c,
      transactions = 0x0d0e0f1011,
      unspent = 0x1213,
      received = 0x0102030405060708,
      balance = 0x1112131415,
      replaced = 3,
      checksum = Checksum 0x1112131415161718,
      keysChecksum = Checksum 0x191a1b1c1d1e1f20
    }

sampleScanMarker :: Marker
sampleScanMarker =
  Marker
    { tipHeight = 0x010203,
      tipHash = sampleBlockHash,
      places = BS.pack [0 .. 31],
      transactions = 0x0102030405,
      inputs = 0x060708,
      outputs = 0x090a0b,
      groupSize = 16,
      groups = 0x0c0d,
      heightRanges = VU.fromList [0, 0x010203],
      spendCounts = VU.fromList [1, 0x0102030405],
      fundingCounts = VU.fromList [2, 3, 0x0405],
      historyCounts = VU.fromList [],
      spendBytes = VU.fromList [6],
      fundingBytes = VU.fromList [7],
      historyBytes = VU.fromList [8],
      idBuckets = 0x0102,
      released = [SpendRecords, IdStarts]
    }

sampleTxidsMarker :: TxidsMarker
sampleTxidsMarker =
  TxidsMarker
    { tipHeight = 0x010203,
      tipHash = sampleBlockHash,
      transactions = 0x0102030405,
      buckets = 0x0607,
      keysBytes = 0x08090a,
      sameStarts = 2,
      checksum = Checksum 0x1112131415161718,
      keysChecksum = Checksum 0x191a1b1c1d1e1f20
    }

sampleSpendersMarker :: SpendersMarker
sampleSpendersMarker =
  SpendersMarker
    { tipHeight = 0x010203,
      tipHash = sampleBlockHash,
      outputs = 0x0102030405,
      spent = 0x060708,
      unspent = 0x090a
    }

sampleSettled :: [SettledUndo]
sampleSettled =
  [ SettledUndo {height = 0x010203, offset = 0x04050607, size = 0x0809},
    SettledUndo {height = 7, offset = 0, size = 1}
  ]

sampleSameStarts :: [[Word32]]
sampleSameStarts = [[0x01020304, 5], [6, 7, 0x08090a0b]]

sampleTxPlace :: TxPlace
sampleTxPlace = TxPlace {offset = 0x01020304, firstOutput = 0x05060708}

sampleUndoGroup :: UndoGroup
sampleUndoGroup = UndoGroup {offset = 0x01020304, crc = 0xdeadbeef}

sampleSpendingInput :: SpendingInput
sampleSpendingInput = SpendingInput {tx = 0x01020304, input = 0x0506}

sampleHeader :: BlockHeader
sampleHeader =
  BlockHeader
    { version = 0x20000000,
      prev = blockHash "00000000000000000000aabbccddeeff00112233445566778899aabbccddeeff",
      merkle = "f0e1d2c3b4a5968778695a4b3c2d1e0f00112233445566778899aabbccddeeff",
      timestamp = 0x6767a1b2,
      bits = 0x1703255b,
      nonce = 0x01020304
    }

sampleBlockPlace :: Place
sampleBlockPlace = Place {file = 3, offset = 0x01020304, size = 0x0506}

sampleUndoPlace :: Place
sampleUndoPlace = Place {file = 3, offset = 0x0708, size = 0x090a}

-- | The entry of a block of two transactions and three inputs, with its
-- undo data or without.
sampleEntry :: Maybe Place -> BlockEntry
sampleEntry undoPlace =
  BlockEntry
    { header = sampleHeader,
      block = sampleBlockPlace,
      undo = undoPlace,
      firstTx = 0x01020304,
      txCount = 2,
      outputCount = 3,
      inputCount = 3,
      firstOutput = 0x0102030405060708,
      fees = 0x1112,
      outputValue = 0x2122232425,
      minted = 0x26272829,
      weight = 0x3132,
      work = 0x0102030405060708090a0b0c
    }

sampleBaseAddress :: AddressData
sampleBaseAddress =
  AddressData
    { key = firstKey,
      received = 0x0102030500,
      history = VU.fromList [0x01020304, 0x0102, 7],
      unspent =
        VU.fromList
          [ Output {tx = 0x01020304, position = 1, amount = 0x0102030405},
            Output {tx = 0x0102, position = 0, amount = 2}
          ],
      spent = VU.empty
    }

sampleRecentAddress :: AddressData
sampleRecentAddress =
  AddressData
    { key = secondKey,
      received = 0x0203040506,
      history = VU.fromList [0x01020304, 0x0102],
      unspent = VU.fromList [Output {tx = 0x01020304, position = 0, amount = 0x4000000000000123}],
      spent =
        VU.fromList
          [ Output {tx = 0x0102, position = 2, amount = 0x0102},
            Output {tx = 0x0102, position = 3, amount = 1}
          ]
    }

-- | An address of 3000 transactions, whose history is in three blocks
-- that a table lists.
sampleLongAddress :: AddressData
sampleLongAddress =
  AddressData
    { key = firstKey,
      received = 3000,
      history = VU.fromList [3000, 2999 .. 1],
      unspent = VU.fromList [Output {tx = 3000, position = 0, amount = 1}],
      spent = VU.empty
    }

-- | The table of the blocks of the history of 'sampleLongAddress', as its
-- record holds it.
historyTable :: Either String ByteString
historyTable = do
  record <- Address.encodeRecord Base sampleLongAddress
  start <- decodeStart Base record
  pure (BS.take (start.historyAt - start.directoryAt) (BS.drop start.directoryAt record))

sampleTxRecords :: VS.Vector TxRecord
sampleTxRecords =
  VS.fromList
    [ TxRecord {txid = sampleTxid, offset = 0x01020304, size = 114, baseSize = 114, inputCount = 2, outputCount = 2},
      TxRecord
        { txid = otherTxid,
          offset = 0x0506,
          size = 0x0708,
          baseSize = 0x0607,
          inputCount = 0x0102,
          outputCount = 1
        }
    ]

sampleSpent :: Spent
sampleSpent = Spent {key = firstKey, tx = 0x01020304, position = 5, amount = 0x060708090a, spender = 0x0b0c0d0e}

sampleSummaryKey :: SummaryKey
sampleSummaryKey =
  SummaryKey
    { hash = sampleBlockHash,
      block = sampleBlockPlace,
      undo = [sampleUndoPlace, Place {file = 4, offset = 0x010203, size = 0x090a}],
      groupSize = 16
    }

-- | The summary of the block of 'sampleEntry': two transactions, three
-- inputs, of which two spend, one group of undo entries, one funding.
sampleSummary :: Summary
sampleSummary =
  Summary
    { entry = sampleEntry (Just sampleUndoPlace),
      places =
        VS.fromList [TxPlace {offset = 0x0102, firstOutput = 0}, TxPlace {offset = 0x01020304, firstOutput = 1}],
      wholeIds =
        VS.fromList
          [ "3d3bb9f126a22948b95ef3469431c6ab228dc0ff7fd80403927a6dd6bab4d50b",
            "d8d7d6d5d4d3d2d1c8c7c6c5c4c3c2c1b8b7b6b5b4b3b2b1a8a7a6a5a4a3a2a1"
          ],
      undoGroups = VS.fromList [sampleUndoGroup],
      txids = encodeTxid (idPrefix sampleTxid) 0 <> encodeTxid (idPrefix otherTxid) 1,
      spenders =
        built (spenderRecord 0x0102030405 sampleSpendingInput <> spenderRecord 7 SpendingInput {tx = 1, input = 1}),
      fundings = BS.pack [1 .. 28],
      spent = built (spentRecord sampleSpent)
    }

-- | Where 'writeSummary' puts the summary of 'sampleSummaryKey' in the
-- folder of an index.
summaryFile :: FilePath -> FilePath
summaryFile folder = summaryPath folder sampleSummaryKey.hash

sampleStamp :: FileStamp
sampleStamp =
  FileStamp
    { device = 0x0102030405060708,
      inode = 0x1112,
      size = 0x01020304,
      modified = 1766300000123456789,
      changed = 1766300000987654321
    }

sampleRemembered :: Remembered
sampleRemembered =
  Remembered
    { node =
        NodeKey {device = 0x0102030405060708, inode = 0x1112131415, magic = 0xd9b4bef9, key = hex "0102030405060708"},
      settled = 0x01020304,
      digest = BS.pack [0 .. 31],
      blockFiles =
        IntMap.fromList
          [ ( 0,
              RememberedFile
                { stamp = sampleStamp,
                  end = 0x01020304,
                  records =
                    [ BlockRecord {place = sampleBlockPlace, header = BS.pack [0 .. 79], txCount = 2},
                      BlockRecord {place = otherBlockPlace, header = BS.pack [80 .. 159], txCount = 0x0102}
                    ]
                }
            ),
            (0x0102, RememberedFile {stamp = sampleStamp, end = 0, records = []})
          ],
      undoFiles =
        IntMap.fromList
          [(3, RememberedFile {stamp = sampleStamp, end = 0x0506, records = [sampleUndoRecord]})],
      pairings =
        Map.fromList
          [ (sampleBlockPlace, [sampleUndoPlace, Place {file = 4, offset = 0, size = 1}]),
            (otherBlockPlace, [])
          ]
    }

sampleUndoRecord :: UndoRecord
sampleUndoRecord = UndoRecord {place = sampleUndoPlace, txCount = 1}

otherBlockPlace :: Place
otherBlockPlace = Place {file = 0, offset = 8, size = 0x0102}

sampleManifest :: Manifest
sampleManifest =
  Manifest
    { height = 0x010203,
      hash = sampleBlockHash,
      txCount = 0x01020304,
      outputCount = 0x0102030405,
      blocks = named "blocks-3.dat",
      txs = named "txs-3.dat",
      ids = named "ids-3.dat",
      spenders = named "spenders-3.dat",
      undoGroups = GroupsFile {name = named "undo-groups-3.dat", groupSize = 16, groups = 0x0102},
      txids = SortedFiles {base = sortedFile "txids-3.dat" "txids-keys-3.dat" 0x010203, recent = Nothing},
      addresses =
        SortedFiles
          { base = sortedFile "addresses-3.dat" "address-keys-3.dat" 0x0102030405,
            recent = Just (sortedFile "addresses-4.dat" "address-keys-4.dat" 0x0102)
          }
    }

-- | Sorted records and their keys, with their checksums.
sortedFile :: String -> String -> Int -> SortedFile
sortedFile recordsName keysName bytesSize =
  SortedFile {records = named recordsName, keys = named keysName, size = bytesSize, checksum = Checksum 0x1112131415161718, keysChecksum = Checksum 0x191a1b1c1d1e1f20}

-- | The raw transaction of 'sampleTxid': two inputs and two outputs.
sampleRaw :: ByteString
sampleRaw =
  hex
    ( "02000000021111111111111111111111111111111111111111111111111111111111111111010000000151feffffff2222222222"
        <> "2222222222222222222222222222222222222222222222222222220203000000ffffffff0250c300000000000001510504030201"
        <> "0000000200510a000000"
    )

sampleRecord :: Record
sampleRecord =
  Record
    { number = 0x01020304,
      position = 2,
      firstOutput = 0x0506,
      kind = SpenderRecord,
      txid = sampleTxid,
      raw = sampleRaw,
      prevs = [Prev {script = sampleScript, value = Satoshi 0x0102030405}, Prev {script = "", value = Satoshi 1}]
    }

sampleJournal :: [JournalEntry]
sampleJournal =
  [ JournalEntry
      { height = 0x010203,
        recordsEnd = 0x0405060708,
        keysEnd = 0x090a,
        lastBlock = 0x0b0c,
        changes =
          [ Changes
              { key = firstKey,
                funded =
                  [ Output {tx = 0x01020304, position = 5, amount = 0x060708090a},
                    Output {tx = 0x01020304, position = 6, amount = 1}
                  ],
                spent = [(Output {tx = 0x0102, position = 0, amount = 0x0304}, 0x01020304)]
              },
            Changes {key = secondKey, funded = [], spent = []}
          ]
      },
    JournalEntry {height = 0x010204, recordsEnd = 0x0405060800, keysEnd = 0x090b, lastBlock = 0x0b0c, changes = []}
  ]

-- | A store whose seen set has two runs.
sampleStoreManifest :: StoreManifest
sampleStoreManifest =
  StoreManifest
    { commit = 12,
      blocks = 241,
      recordsEnd = 0x0102030405,
      keysEnd = 30,
      lastBlock = 17980,
      txidsFile = 12,
      txidsCount = 26,
      spendersFile = 11,
      spendersCount = 4,
      addressesFile = 12,
      addressesBytes = 0x010203,
      journalFile = 10,
      journalBytes = 77,
      checksums =
        Numbered
          { txids = Checksum 0x0102030405060708,
            spenders = Checksum 0x1112131415161718,
            addresses = Checksum 0x2122232425262728,
            journal = Checksum 0xfffefdfcfbfaf9f8
          },
      seen =
        SeenState
          { width = defaultWidth,
            lineage = 0,
            nextRun = 7,
            nextFile = 7,
            runs = [seenRun 4 (Fresh 1) "seen-0-4" 12, seenRun 6 (Fresh 0) "seen-0-6" 3],
            merging = Nothing
          }
    }

-- | A run of the seen set of one file of the whole range, of one block.
seenRun :: Int -> Tier -> String -> Int -> Run
seenRun runNumber runTier fileText fingerprints =
  Run
    { number = runNumber,
      tier = runTier,
      files = [RunFile {name = named fileText, part = wholeRange, count = fingerprints, blocks = 1, checksum = Checksum (0x0706050403020100 + fromIntegral fingerprints)}]
    }

sampleWindow :: [ChainLine]
sampleWindow =
  [ ChainLine {label = "wpkh-0-0102030405060708", used = 3, end = 0x0102},
    ChainLine {label = "pkh-1-a1a2a3a4a5a6a7a8", used = 0, end = 20}
  ]

sampleUnknown :: Map AddressKey Unknown
sampleUnknown = Map.fromList [(firstKey, SeenWhenEntered), (secondKey, SharedKey)]

sampleIds :: Set TxHash
sampleIds = Set.fromList [sampleTxid, otherTxid]

sampleCarried :: Carried
sampleCarried = Carried {reach = 0x01020304, ids = sampleIds}

-- | The account of BIP 84, given as a zpub: its chains are named from the
-- key that the descriptor reads back from it.
sampleDescriptor :: Descriptor
sampleDescriptor = parsed btc bip84Zpub
