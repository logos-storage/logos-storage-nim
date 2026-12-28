# Logos Storage Library

Logos Storage exposes a C binding that serves as a stable contract, making it straightforward to integrate Logos Storage into other languages such as Go.

[nim-ffi](https://github.com/logos-messaging/nim-ffi) generates the binding and supplies the FFI runtime: a worker thread, a request queue, the CBOR wire and an event thread. [logos-delivery](https://github.com/logos-messaging/logos-delivery) uses the same approach.

## Layout

| File | Holds |
| --- | --- |
| `declare_lib.nim` | `declareLibrary("storage", Storage)` and the `Storage` alias the generated C type names follow |
| `node_factory.nim` | `createStorage`, which turns the configuration JSON into a `StorageServer`. No FFI pragmas, so the unit tests drive it directly |
| `events.nim` | The `{.ffiEvent.}` declarations |
| `storage_api/*.nim` | One module per area; every entry point is a `{.ffi.}` proc |
| `libstorage.nim` | Imports the API modules and calls `genBindings()` last |
| `libstorage.h` | Includes the generated header and declares the synchronous entry points |

## Build

```bash
make libstorage           # dynamic (.so/.dylib/.dll)
make STATIC=1 libstorage  # static (.a)
```

The build writes `library/generated/storage.h` and its TinyCBOR helpers. Git ignores that directory, so build the library before you compile against `library/libstorage.h`.

The generated header includes `<tinycbor/cbor.h>`. Compile and link the TinyCBOR sources that nim-ffi vendors in `nimbledeps/pkgs2/ffi-*/ffi/codegen/templates/cpp/vendor/tinycbor`, as the `testLibstorageC` target in the `Makefile` does. The release archive and the nix package ship those sources in `include/tinycbor/`.

## Call model

Every entry point except `storage_version` and `storage_revision` is asynchronous. A call encodes its arguments, hands them to the worker thread and returns at once; the answer arrives on the result callback. A non-zero return means the send failed and the callback has already fired with the error.

```mermaid
sequenceDiagram
    autonumber
    actor App as App/User
    participant Go as Go Wrapper
    participant C as C API (generated/storage.h)
    participant Q as nim-ffi request queue
    participant Thr as FFI thread
    participant Eng as StorageServer

    App->>Go: Start
    Go->>C: storage_ctx_start
    C->>Q: encode + enqueue
    C-->>Go: 0
    Go->>App: Unblock
    Q->>Thr: dequeue
    Thr->>Eng: execute (async)
    Eng-->>Thr: result ready
    Thr-->>C: reply callback
    C-->>Go: decoded reply
    Go-->>App: done
```

The result callback receives one of:

- `RET_OK` (0): terminal, `reply` carries the decoded answer
- `RET_ERR` (1): terminal, `err_msg` carries the reason
- `RET_MISSING_CALLBACK` (2): no callback was passed
- `NIMFFI_RET_STALE_WARN` (3): non-terminal ping every 5s while the handler runs. The generated typed wrappers swallow it; only the raw exports see it.

The generated header offers two layers. Use the typed `storage_ctx_*` wrappers: they encode the request, decode the reply and hand it to you as a C struct. The raw `storage_*` exports take a CBOR buffer and exist for a host that encodes the wire itself.

Reply values and error strings belong to the binding and live only for the duration of the callback, so copy what you keep. Request-side strings are borrowed `const char*` values.

## Lifecycle

```c
StorageCtx *ctx = NULL;  // filled by the create callback

storage_ctx_create(config_json, on_created, user_data);
storage_ctx_start(ctx, on_reply, user_data);
storage_ctx_stop(ctx, on_reply, user_data);
storage_ctx_destroy(ctx);
```

- A node starts and stops once. After `storage_ctx_stop`, it cannot start again.
- To run a node again, destroy the context and create a new one.
- Wait for the reply of `storage_ctx_stop` before you call `storage_ctx_destroy`.
- `storage_ctx_destroy` closes the node and frees the context. There is no other teardown call.
- `storage_ctx_destroy` is synchronous. When it returns `RET_OK`, the context is gone and no callback fires again.


## Entry points

`storage_ctx_<name>(ctx, args..., on_reply, user_data)` for every row below. Each answers `Result[string, string]` unless stated otherwise.

| Wrapper | Arguments | Returns |
| --- | --- | --- |
| `storage_ctx_start` | | empty |
| `storage_ctx_stop` | | empty |
| `storage_ctx_repo` | | the data directory |
| `storage_ctx_spr` | | the Signed Peer Record URI |
| `storage_ctx_peer_id` | | the libp2p peer identity |
| `storage_ctx_debug` | | node information as JSON |
| `storage_ctx_peer_debug` | `peerId` | a peer record as JSON, with `storage_enable_api_debug_peers` |
| `storage_ctx_recheck_reachability` | | empty |
| `storage_ctx_get_metrics` | | the metrics registry as JSON |
| `storage_ctx_log_level` | `logLevel` | empty |
| `storage_ctx_connect` | `peerId`, `peerAddresses` | empty |
| `storage_ctx_upload_init` | `filepath`, `chunkSize`, `advertise` | the session id |
| `storage_ctx_upload_chunk` | `sessionId`, `data` | empty |
| `storage_ctx_upload_finalize` | `sessionId` | the CID |
| `storage_ctx_upload_cancel` | `sessionId` | empty |
| `storage_ctx_upload_file` | `sessionId` | the CID |
| `storage_ctx_download_init` | `cid`, `chunkSize`, `local`, `isPrivate`, `advertise` | empty |
| `storage_ctx_download_chunk` | `cid` | the chunk as `NimFfiBytes`, empty at EOF |
| `storage_ctx_download_stream` | `cid`, `chunkSize`, `filepath` | empty |
| `storage_ctx_download_cancel` | `cid` | empty |
| `storage_ctx_download_manifest` | `cid`, `isPrivate`, `advertise` | the manifest as JSON |
| `storage_ctx_list` | | every stored manifest as JSON |
| `storage_ctx_space` | | the quota figures as JSON |
| `storage_ctx_delete` | `cid` | empty |
| `storage_ctx_fetch` | `cid`, `isPrivate`, `advertise` | the manifest as JSON |
| `storage_ctx_exists` | `cid` | `"true"` or `"false"` |
| `storage_ctx_get_advertise` | `cid` | `"true"` or `"false"` |
| `storage_ctx_set_advertise` | `cid`, `advertise` | the new setting |
| `storage_ctx_name_publish` | `label`, `cid`, `seqnum` | the name key |
| `storage_ctx_name_stop_publishing` | `label` | empty |
| `storage_ctx_name_refresh` | `nameKey`, `record` | empty |
| `storage_ctx_name_list` | | the names the node publishes as JSON |
| `storage_ctx_name_resolve` | `nameKey` | the CID, empty when the DHT doesn't have a name record |
| `storage_ctx_name_is_key` | `nameKey` | `"true"` or `"false"` |
| `storage_ctx_name_resolve_key` | `peerId`, `label` | the CID, empty when the DHT doesn't have a name record |

`chunkSize` defaults to the block size (`1024 * 64` bytes) when it is 0. `local` restricts a download to the local store. `isPrivate` downloads over the Mix transport, and it must match the setting of an open session for the same `cid`. When `advertise` is `false`, the node does not announce the dataset to the DHT and does not serve it to peers. When no session is open for the `cid`, `download_stream` opens its own session as a direct, advertised download from the network.

`recheck_reachability` starts a test of the node's public addresses and returns at once. For example, call it after the user opens a port. If the node rechecks the reachability manually while an AutoNAT check is already running, the node will not start a new check. Call it again if the check in progress returns `NotReachable`. Read the result in `nat.reachability` of `storage_ctx_debug`. The call fails when the node has no AutoNAT client, for example with `nat` set to `extip:<IP>`.

### Synchronous entry points

`libstorage.h` declares them, not the generated header. They need no context and no callback. The returned buffer is thread-local and lives until the next synchronous call on that thread, so copy it.

```c
const char *storage_version(void);
const char *storage_revision(void);
```

## Events

Progress reaches the host through the nim-ffi event thread rather than the result callback. Register one listener per event on the context; the callback must be fast, non-blocking and thread-safe.

```c
uint64_t id = storage_ctx_add_on_download_chunk_listener(ctx, on_chunk, user_data);
storage_ctx_remove_event_listener(ctx, id);
```

| Event | Payload | Fired by |
| --- | --- | --- |
| `on_download_chunk` | `cid`, `data` | `storage_download_stream`, once per chunk |
| `on_download_done` | `cid`, `error` | `storage_download_stream`, once after the last chunk; empty `error` on success |
| `on_upload_progress` | `sessionId`, `storedBytes` | `storage_upload_file`, once per stored block |

The event queue has 1024 slots. When a slow listener lets it fill, nim-ffi drops the event and marks the context stuck. A stuck context refuses every new request until it is destroyed. Copy the payload and return.

Replies and events come from two different threads. The reply of `storage_download_stream` can reach the host before its last `on_download_chunk` events. Wait for `on_download_done`, which comes after the last chunk on the same queue, when the host needs every chunk before it continues.

## Upload

Two ways to store a file.

Via chunks, where `filepath` is the data file name:
`upload_init` opens a session, `upload_chunk` feeds it, `upload_finalize` returns the CID, `upload_cancel` drops it.

Directly from disk, where `filepath` is an absolute path:
`upload_init` opens a session, `upload_file` streams the file and returns the CID.

## Download

Via chunks: `download_init` opens the session, `download_chunk` returns the next chunk, and an empty reply means EOF. `download_cancel` drops the session.

While `download_init` searches the network for `cid`, `download_cancel` stops the search and `download_init` returns an error. A second `download_init` for the same `cid` returns an error during this search.

Via stream: `download_stream` opens the session when none exists and reads to the end. It fires `on_download_chunk` for every chunk and writes to `filepath` when it is set. `download_cancel` closes the stream, and `download_stream` then returns.

## Names

The name API lets you point a DHT key, represented as a CID, to a dataset CID. The node signs its names with its own private key. Its peer ID has the matching public key.

- A `nameKey` is the DHT key of a name, encoded as a CID string.
- A `label` is a UTF-8 string of 1 to 256 bytes.
- A `peerId` is the peer ID of the publisher.

`name_publish` signs a name record for the `label` and the `cid`, persists it and advertises it in the DHT. The node advertises it again every 4 hours and after a restart. The name record expires after 8 hours.

- `seqnum` is the sequence number of the name record. When it is 0, the node takes the current Unix time in seconds.
- The call fails when `seqnum` is lower than the one of the stored name record.
- The call fails when `seqnum` is equal to the one of the stored name record and `cid` is another CID. So two calls with `seqnum` 0 and two CIDs in the same second: the second one fails.
- The call succeeds when the name record is persisted, even if the DHT doesn't take it. The next republish advertises it again.

`name_stop_publishing` deletes the persisted name record of the `label`. The node stops advertising it. The name record stays in the DHT until it expires.

`name_list` returns the names the node publishes: one entry per `label`, with its `cid` and its `nameKey`.

`name_refresh` advertises the `record` in the DHT without persisting it. Name records must be provided in their canonical CBOR serialization, in base64Url encoding. The call fails when the `record` is not valid for the `nameKey`, when the node holds a newer one, or when no peer stores it.

`name_resolve` and `name_resolve_key` read the name record in the DHT and return its CID. They return an empty string when the DHT doesn't have a name record.

`name_is_key` tells if a string is a name key, without the DHT. A dataset CID is not a name key.

Every other call fails when a `nameKey`, a `label`, a `peerId` or a `cid` is not valid.

## Go wrapper

A Go wrapper is available [here](https://github.com/logos-storage/logos-storage-go-bindings).

## Rust Wrapper

A Rust wrapper is available [here](https://github.com/nipsysdev/storage-rust-bindings).
