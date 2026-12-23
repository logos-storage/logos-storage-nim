## Logos Storage
## Copyright (c) 2026 Status Research & Development GmbH
## Licensed under either of
##  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
##  * MIT license ([LICENSE-MIT](LICENSE-MIT))
## at your option.
## This file may not be copied, modified, or distributed except according to
## those terms.

{.push raises: [].}

import std/[algorithm, hashes, sequtils, sets]

import pkg/chronos
import pkg/libp2p
import pkg/questionable
import pkg/questionable/results
import pkg/stew/[byteutils, endians2]

import ../blocktype as bt
import ../discovery
import ../errors
import ../logutils
import ../peertransport
import ../rng
import ../stores/blockstore

import ./coders
import ./manifest
import ./store

export coders, manifest, store

logScope:
  topics = "storage manifestprotocol"

const
  ManifestProtocolCodec* = "/storage/manifest/1.0.0"
  ManifestMaxCidSize = 512
  ManifestMaxDataSize = 65536 # 64KB

  DefaultManifestRetries* = 10
  DefaultManifestRetryDelay* = 3.seconds
  DefaultManifestFetchTimeout* = 30.seconds
  MaxProvidersPerReply* = 32
  MaxConcurrentManifestFetches* = 5
  ManifestConcurrentFetchBudget* = 25

type
  ManifestProtocol* = ref object of LPProtocol
    localStore*: BlockStore
    discovery*: Discovery
    retries*: int
    retryDelay*: Duration
    fetchTimeout*: Duration
    activeSearches: int

  ManifestFetchStatus* = enum
    Found = 0
    NotFound = 1

  ProviderKey = object
    peerId: PeerId
    addrs: seq[string]

  ProviderEntry = object
    record: PeerRecord
    key: ProviderKey

  ReplyBucket = object
    providers: seq[ProviderEntry]
    taken: int

proc hash(key: ProviderKey): Hash =
  var h: Hash = 0
  h = h !& hash(key.peerId)
  h = h !& hash(key.addrs)
  !$h

proc providerKey(peer: PeerRecord, useMix: bool): ProviderKey =
  let rawAddrs =
    if useMix:
      normalizedMixAddresses(peer.peerId, peer.addresses.mapIt(it.address))
    else:
      peer.addresses.mapIt(it.address)
  var addrs = newSeqOfCap[string](rawAddrs.len)
  for address in rawAddrs:
    addrs.add(string.fromBytes(address.data.buffer))
  addrs.sort()
  ProviderKey(peerId: peer.peerId, addrs: addrs.deduplicate(isSorted = true))

proc writeManifestResponse(
    conn: Connection, status: ManifestFetchStatus, data: seq[byte] = @[]
) {.async: (raises: [CancelledError, LPStreamError]).} =
  let contentLen = 1 + data.len
  var buf = newSeqUninit[byte](4 + contentLen)
  let contentLenLE = contentLen.uint32.toLE
  copyMem(addr buf[0], unsafeAddr contentLenLE, 4)
  buf[4] = status.uint8
  if data.len > 0:
    copyMem(addr buf[5], unsafeAddr data[0], data.len)
  await conn.write(buf)

proc readManifestResponse(
    conn: Connection
): Future[?!(ManifestFetchStatus, seq[byte])] {.
    async: (raises: [CancelledError, LPStreamError])
.} =
  var lenBuf: array[4, byte]
  await conn.readExactly(addr lenBuf[0], 4)
  let contentLen = uint32.fromBytes(lenBuf, littleEndian).int

  if contentLen < 1:
    return failure("Manifest response too short: " & $contentLen)

  if contentLen > 1 + ManifestMaxDataSize:
    return failure("Manifest response too large: " & $contentLen)

  var content = newSeq[byte](contentLen)
  await conn.readExactly(addr content[0], contentLen)

  let statusByte = content[0]
  if statusByte > ManifestFetchStatus.high.uint8:
    return failure("Invalid manifest response status: " & $statusByte)

  let
    status = ManifestFetchStatus(statusByte)
    data =
      if contentLen > 1:
        content[1 ..< contentLen]
      else:
        newSeq[byte]()
  return success (status, data)

proc handleManifestRequest(
    self: ManifestProtocol, conn: Connection
) {.async: (raises: [CancelledError]).} =
  try:
    var cidLenBuf: array[2, byte]
    await conn.readExactly(addr cidLenBuf[0], 2)
    let cidLen = uint16.fromBytes(cidLenBuf, littleEndian).int

    if cidLen == 0 or cidLen > ManifestMaxCidSize:
      warn "Invalid CID length in manifest request", cidLen
      await writeManifestResponse(conn, ManifestFetchStatus.NotFound)
      return

    var cidBuf = newSeq[byte](cidLen)
    await conn.readExactly(addr cidBuf[0], cidLen)

    let cid = Cid.init(cidBuf).valueOr:
      warn "Invalid CID in manifest request"
      await writeManifestResponse(conn, ManifestFetchStatus.NotFound)
      return

    if cid.mcodec != ManifestCodec:
      warn "Manifest request for a non-manifest CID", cid
      await writeManifestResponse(conn, ManifestFetchStatus.NotFound)
      return

    without advertised =? (await self.localStore.isAdvertised(cid)), advertiseErr:
      warn "Unable to read advertise state", cid, err = advertiseErr.msg
      await writeManifestResponse(conn, ManifestFetchStatus.NotFound)
      return

    if not advertised:
      trace "Manifest is not served", cid
      await writeManifestResponse(conn, ManifestFetchStatus.NotFound)
      return

    without blk =? await self.localStore.getBlock(cid), err:
      trace "Manifest not found locally", cid, err = err.msg
      await writeManifestResponse(conn, ManifestFetchStatus.NotFound)
      return

    await writeManifestResponse(conn, ManifestFetchStatus.Found, blk.data[])
  except CancelledError as exc:
    raise exc
  except CatchableError as exc:
    warn "Error handling manifest request", exc = exc.msg

proc fetchManifestFromPeer(
    self: ManifestProtocol, peer: PeerRecord, cid: Cid, transport: PeerTransport
): Future[?!bt.Block] {.async: (raises: [CancelledError]).} =
  var conn: Connection
  try:
    conn = (await transport.dial(peer, ManifestProtocolCodec)).valueOr:
      return failure(error)

    let cidBytes = cid.data.buffer
    var reqBuf = newSeqUninit[byte](2 + cidBytes.len)
    let cidLenLE = cidBytes.len.uint16.toLE
    copyMem(addr reqBuf[0], unsafeAddr cidLenLE, 2)
    if cidBytes.len > 0:
      copyMem(addr reqBuf[2], unsafeAddr cidBytes[0], cidBytes.len)
    await conn.write(reqBuf)

    without (status, data) =? await readManifestResponse(conn), err:
      return failure(err)

    if status == ManifestFetchStatus.NotFound:
      return failure(
        newException(BlockNotFoundError, "Manifest not found on peer " & $peer.peerId)
      )

    without blk =? bt.Block.new(cid, data, verify = true), err:
      return failure("Manifest CID verification failed: " & err.msg)

    return success blk
  except CancelledError as exc:
    raise exc
  except CatchableError as exc:
    return failure("Error fetching manifest from peer " & $peer.peerId & ": " & exc.msg)
  finally:
    if not conn.isNil:
      await conn.close()

proc fetchManifestWithTimeout(
    self: ManifestProtocol, provider: PeerRecord, cid: Cid, transport: PeerTransport
): Future[?!bt.Block] {.async: (raises: [CancelledError]).} =
  let fetch = self.fetchManifestFromPeer(provider, cid, transport)
  if not await fetch.withTimeout(self.fetchTimeout):
    trace "Manifest fetch from peer timed out", cid, peer = provider.peerId
    return failure("Manifest fetch from peer " & $provider.peerId & " timed out")

  let blk = (await fetch).valueOr:
    trace "Failed to fetch manifest from peer",
      cid, peer = provider.peerId, err = error.msg
    return failure(error)
  success blk

proc fetchManifest*(
    self: ManifestProtocol, cid: Cid, advertise: bool, transport: PeerTransport
): Future[?!Manifest] {.async: (raises: [CancelledError]).} =
  without isManifest =? cid.isManifest, err:
    return failure(err)

  if not isManifest:
    return failure(
      (ref InvalidManifestCidError)(
        msg: "CID has invalid content type for manifest " & $cid
      )
    )

  trace "Fetching manifest", cid

  without localBlk =? await self.localStore.getBlock(cid), err:
    if not (err of BlockNotFoundError):
      return failure err

    trace "Manifest not in local store, starting discovery loop", cid

    var lastErr = err
    for attempt in 0 ..< self.retries:
      trace "Manifest fetch attempt", cid, attempt, maxRetries = self.retries

      let useMix = transport.kind == DownloadTransport.Mix
      var
        seen: HashSet[ProviderKey]
        replies: seq[ReplyBucket]
        nextReply = 0
        fetches: seq[Future[?!bt.Block].Raising([CancelledError])]
        added = newFuture[void]("ManifestProtocol.providersAdded")

      proc receive(batch: seq[PeerRecord]) =
        var
          batchSeen: HashSet[ProviderKey]
          providers = newSeqOfCap[ProviderEntry](batch.len)
        for peer in batch:
          let key = providerKey(peer, useMix)
          if not batchSeen.containsOrIncl(key):
            providers.add(ProviderEntry(record: peer, key: key))
        if providers.len > 0:
          Rng.instance().shuffle(providers)
          replies.add(ReplyBucket(providers: providers, taken: 0))
          if not added.finished:
            added.complete()

      # Take the next unseen provider from the replies in round-robin order,
      # enforcing MaxProvidersPerReply lazily on records handed to a worker.
      proc nextProvider(provider: var PeerRecord): bool =
        for _ in 0 ..< replies.len:
          let reply = nextReply mod replies.len
          inc nextReply
          while replies[reply].taken < MaxProvidersPerReply and
              replies[reply].providers.len > 0:
            let candidate = replies[reply].providers.pop()
            if not seen.containsOrIncl(candidate.key):
              inc replies[reply].taken
              if replies[reply].taken >= MaxProvidersPerReply:
                replies[reply].providers.setLen(0)
              provider = candidate.record
              return true
        false

      let lookup =
        self.discovery.findBatches(cid, useMix, Moment.now() + LookupTimeout, receive)
      inc self.activeSearches
      try:
        while true:
          var provider: PeerRecord
          let maxConcurrentFetches = max(
            1,
            min(
              MaxConcurrentManifestFetches,
              ManifestConcurrentFetchBudget div self.activeSearches,
            ),
          )
          while fetches.len < maxConcurrentFetches and nextProvider(provider):
            fetches.add(self.fetchManifestWithTimeout(provider, cid, transport))

          var done = -1
          for i, fetch in fetches:
            if fetch.finished:
              done = i
              break

          if done >= 0:
            let fetch = fetches[done]
            fetches.del(done)
            let blk = (await fetch).valueOr:
              lastErr = error
              continue
            let manifest = Manifest.decode(blk).valueOr:
              return failure("Unable to decode manifest: " & error.msg)

            await lookup.cancelAndWait()
            for other in fetches:
              other.cancelSoon()
            await allFutures(fetches)
            let stored = (
              await self.localStore.storeDecodedManifestBlock(blk, manifest, advertise)
            ).valueOr:
              return failure("Unable to store manifest: " & error.msg)
            return success stored

          if fetches.len == 0 and lookup.finished:
            let looked = await lookup
            if looked.isErr:
              lastErr = looked.error
            break

          if added.finished:
            added = newFuture[void]("ManifestProtocol.providersAdded")
          var pending = @[FutureBase(added)]
          if not lookup.finished:
            pending.add(FutureBase(lookup))
          for fetch in fetches:
            pending.add(FutureBase(fetch))
          discard await race(pending[0], pending.toOpenArray(1, pending.high))
      finally:
        dec self.activeSearches
        await noCancel lookup.cancelAndWait()
        for fetch in fetches:
          fetch.cancelSoon()
        await noCancel allFutures(fetches)

      if attempt < self.retries - 1:
        await sleepAsync(self.retryDelay)

    return failure(
      newException(
        BlockNotFoundError,
        "Failed to fetch manifest " & $cid & " after " & $self.retries & " attempts: " &
          lastErr.msg,
      )
    )

  without manifest =? Manifest.decode(localBlk), err:
    return failure("Unable to decode manifest: " & err.msg)

  return success manifest

proc new*(
    T: type ManifestProtocol,
    localStore: BlockStore,
    discovery: Discovery,
    retries: int = DefaultManifestRetries,
    retryDelay: Duration = DefaultManifestRetryDelay,
    fetchTimeout: Duration = DefaultManifestFetchTimeout,
): ManifestProtocol =
  let self = ManifestProtocol(
    localStore: localStore,
    discovery: discovery,
    retries: retries,
    retryDelay: retryDelay,
    fetchTimeout: fetchTimeout,
  )

  proc handler(
      conn: Connection, proto: string
  ): Future[void] {.async: (raises: [CancelledError]).} =
    await self.handleManifestRequest(conn)

  self.handler = handler
  self.codec = ManifestProtocolCodec
  return self
