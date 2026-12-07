{-# LANGUAGE OverloadedStrings #-}

-- | The message of each refusal, as the user reads it. None names a key
-- or an address.
module Haskoin.Indexer.Wallet.Descriptor.RefusalSpec (spec) where

import Control.Monad (forM_)
import Data.Text (Text)
import Haskoin.Indexer.Wallet.Descriptor.Refusal
import Test.Hspec

spec :: Spec
spec = do
  describe "refusalText" $
    forM_ lineMessages $ \(refusal, message) ->
      it ("says why it refuses " <> show refusal) $
        refusalText refusal `shouldBe` message
  describe "inputRefusalText" $
    forM_ inputMessages $ \(refusal, message) ->
      it ("says why it refuses " <> show refusal) $
        inputRefusalText refusal `shouldBe` message

-- | Each reason about a line, with its message.
lineMessages :: [(Refusal, Text)]
lineMessages =
  [ (ChecksumLength 7, "The checksum after # has 7 characters, and a checksum has 8."),
    (ChecksumWrong, "The checksum after # does not match the descriptor: a character of the descriptor or of its checksum is wrong."),
    (SeveralChecksums, "The descriptor has more than one #."),
    (ForeignCharacter, "The descriptor holds a character that no descriptor uses."),
    (UnclosedParenthesis, "A parenthesis of the descriptor does not close at its end."),
    (Taproot, "This version of the indexer does not follow taproot accounts (tr)."),
    (Multisig, "This version of the indexer does not follow multisig accounts."),
    (OtherScript ["sh", "pkh"], "This version of the indexer follows the descriptors pkh(KEY), wpkh(KEY) and sh(wpkh(KEY)) only, and this one is sh(pkh(...))."),
    (SegwitOnCash "bch", "Bitcoin Cash has no segwit: on bch the indexer follows pkh descriptors only."),
    (TypesDisagree "zpub" "wpkh" "pkh", "The key is a zpub, which says wpkh, inside a descriptor pkh: the two types disagree."),
    (OriginNotClosed, "The origin of the key opens with [ and does not close with ]."),
    (BadFingerprint, "The fingerprint at the start of the origin must be 8 hexadecimal digits."),
    (BadOriginStep, "A step of the origin must be a number below 2147483648, followed by h or ' when it is hardened."),
    (KeyMissing, "The descriptor has no key."),
    (KeyDamaged, "The extended key does not read: one of its characters is wrong, missing or extra."),
    (KeyNotExtended, "The key is not an extended public key, such as an xpub or a tpub: the indexer follows accounts, not single keys."),
    (PrivateKey, "The line holds a private key. Give the extended public key of the account instead: the indexer never needs a private key."),
    (UnknownVersion, "The extended key has version bytes that the indexer does not know: it reads xpub, ypub, zpub, tpub, upub and vpub."),
    (KeyOfOtherNetwork True "btctest4", "The key is a key of mainnet (xpub, ypub or zpub), and the index is of the test network btctest4."),
    (KeyOfOtherNetwork False "btc", "The key is a key of the test networks (tpub, upub or vpub), and the index is of btc."),
    (KeyInvalid, "The extended key does not hold a valid public key."),
    (ChainUnderivable 1, "The key cannot derive the addresses of its chain /1: BIP 32 gives no key at that step, or the key is too deep (depth 254 or more)."),
    (BareKey, "An xpub or a tpub alone does not say the type of its addresses. Write it as a descriptor: pkh(KEY/<0;1>/*) for legacy addresses, wpkh(KEY/<0;1>/*) for native segwit, sh(wpkh(KEY/<0;1>/*)) for nested segwit."),
    (HardenedAfterKey, "A step after the key is hardened (h or '): the indexer holds no private key, so it derives only steps that are not hardened."),
    (NotAccountPath, "After its key, a descriptor must end in /<0;1>/* for both chains of an account, or in /0/* or /1/* for one chain."),
    (OneChain 0, "This line gives the receiving chain (/0/*) of an account, and no line gives its change chain (/1/*): give both, or write /<0;1>/*."),
    (OneChain 1, "This line gives the change chain (/1/*) of an account, and no line gives its receiving chain (/0/*): give both, or write /<0;1>/*."),
    (BrokenJson, "The line starts with { but is not a JSON object."),
    (RecordWithoutType, "The JSON record has no type."),
    (FieldNotText "network", "The field network of the JSON record is not a text."),
    (RecordWithoutKey, "The xpub record has no key in its field ref."),
    (RecordWithoutOrigin, "The xpub record has no origin, and its key does not say the type of its addresses."),
    (BadRecordOrigin, "The origin of the xpub record is not a descriptor without its key, such as wpkh([d34db33f/84h/0h/0h]).")
  ]

-- | Each reason about the input, with its message.
inputMessages :: [(InputRefusal, Text)]
inputMessages =
  [ (OnLine 3 Taproot, "Line 3: This version of the indexer does not follow taproot accounts (tr)."),
    (NoAccount "btcreg", "The input holds no account of btcreg, the network of the index."),
    (TooLarge 64, "The input is larger than 64 MiB: it is neither a file of descriptors nor an export of hw."),
    (NotUtf8, "The input is not text in UTF-8."),
    -- 0o644 = 420
    ( OpenToOthers "wallet.txt" 420,
      "wallet.txt is open to other users (mode 644), and it holds the keys of the wallet: they could read them, or change the accounts. Make it private with chmod 600, or give the descriptors on standard input."
    ),
    (CannotRead "wallet.txt" "does not exist", "wallet.txt cannot be read (does not exist).")
  ]
