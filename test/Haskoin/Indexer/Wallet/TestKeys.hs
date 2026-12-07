{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The extended public keys that the tests of wallet mode read, where
-- each comes from, and the helpers that read a descriptor the test knows
-- to be good.
--
-- * The keys of the wallet of @test\/data\/wallet\/hw-export.jsonl@, a
--   throwaway wallet that @hw@ made from a random seed for these tests,
--   whose master key has the fingerprint @0d434833@. Their addresses are
--   those that @deriveaddresses@ of Bitcoin Core 32.1 gives
--   ("Haskoin.Indexer.Wallet.DeriveSpec").
-- * The keys of BIP 49, BIP 84 and SLIP-132, which their documents give
--   with their first address, all of the seed @abandon ... about@.
-- * The keys of the test vectors of BIP 380 and BIP 389, whose refused
--   key expressions are written around them.
module Haskoin.Indexer.Wallet.TestKeys
  ( -- * The wallet made by hw
    testPkhKey,
    testWpkhKey,
    testWpkhVpub,
    secondTestPkhKey,
    mainPkhKey,
    mainWpkhKey,
    cashPkhKey,

    -- * Keys of the BIPs and of SLIP-132
    bip49Tpub,
    bip49Upub,
    bip84Xpub,
    bip84Zpub,
    slip132Xpub,
    slip132Ypub,
    bip380Xpub,
    bip389Xpub,

    -- * Reading them
    parsed,
    chainOf,
  )
where

import Data.List (find)
import Data.Text (Text)
import Haskoin.Indexer.Wallet.Descriptor (Branch, Chain (..), Descriptor (..), parseDescriptor)
import Haskoin.Network.Data (Network)

-- | The key of @[0d434833\/44h\/1h\/0h]@, the first account of type @pkh@
-- of the test networks of the wallet of @hw@.
testPkhKey :: Text
testPkhKey = "tpubDCpmJuXSTGSqj7FF76maHntnD37P3yVbuePVvgRu6NhHZh4uk4LSDYDL4Fsrons99RwNeafoSCi28sa6C6MqVDVNr4X37Kh1A1bmZfm69gm"

-- | The key of @[0d434833\/84h\/1h\/0h]@, the first account of type @wpkh@
-- of the test networks of the wallet of @hw@.
testWpkhKey :: Text
testWpkhKey = "tpubDD7F3M2NNQsKm86zYcfCD8QeTCkYdn92knMsh6AVmro1qkSxbUwrK2QU3p2yysteUPBvFFfxZQQ3zZ8QgkxNC5pntKHL88RW9T8PdVbz53E"

-- | 'testWpkhKey' as a key of SLIP-132, as @hw portfolios --verbose@
-- writes it.
testWpkhVpub :: Text
testWpkhVpub = "vpub5Z55umrrMmpunjXuRi6rb2tGn9Mzm9eyNvj8mkKafwHMzG9o1wmdvTRMmN32TZdZsCRQ8ixy6yruXoQfrWH6iB1J639BGn8J23Qh6K8aKQY"

-- | The key of @[0d434833\/44h\/1h\/1h]@, the account of type @pkh@ of the
-- second portfolio of the wallet of @hw@, on the test networks.
secondTestPkhKey :: Text
secondTestPkhKey = "tpubDCpmJuXSTGSqmyfJdqSakxyEihgz4Er7UNDnNQoECs7UVn1BMFxsf8biXJrgkr4u69mUjYpvwrwDRhdpjYPEaiNaNFJrwfy6GGrWJbfKQR8"

-- | The key of @[0d434833\/44h\/0h\/0h]@, of the wallet of @hw@ on mainnet.
mainPkhKey :: Text
mainPkhKey = "xpub6DXtddSPcqiwFhHFBzGcff2cj6atTq1TkjcNcXqMYYeSjDjHDAyZYWSWzHyCmm5wL73gtEtgSiuvucthV2LuUVZzot2dWPoJZDBdtDMJ4DJ"

-- | The key of @[0d434833\/84h\/0h\/0h]@, of the wallet of @hw@ on mainnet.
mainWpkhKey :: Text
mainWpkhKey = "xpub6BkrKHPPhozKRRNcwa7bqbj1TM4mDoNeh7v5XyGaT3Z8biYruGVEM5ivfZUeowyaud9D76pjRLd2Ytuhy9zPWAzUerjSrfJfpYCPTs6TK6A"

-- | The key of @[0d434833\/44h\/145h\/0h]@, of the wallet of @hw@ on Bitcoin
-- Cash.
cashPkhKey :: Text
cashPkhKey = "xpub6BtvKhK2TTUSU9inijXgkuWApwCmQm5qAuTXBcAngweSWJ1wshvRj8o1fB55LYkbg66p8woY9Q8zFzf6HN2XjdVLVJ1iRQmkUkaMVR5XzfE"

-- | The account key @m\/49'\/1'\/0'@ of BIP 49, as a @tpub@: 'bip49Upub'
-- with the version bytes of BIP 32.
bip49Tpub :: Text
bip49Tpub = "tpubDD7tXK8KeQ3YY83yWq755fHY2JW8Ha8Q765tknUM5rSvjPcGWfUppDFMpQ1ScziKfW3ZNtZvAD7M3u7bSs7HofjTD3KP3YxPK7X6hwV8Rk2"

-- | The account key @m\/49'\/1'\/0'@ of BIP 49, as its test vectors give it.
bip49Upub :: Text
bip49Upub = "upub5EFU65HtV5TeiSHmZZm7FUffBGy8UKeqp7vw43jYbvZPpoVsgU93oac7Wk3u6moKegAEWtGNF8DehrnHtv21XXEMYRUocHqguyjknFHYfgY"

-- | The account key @m\/84'\/0'\/0'@ of BIP 84, as an @xpub@: 'bip84Zpub'
-- with the version bytes of BIP 32.
bip84Xpub :: Text
bip84Xpub = "xpub6CatWdiZiodmUeTDp8LT5or8nmbKNcuyvz7WyksVFkKB4RHwCD3XyuvPEbvqAQY3rAPshWcMLoP2fMFMKHPJ4ZeZXYVUhLv1VMrjPC7PW6V"

-- | The account key @m\/84'\/0'\/0'@ of BIP 84 and of the test vectors of
-- SLIP-132.
bip84Zpub :: Text
bip84Zpub = "zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs"

-- | The account key @m\/44'\/0'\/0'@ of the test vectors of SLIP-132.
slip132Xpub :: Text
slip132Xpub = "xpub6BosfCnifzxcFwrSzQiqu2DBVTshkCXacvNsWGYJVVhhawA7d4R5WSWGFNbi8Aw6ZRc1brxMyWMzG3DSSSSoekkudhUd9yLb6qx39T9nMdj"

-- | The account key @m\/49'\/0'\/0'@ of the test vectors of SLIP-132.
slip132Ypub :: Text
slip132Ypub = "ypub6Ww3ibxVfGzLrAH1PNcjyAWenMTbbAosGNB6VvmSEgytSER9azLDWCxoJwW7Ke7icmizBMXrzBx9979FfaHxHcrArf3zbeJJJUZPf663zsP"

-- | The extended public key of the test vectors of BIP 380, at depth 4.
bip380Xpub :: Text
bip380Xpub = "xpub6ERApfZwUNrhLCkDtcHTcxd75RbzS1ed54G1LkBUHQVHQKqhMkhgbmJbZRkrgZw4koxb5JaHWkY4ALHY2grBGRjaDMzQLcgJvLJuZZvRcEL"

-- | The master key of the test vectors of BIP 389, whose refused
-- multipath forms are written around it.
bip389Xpub :: Text
bip389Xpub = "xpub661MyMwAqRbcFW31YEwpkMuc5THy2PSt5bDMsktWQcFF8syAmRUapSCGu8ED9W6oDMSgv6Zz8idoc4a6mr8BDzTJY47LJhkJ8UB7WEGuduB"

-- | The descriptor of a line that the test knows to be good: a refusal
-- there is a mistake in the test, which stops it.
parsed :: Network -> Text -> Descriptor
parsed network line = either (error . ("a line of the test is refused: " <>) . show) id (parseDescriptor network line)

-- | The chain of a branch of a descriptor that the test knows to have it.
chainOf :: Branch -> Descriptor -> Chain
chainOf branch descriptor = maybe (error ("no chain " <> show branch)) id (find (\chain -> chain.branch == branch) descriptor.chains)
