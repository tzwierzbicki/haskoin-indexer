# The compression of the answers

What to know before work on the gzip kernel (`cbits/haskoin_indexer_gzip.c`),
its binding `Kernel.Gzip` or the middleware (`Web.Compress`). The design and the measures: `docs/design/http.md`, "The
gzip of the indexer". The rules of the store: `web.md`.

- The cost of the search is misses of the first cache, not work: before the
  table held bits of the hash beside each place, 14 `HASH_BITS` took 40 %
  more time than 13 for a page of 200,000 transactions, and saved nothing.
- A shorter repeat (`SHORTEST` 5) makes hex longer and slower. Judge a
  change on whole pools of answers of transactions, never on text, and
  alone on the machine: beside builds, the same code took up to twice the time.
- `callFrom` of `WebCalls` checks `Content-Length` and leaves it out of the
  headers of its reply: read `responseHeaders` for it (`askedBy` of
  `CompressSpec`).
- The server compresses nothing for the loopback: ask 127.0.0.1 from another
  address of the machine (`source_address` of Python's `http.client`).
