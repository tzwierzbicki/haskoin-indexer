# The standard: what the benchmark measures, on what, and from which change
# on it speaks. A change of anything here but the limits makes the results
# of another day no longer comparable: raise STANDARD with it.
STANDARD = 2

# ---------------------------------------------------------------- the limits
#
# The one place of the limits of the report, as shares: 0.02 is 2 %. They
# must be above what two runs of the same build differ by: the figures in
# brackets, the most of the 4 pairs of runs of one build of 2026-12-24.

# The score of the whole (0.3 %)
ALL_LIMIT = 0.01
# The score of an area (1.0 %)
SCORE_LIMIT = 0.02
# A single test, a load (7 %). The repeats of the two builds must lie apart
# as well
TEST_LIMIT = 0.08
# A route asked one request at a time, for a fraction of a second (10 %; its
# processor time, 14 %, but only 11 % with the repeats apart)
ROUTE_LIMIT = 0.12
# Two routes whose time swings from one request to the next, for the same work,
# when the server has several cores: 0.19 to 0.61 ms, and 0.40 to 1.1 ms. The
# medians of two runs of one build are up to 45 % and 25 % apart, and more
# repeats help little. The fastest answers of their series are 1 % and 5 %
# apart at most: they are a test of their own, with the limit of a route and a
# part in the scores (report.with_fastest). Every run holds them, so a route that
# joins these needs no new run. The other routes gain nothing from it
HISTORY = "GET /address/ADDRESS/transactions: 1,000 transactions, 0 unspent: limit=0"
UNSPENT = "GET /address/unspent: tb1p0nh8s5ap… (2,227,769 transactions, 2,227,769 unspent): 100 after 50,000"
FASTEST = (HISTORY, UNSPENT)
# The measures that differ more from one run to the next, by their nature:
# they have a limit of their own, and no part in the scores. A test whose
# speed is one of them has no part in the score of the processor time either.
# With 64 clients, the server gives 51 to 73 answers of blocktxs a second and
# keeps only 2 of its 4 cores busy. The server settles at 210, 260 or 340 MiB
# when it starts, for the same live data. A cold balance is one read of the
# drive, 13 % apart. The scan of the same 60 files takes 16.5 s of the processor
# in most runs, and 18 to 28 s in 5 of 27
SERVER = "the server of the requests"
OWN_LIMITS = {
    ("blocktxs, 64 clients", "speed"): 0.35,
    (HISTORY, "speed"): 0.5,
    (UNSPENT, "speed"): 0.35,
    ("bal1, cold, 1 client", "speed"): 0.25,
    ("scan of recent blocks of mainnet", "cpu"): 0.25,
    (SERVER, "peak"): 0.7}
# The bytes allocated and the reads for a request, and the live data (0.4 %,
# and 2 % for the reads of a few routes)
WORK_LIMIT = 0.02
# The largest resident memory
MEMORY_LIMIT = 0.05
# The bytes written to the drive by a first sync of wallet mode (4 % between
# syncs, 1.8 % between runs: the system decides when it writes a page of a file
# that is deleted later)
WRITTEN_LIMIT = 0.05
# The score of an area that has no part in that of all: a first sync of wallet
# mode, one long test (2.5 % between runs, in time and in processor time)
APART_LIMIT = 0.03
# The yardstick, against its kept figure and from the start of a run to its end
YARDSTICK_LIMIT = 0.02
# The cores that other programs may keep busy, before a run and during a test
OTHER_CORES = 0.5

# ---------------------------------------------------------------- the areas

BUILD, SMALL, LISTS, HUGE, COMPRESSION, COLD, FOLLOWER = AREAS = [
    "first build", "small requests", "lists of 100", "huge pages", "compression", "cold files", "follower"]
# The area that only --area gives: it has a score of its own, and no part in a
# whole run nor in the score of all, which stay those of the runs before it
WALLET = "wallet sync"
APART = [WALLET]
# The words of --area
AREA_WORDS = {"build": BUILD, "small": SMALL, "lists": LISTS, "huge": HUGE, "compression": COMPRESSION, "cold": COLD, "follower": FOLLOWER, "wallet": WALLET}

# ---------------------------------------------------------------- the first build

# Mainnet cut at height 300,000, which the node's files 0 to 139 hold
MAINNET_BEST = "000000000000000082ccf8f1557c5d40b21edabb18d2d691cfbf87118bac7254"
MAINNET_FILES = (0, 139)
# Files of recent blocks, with SegWit and Taproot
SCAN_FILES = (5500, 5559)
# The best block of testnet4, at height 167,876: the index holds the blocks
# up to 100 below it, and the tip layer the others
TESTNET4_BEST = "000000000003e2aebcf80a0d841334853eccc9916c4d507c6b6c854b135bd197"
TESTNET4_HEIGHT = 167_876
UNSETTLED = 100
BUILD_REPEATS = 3
BUILD_MEMORY = "12G"

# ---------------------------------------------------------------- the requests

# The memory limit of the server
SERVER_MEMORY = "8G"
# Each load: seconds before the measure, and of the measure
WARMUP, DURATION = 1, 3
# The whole series of loads and of routes is done so many times
PASSES = 2
# Each route is asked, one request at a time, for about so many seconds, within
# these bounds of the count, and so many times in a pass: a median of one
# short series moved by 5 to 40 % from one run to the next
ROUTE_SECONDS, ROUTE_TIMES, ROUTE_ROUNDS = 0.12, (8, 800), 2
# Up to these bytes, the answer of a route is a small one, and a list
SMALL_BYTES, LIST_BYTES = 8_000, 1_000_000
# The clients of each workload (bench/check/store_load.py says what each asks)
MANY, FEW = [1, 4, 64], [1, 4]
LOADS = {
    "health": (SMALL, MANY), "blocks": (SMALL, MANY), "tx1": (SMALL, MANY), "bal1": (SMALL, MANY), "addrtx": (SMALL, MANY),
    "tx100": (LISTS, MANY), "raw100": (LISTS, MANY), "bal100": (LISTS, MANY), "unspent100": (LISTS, MANY), "sync": (LISTS, MANY + [128]),
    "blocktxs": (HUGE, MANY), "heavytxs": (HUGE, FEW), "heavyunspent": (HUGE, FEW)}
# The sync again, compressed
CODINGS = ["gzip", "zstd"]
CODING_CLIENTS = [4, 64]
# Light requests a second, beside so many clients of the heavy pages
MIXED_RATE, MIXED_CLIENTS = 10_000, 2

# Requests whose files are not in memory, as most of them are on mainnet, whose
# files take 1,060 GB: how many a round asks one by one, all the files dropped
# from memory before each, and how many it asks at once, the files dropped
# before the first. With more of them, most would find the pages that another
# one read: 250 requests `tx100` read a third of what each reads alone. The
# huge pages are asked one by one only
COLD_LOADS = {
    "tx1": (150, 3000), "bal1": (150, 4000), "addrtx": (150, 1500), "tx100": (60, 250), "raw100": (60, 400), "bal100": (60, 300), "unspent100": (40, 200),
    "sync": (200, 2000), "blocktxs": (20, 0), "heavytxs": (10, 0)}
COLD_CLIENTS = [4, 64]
COLD_ROUNDS = 6
# The reads of the drive alone, one after another: when they moved, the drive did
DRIVE, DRIVE_READS = "one read of the drive, without the server", 2000

# ---------------------------------------------------------------- the follower

# On an index that ends so many blocks below the best one, the follower
# starts with FOLLOWER_START of them in its tip layer, then takes the others
# one by one. It keeps as many as it started with, and folds each
# FOLLOWER_FOLD blocks: 3 folds
FOLLOWER_UNSETTLED, FOLLOWER_START, FOLLOWER_FOLD = 1000, 700, 100
FOLLOWER_REPEATS = 5

# ---------------------------------------------------------------- the first sync of wallet mode

# The accounts m/44'/1'/0', m/49'/1'/0' and m/84'/1'/0' of the public test
# wallet of BIP 39 ("abandon" 11 times, then "about", no passphrase)
WALLET_ACCOUNTS = [
    "pkh([73c5da0a/44h/1h/0h]tpubDC5FSnBiZDMmhiuCmWAYsLwgLYrrT9rAqvTySfuCCrgsWz8wxMXUS9Tb9iVMvcRbvFcAHGkMD5Kx8koh4GquNGNTfohfk7pgjhaPCdXpoba/<0;1>/*)",
    "sh(wpkh([73c5da0a/49h/1h/0h]tpubDD7tXK8KeQ3YY83yWq755fHY2JW8Ha8Q765tknUM5rSvjPcGWfUppDFMpQ1ScziKfW3ZNtZvAD7M3u7bSs7HofjTD3KP3YxPK7X6hwV8Rk2/<0;1>/*))",
    "wpkh([73c5da0a/84h/1h/0h]tpubDC8msFGeGuwnKG9Upg7DM2b4DaRqg3CUZa5g8v2SRQ6K4NSkxUgd7HsL2XVWbVm39yBA4LAxysQAm397zwQSQoQgewGiYZqrA9DsP4zbQ1M/<0;1>/*)"]
# What the indexer is asked once the sync has ended, for the comparison of two
# builds whose files have another format. The first address of each account
WALLET_FIRST = ["mkpZhYtJu2r87Js3pDiWJDmPte2NRZ8bJV", "2Mww8dCYPUpKHofjgcXcBCEGmniw9CoaiD2", "tb1q6rz28mcfaxtmd6v789l9rrlrusdprr9pqcpvkl"]
WALLET_QUESTIONS = [f"/address/{what}?addresses={','.join(WALLET_FIRST)}" for what in ("balances", "unspent")] + [f"/address/{address}/transactions" for address in WALLET_FIRST]
WALLET_REPEATS = 2
SYNC, SYNC_NODE = "first sync of testnet4 in wallet mode", "the node of the first sync"
# The memory limit of the indexer, and that of the node
WALLET_MEMORY = "8G"
# The seconds between two questions whether a sync has ended
WALLET_POLL = 0.1
# The seconds after which a sync, a start of the node and a stop of it have failed
WALLET_LIMIT, NODE_START, NODE_STOP = 600, 120, 120
