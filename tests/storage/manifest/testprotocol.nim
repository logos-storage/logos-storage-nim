import std/[sequtils, sets]

import pkg/chronos
import pkg/libp2p/[multiaddress, routing_record]
import pkg/libp2p_mix
import pkg/libp2p_mix/[delay_strategy, pool]
import pkg/libp2p_mix_transport/address/parse
import pkg/questionable/results

import pkg/storage/discovery
import pkg/storage/errors
import pkg/storage/stores
import pkg/storage/blocktype as bt
import pkg/storage/manifest
import pkg/storage/mix
import pkg/storage/peertransport

import ../../asynctest
import ../helpers
import ../helpers/mockdiscovery
import ../examples

type
  BatchDiscovery = ref object of Discovery
    first, fallback: PeerRecord
    release, delivered, finish: AsyncEvent
    stopped: bool
    attempts: int

  GatedTransport = ref object of PeerTransport
    direct: PeerTransport
    first: PeerId
    started, release, ended: AsyncEvent
    calls: seq[PeerId]

  FailingStore = ref object of BlockStore

  ReplyDiscovery = ref object of Discovery
    replies: seq[seq[PeerRecord]]
    lookups: int

  LateReplyDiscovery = ref object of Discovery
    first, second: seq[PeerRecord]
    gate: AsyncEvent

  RefusingTransport = ref object of PeerTransport
    calls: seq[PeerId]

  SelectiveMixTransport = ref object of PeerTransport
    direct: PeerTransport
    directTarget: PeerRecord
    goodAddr: MultiAddress
    calls: seq[PeerRecord]
    triggerAt: int
    reached: AsyncEvent

  FlakyTransport = ref object of PeerTransport
    direct: PeerTransport
    useMix: bool
    failures: int
    calls: seq[PeerId]

  MockTransport = ref object of PeerTransport
    active, maxActive: int
    release: AsyncEvent

method findBatches(
    d: ReplyDiscovery,
    cid: Cid,
    useMix: bool,
    deadline: Moment,
    deliver: ProviderBatchHandler,
): Future[?!void] {.async: (raises: [CancelledError]).} =
  inc d.lookups
  for reply in d.replies:
    deliver(reply)
  return success()

method findBatches(
    d: LateReplyDiscovery,
    cid: Cid,
    useMix: bool,
    deadline: Moment,
    deliver: ProviderBatchHandler,
): Future[?!void] {.async: (raises: [CancelledError]).} =
  deliver(d.first)
  await d.gate.wait()
  deliver(d.second)
  return success()

method kind(self: RefusingTransport): DownloadTransport =
  DownloadTransport.Mix

method dial(
    self: RefusingTransport, peer: PeerRecord, codec: string
): Future[?!Connection] {.async: (raises: [CatchableError]).} =
  self.calls.add(peer.peerId)
  return failure("refused")

method kind(self: SelectiveMixTransport): DownloadTransport =
  DownloadTransport.Mix

method dial(
    self: SelectiveMixTransport, peer: PeerRecord, codec: string
): Future[?!Connection] {.async: (raises: [CatchableError]).} =
  self.calls.add(peer)
  if self.triggerAt > 0 and self.calls.len >= self.triggerAt and not self.reached.isNil:
    self.reached.fire()
  if peer.addresses.anyIt(it.address == self.goodAddr):
    return await self.direct.dial(self.directTarget, codec)
  return failure("bad address")

method kind(self: FlakyTransport): DownloadTransport =
  if self.useMix: DownloadTransport.Mix else: DownloadTransport.Direct

method dial(
    self: FlakyTransport, peer: PeerRecord, codec: string
): Future[?!Connection] {.async: (raises: [CatchableError]).} =
  self.calls.add(peer.peerId)
  if self.failures > 0:
    dec self.failures
    return failure("transient dial failure")
  return await self.direct.dial(peer, codec)

method kind(self: MockTransport): DownloadTransport =
  DownloadTransport.Mix

method dial(
    self: MockTransport, peer: PeerRecord, codec: string
): Future[?!Connection] {.async: (raises: [CatchableError]).} =
  inc self.active
  self.maxActive = max(self.maxActive, self.active)
  try:
    await self.release.wait()
    return failure("held")
  finally:
    dec self.active

method getBlock(
    self: FailingStore, cid: Cid
): Future[?!bt.Block] {.async: (raises: [CancelledError]).} =
  return failure(newException(BlockNotFoundError, "missing manifest"))

method putBlock(
    self: FailingStore, blk: bt.Block, ttl = Duration.none
): Future[?!void] {.async: (raises: [CancelledError]).} =
  return failure("manifest write failed")

method findBatches(
    d: BatchDiscovery,
    cid: Cid,
    useMix: bool,
    deadline: Moment,
    deliver: ProviderBatchHandler,
): Future[?!void] {.async: (raises: [CancelledError]).} =
  doAssert useMix
  inc d.attempts
  try:
    deliver(@[d.first])
    await d.release.wait()
    deliver(@[d.first, d.fallback, d.fallback])
    d.delivered.fire()
    await d.finish.wait()
    return success()
  finally:
    d.stopped = true

method kind(self: GatedTransport): DownloadTransport =
  DownloadTransport.Mix

method dial(
    self: GatedTransport, peer: PeerRecord, codec: string
): Future[?!Connection] {.async: (raises: [CatchableError]).} =
  self.calls.add(peer.peerId)
  if peer.peerId == self.first:
    self.started.fire()
    try:
      await self.release.wait()
      return failure("first peer unavailable")
    finally:
      self.ended.fire()
  return await self.direct.dial(peer, codec)

asyncchecksuite "Manifest protocol":
  var
    serverSwitch: Switch
    clientSwitch: Switch
    serverStore: BlockStore
    clientStore: BlockStore
    clientProto: ManifestProtocol
    clientTransport: PeerTransport
    batches: BatchDiscovery
    gated: GatedTransport
  let
    manifest = Manifest.new(
      treeCid = Cid.example, blockSize = 4096.NBytes, datasetSize = 8000.NBytes
    )
    manifestBlk =
      bt.Block.new(data = manifest.encode().tryGet(), codec = ManifestCodec).tryGet()

  setup:
    serverSwitch = newStandardSwitch()
    clientSwitch = newStandardSwitch()
    serverStore = CacheStore.new()
    clientStore = CacheStore.new()

    let discovery = MockDiscovery.new()
    discovery.findBlockProvidersHandler = proc(
        d: MockDiscovery, cid: Cid, useMix: bool = false
    ): Future[seq[PeerRecord]] {.async: (raises: [CancelledError]).} =
      return @[
        PeerRecord.init(
          serverSwitch.peerInfo.peerId, serverSwitch.peerInfo.addrs, seqNo = 0
        )
      ]

    serverSwitch.mount(ManifestProtocol.new(serverStore, discovery))
    clientProto = ManifestProtocol.new(clientStore, discovery, retries = 1)
    clientTransport = DirectPeerTransport.new(clientSwitch)

    await serverSwitch.start()
    await clientSwitch.start()

    (await serverStore.putBlock(manifestBlk)).tryGet()

    batches = BatchDiscovery(
      first: PeerRecord.example,
      fallback:
        PeerRecord.init(serverSwitch.peerInfo.peerId, serverSwitch.peerInfo.addrs),
      release: newAsyncEvent(),
      delivered: newAsyncEvent(),
      finish: newAsyncEvent(),
    )
    gated = GatedTransport(
      direct: clientTransport,
      first: batches.first.peerId,
      started: newAsyncEvent(),
      release: newAsyncEvent(),
      ended: newAsyncEvent(),
    )

  teardown:
    await clientSwitch.stop()
    await serverSwitch.stop()

  test "Should serve an advertised manifest":
    let fetched = (
      await clientProto.fetchManifest(
        manifestBlk.cid, advertise = true, transport = clientTransport
      )
    ).tryGet()

    check fetched.treeCid == manifest.treeCid

  test "Should store a fetched manifest without advertising it":
    discard (
      await clientProto.fetchManifest(
        manifestBlk.cid, advertise = false, transport = clientTransport
      )
    ).tryGet()

    check:
      (await clientStore.hasBlock(manifestBlk.cid)).tryGet()
      not (await clientStore.isAdvertised(manifestBlk.cid)).tryGet()
      not (await clientStore.isAdvertised(manifest.treeCid)).tryGet()

  test "Should not serve a manifest that is not advertised":
    (await serverStore.setAdvertise(manifestBlk.cid, false)).tryGet()

    check (
      await clientProto.fetchManifest(
        manifestBlk.cid, advertise = true, transport = clientTransport
      )
    ).isErr

  test "Should reject a non-manifest CID before discovery or peer fetch":
    let blockCid = bt.Block.new(data = @[1'u8, 2'u8, 3'u8]).tryGet().cid
    clientProto.discovery = batches
    let fetched = await clientProto.fetchManifest(blockCid, true, gated).wait(5.seconds)
    check:
      fetched.isErr
      fetched.error of InvalidManifestCidError
      fetched.error.msg == "CID has invalid content type for manifest " & $blockCid
      batches.attempts == 0
      gated.calls.len == 0

  test "Mix gets the manifest from the second proxy reply while the first reply's peer never answers":
    clientProto.discovery = batches
    let fetch = clientProto.fetchManifest(manifestBlk.cid, true, gated)
    await gated.started.wait().wait(5.seconds)
    batches.release.fire()
    check:
      (await fetch.wait(5.seconds)).tryGet().treeCid == manifest.treeCid
      gated.calls == @[batches.first.peerId, batches.fallback.peerId]
      gated.ended.isSet
      batches.stopped

  test "Mix waits for another batch after the first peer times out":
    clientProto.discovery = batches
    clientProto.fetchTimeout = 1.seconds
    let fetch = clientProto.fetchManifest(manifestBlk.cid, true, gated)
    await gated.ended.wait().wait(5.seconds)
    check not fetch.finished
    batches.release.fire()
    check:
      (await fetch.wait(5.seconds)).tryGet().treeCid == manifest.treeCid
      gated.calls == @[batches.first.peerId, batches.fallback.peerId]
      batches.stopped

  test "Mix finishes a queued fetch after discovery ends":
    clientProto.discovery = batches
    let fetch = clientProto.fetchManifest(manifestBlk.cid, true, gated)
    await gated.started.wait().wait(5.seconds)
    batches.release.fire()
    batches.finish.fire()
    await batches.delivered.wait().wait(5.seconds)
    gated.release.fire()
    check:
      (await fetch.wait(5.seconds)).tryGet().treeCid == manifest.treeCid
      gated.calls == @[batches.first.peerId, batches.fallback.peerId]

  test "Caller cancellation cleans up the active fetch and discovery":
    clientProto.discovery = batches
    let fetch = clientProto.fetchManifest(manifestBlk.cid, true, gated)
    await gated.started.wait().wait(5.seconds)
    await fetch.cancelAndWait()
    check:
      fetch.cancelled
      gated.ended.isSet
      batches.stopped

  test "Mix stops discovery after first peer succeeds":
    clientProto.discovery = batches
    batches.first = batches.fallback
    let fetch = clientProto.fetchManifest(manifestBlk.cid, true, gated)
    check:
      (await fetch.wait(5.seconds)).tryGet().treeCid == manifest.treeCid
      gated.calls == @[batches.first.peerId]
      batches.stopped

  test "A local store write failure ends the manifest download":
    clientProto.discovery = batches
    clientProto.localStore = FailingStore()
    clientProto.retries = 2
    batches.first = batches.fallback
    let fetched =
      await clientProto.fetchManifest(manifestBlk.cid, true, gated).wait(5.seconds)
    check:
      fetched.isErr
      fetched.error.msg == "Unable to store manifest: manifest write failed"
      batches.attempts == 1
      batches.stopped

  test "Caller cancellation while waiting for more peers stops discovery":
    clientProto.discovery = batches
    let fetch = clientProto.fetchManifest(manifestBlk.cid, true, gated)
    await gated.started.wait().wait(5.seconds)
    gated.release.fire()
    await gated.ended.wait().wait(5.seconds)
    await sleepAsync(0.milliseconds)
    await fetch.cancelAndWait()
    check:
      fetch.cancelled
      batches.stopped
      gated.calls == @[batches.first.peerId]

  test "A CID-verified block with invalid manifest bytes is terminal":
    let invalid = bt.Block.new(data = @[0xff'u8], codec = ManifestCodec).tryGet()
    (await serverStore.putBlock(invalid)).tryGet()
    batches.first = batches.fallback
    clientProto.discovery = batches
    clientProto.retries = 2
    let fetched =
      await clientProto.fetchManifest(invalid.cid, true, gated).wait(5.seconds)
    check:
      fetched.isErr
      fetched.error.msg ==
        "Unable to decode manifest: " & Manifest.decode(invalid).error.msg
      batches.stopped
      batches.attempts == 1
      gated.calls == @[batches.first.peerId]
      not (await clientStore.hasBlock(invalid.cid)).tryGet()

  test "Mix now asks at most MaxProvidersPerReply new providers from each proxy reply":
    var shared, first, second: seq[PeerRecord]
    for _ in 0 ..< MaxProvidersPerReply div 2:
      shared.add(PeerRecord.example)
    first = shared
    second = shared
    for _ in 0 ..< MaxProvidersPerReply:
      first.add(PeerRecord.example)
      second.add(PeerRecord.example)

    let refusing = RefusingTransport()
    clientProto.discovery = ReplyDiscovery(replies: @[first, second])
    let fetched =
      await clientProto.fetchManifest(manifestBlk.cid, true, refusing).wait(5.seconds)
    check:
      fetched.isErr
      refusing.calls.len == 2 * MaxProvidersPerReply
      refusing.calls.deduplicate.len == refusing.calls.len

  test "Mix gets the manifest from another provider of the same reply while one never answers":
    clientProto.discovery =
      ReplyDiscovery(replies: @[@[batches.first, batches.fallback]])
    let fetched =
      await clientProto.fetchManifest(manifestBlk.cid, true, gated).wait(5.seconds)
    check fetched.tryGet().treeCid == manifest.treeCid

  test "Mix runs at most MaxConcurrentManifestFetches manifest fetches at a time":
    var reply: seq[PeerRecord]
    for _ in 0 ..< MaxConcurrentManifestFetches + 3:
      reply.add(PeerRecord.example)
    let mock = MockTransport(release: newAsyncEvent())
    clientProto.discovery = ReplyDiscovery(replies: @[reply])
    let fetch = clientProto.fetchManifest(manifestBlk.cid, true, mock)
    await sleepAsync(100.milliseconds)
    check:
      mock.active == MaxConcurrentManifestFetches
      mock.maxActive == MaxConcurrentManifestFetches
    await fetch.cancelAndWait()
    check mock.active == 0

  test "Concurrent manifest searches split ManifestConcurrentFetchBudget":
    var reply: seq[PeerRecord]
    for _ in 0 ..< MaxProvidersPerReply:
      reply.add(PeerRecord.example)
    clientProto.discovery = ReplyDiscovery(replies: @[reply])
    let
      mock = MockTransport(release: newAsyncEvent())
      searches = ManifestConcurrentFetchBudget div MaxConcurrentManifestFetches
      share = ManifestConcurrentFetchBudget div (searches + 1)
    var fetches =
      (0 ..< searches).mapIt(clientProto.fetchManifest(manifestBlk.cid, true, mock))
    await sleepAsync(100.milliseconds)
    check mock.active == ManifestConcurrentFetchBudget

    fetches.add(clientProto.fetchManifest(manifestBlk.cid, true, mock))
    await sleepAsync(100.milliseconds)
    check mock.active == ManifestConcurrentFetchBudget + share

    let released = mock.release
    mock.release = newAsyncEvent()
    released.fire()
    await sleepAsync(100.milliseconds)
    check mock.active == (searches + 1) * share

    for fetch in fetches:
      await fetch.cancelAndWait()
    check mock.active == 0

  test "A peer reporting NotFound leaves a later provider eligible":
    let emptyPeer = newStandardSwitch()
    emptyPeer.mount(ManifestProtocol.new(CacheStore.new(), MockDiscovery.new()))
    await emptyPeer.start()
    try:
      batches.first =
        PeerRecord.init(emptyPeer.peerInfo.peerId, emptyPeer.peerInfo.addrs)
      clientProto.discovery = batches
      batches.release.fire()
      let fetched =
        await clientProto.fetchManifest(manifestBlk.cid, true, gated).wait(5.seconds)
      check:
        fetched.tryGet().treeCid == manifest.treeCid
        gated.calls == @[batches.first.peerId, batches.fallback.peerId]
        batches.stopped
    finally:
      await emptyPeer.stop()

  test "Mix poisoned first reply does not block a later good record for the same peer":
    let
      rng = newRng()
      mixInfo = MixNodeInfo.generateRandom(0, rng)
      badMixAddr = MixPubInfo
        .init(
          mixInfo.peerId,
          MultiAddress.init("/ip4/127.0.0.1/tcp/1").tryGet(),
          mixInfo.mixPubKey,
          mixInfo.libp2pPubKey,
        )
        .toMixAddress()
        .tryGet()
      goodMixAddr = MixPubInfo
        .init(
          mixInfo.peerId,
          MultiAddress.init("/ip4/127.0.0.1/tcp/4001").tryGet(),
          mixInfo.mixPubKey,
          mixInfo.libp2pPubKey,
        )
        .toMixAddress()
        .tryGet()
      gate = newAsyncEvent()
      selective = SelectiveMixTransport(
        direct: clientTransport,
        directTarget: batches.fallback,
        goodAddr: goodMixAddr,
        triggerAt: 2,
        reached: gate,
      )
    clientProto.discovery = LateReplyDiscovery(
      first: @[
        PeerRecord.init(mixInfo.peerId, @[]),
        PeerRecord.init(mixInfo.peerId, @[badMixAddr]),
      ],
      second: @[PeerRecord.init(mixInfo.peerId, @[goodMixAddr])],
      gate: gate,
    )
    let fetched =
      await clientProto.fetchManifest(manifestBlk.cid, true, selective).wait(5.seconds)
    check:
      fetched.tryGet().treeCid == manifest.treeCid
      selective.calls.len == 3

  test "Mix canonicalizes provider keys across seqNo, order, duplicates, non-Mix addresses, and trailing components":
    let
      rng = newRng()
      infos = MixNodeInfo.generateRandomMany(2, rng)
      mixA = MixPubInfo
        .init(
          infos[0].peerId,
          MultiAddress.init("/ip4/127.0.0.1/tcp/4001").tryGet(),
          infos[0].mixPubKey,
          infos[0].libp2pPubKey,
        )
        .toMixAddress()
        .tryGet()
      mixB = MixPubInfo
        .init(
          infos[0].peerId,
          MultiAddress.init("/ip4/127.0.0.1/tcp/4002").tryGet(),
          infos[0].mixPubKey,
          infos[0].libp2pPubKey,
        )
        .toMixAddress()
        .tryGet()
      foreignMix = MixPubInfo
        .init(
          infos[1].peerId,
          MultiAddress.init("/ip4/127.0.0.1/tcp/4003").tryGet(),
          infos[1].mixPubKey,
          infos[1].libp2pPubKey,
        )
        .toMixAddress()
        .tryGet()
      tcpAddr = MultiAddress.init("/ip4/127.0.0.1/tcp/5000").tryGet()
    var mixAWithSuffix = mixA
    mixAWithSuffix.append(MultiAddress.init("/p2p/" & $infos[0].peerId).tryGet()).tryGet()

    let
      first =
        @[PeerRecord.init(infos[0].peerId, @[mixB, mixA, tcpAddr, mixA], seqNo = 1)]
      second = @[
        PeerRecord.init(
          infos[0].peerId, @[mixAWithSuffix, mixB, foreignMix], seqNo = 99
        )
      ]
      refusing = RefusingTransport()
    clientProto.discovery = ReplyDiscovery(replies: @[first, second])
    let fetched =
      await clientProto.fetchManifest(manifestBlk.cid, true, refusing).wait(5.seconds)
    check:
      fetched.isErr
      refusing.calls == @[infos[0].peerId]

  test "Mix preserves h/(h+m) honest bucket share when honest replies overlap":
    var
      honest: seq[PeerRecord]
      honestIds: HashSet[PeerId]
      mal1, mal2: seq[PeerRecord]
    for _ in 0 ..< 12:
      let peer = PeerRecord.example
      honest.add(peer)
      honestIds.incl(peer.peerId)
    for _ in 0 ..< MaxProvidersPerReply:
      mal1.add(PeerRecord.example)
      mal2.add(PeerRecord.example)

    let refusing = RefusingTransport()
    clientProto.discovery =
      ReplyDiscovery(replies: @[honest, honest, honest, mal1, mal2])
    let fetched =
      await clientProto.fetchManifest(manifestBlk.cid, true, refusing).wait(5.seconds)
    var honestInFirstTwoRounds = 0
    for peerId in refusing.calls[0 ..< 10]:
      if peerId in honestIds:
        inc honestInFirstTwoRounds
    check:
      fetched.isErr
      honestInFirstTwoRounds == 6
      refusing.calls.len == honest.len + 2 * MaxProvidersPerReply
      refusing.calls.deduplicate.len == refusing.calls.len

  test "Mix fetches from a late honest reply after a malicious bucket exhausts MaxProvidersPerReply":
    var malicious: seq[PeerRecord]
    for _ in 0 ..< MaxProvidersPerReply + 16:
      malicious.add(PeerRecord.example)

    let
      gate = newAsyncEvent()
      goodAddr = batches.fallback.addresses[0].address
      selective = SelectiveMixTransport(
        direct: clientTransport,
        directTarget: batches.fallback,
        goodAddr: goodAddr,
        triggerAt: MaxProvidersPerReply,
        reached: gate,
      )
    clientProto.discovery =
      LateReplyDiscovery(first: malicious, second: @[batches.fallback], gate: gate)
    let fetched =
      await clientProto.fetchManifest(manifestBlk.cid, true, selective).wait(5.seconds)
    check:
      fetched.tryGet().treeCid == manifest.treeCid
      selective.calls.len == MaxProvidersPerReply + 1

  test "Mix retries a transiently failing provider on a later attempt":
    let
      repeat = ReplyDiscovery(replies: @[@[batches.fallback]])
      flaky = FlakyTransport(direct: clientTransport, useMix: true, failures: 1)
    clientProto.discovery = repeat
    clientProto.retries = 3
    clientProto.retryDelay = 10.milliseconds
    let fetched =
      await clientProto.fetchManifest(manifestBlk.cid, true, flaky).wait(5.seconds)
    check:
      fetched.tryGet().treeCid == manifest.treeCid
      repeat.lookups == 2
      flaky.calls == @[batches.fallback.peerId, batches.fallback.peerId]

  test "Direct retries a transiently failing provider on a later attempt":
    let
      repeat = ReplyDiscovery(replies: @[@[batches.fallback]])
      flaky = FlakyTransport(direct: clientTransport, useMix: false, failures: 1)
    clientProto.discovery = repeat
    clientProto.retries = 3
    clientProto.retryDelay = 10.milliseconds
    let fetched =
      await clientProto.fetchManifest(manifestBlk.cid, true, flaky).wait(5.seconds)
    check:
      fetched.tryGet().treeCid == manifest.treeCid
      repeat.lookups == 2
      flaky.calls == @[batches.fallback.peerId, batches.fallback.peerId]

  test "Mix fetches manifest over concurrent distinct Mix addresses for the same peer without stalling":
    let
      rng = newRng()
      listenAddr = MultiAddress.init("/ip4/127.0.0.1/tcp/0").tryGet()
    var
      infos = MixNodeInfo.generateRandomMany(5, rng)
      switches: seq[Switch]
      mixes: seq[MixProtocol]
      transports: seq[MixTransport]
    try:
      for info in infos:
        let
          switch = SwitchBuilder
            .new()
            .withRng(rng)
            .withPrivateKey(PrivateKey(scheme: Secp256k1, skkey: info.libp2pPrivKey))
            .withAddress(listenAddr)
            .withTcpTransport()
            .withYamux()
            .withNoise()
            .build()
          mix = MixProtocol.new(
            info,
            switch,
            delayStrategy = Opt.some(DelayStrategy(NoSamplingDelayStrategy.new(rng))),
          )
        switch.mount(mix)
        switches.add(switch)
        mixes.add(mix)

      let providerStore = CacheStore.new()
      (await providerStore.putBlock(manifestBlk)).tryGet()
      switches[^1].mount(ManifestProtocol.new(providerStore, MockDiscovery.new()))

      for index in 0 ..< switches.len:
        await switches[index].start()
        infos[index].multiAddr = switches[index].peerInfo.listenAddrs[0]
        mixes[index].setLocalMultiAddr(infos[index].multiAddr).tryGet()
      for index, mix in mixes:
        mix.nodePool.add(infos.includeAllExcept(infos[index]))
        await mix.start()
      for index in [0, 4]:
        let transport = newMixTransport(mixes[index])
        (await transport.start()).tryGet()
        transports.add(transport)

      let
        providerInfo = mixes[^1].localMixPubInfo.tryGet()
        goodMixAddr = providerInfo.toMixAddress().tryGet()
        wrongKey = MixNodeInfo.generateRandom(0, rng)
        badMixAddr = MixPubInfo
          .init(
            providerInfo.peerId, providerInfo.multiAddr, wrongKey.mixPubKey,
            providerInfo.libp2pPubKey,
          )
          .toMixAddress()
          .tryGet()
        mixClientTransport = MixPeerTransport.new(transports[0])
        mixDiscovery = ReplyDiscovery(
          replies: @[
            @[PeerRecord.init(providerInfo.peerId, @[badMixAddr])],
            @[PeerRecord.init(providerInfo.peerId, @[goodMixAddr])],
          ]
        )
        mixClientProto = ManifestProtocol.new(
          CacheStore.new(), mixDiscovery, retries = 1, fetchTimeout = 15.seconds
        )
      defer:
        mixClientTransport.stop()

      let fetched = (
        await mixClientProto
          .fetchManifest(
            manifestBlk.cid, advertise = false, transport = mixClientTransport
          )
          .wait(10.seconds)
      ).tryGet()
      check fetched.treeCid == manifest.treeCid
    finally:
      for transport in transports:
        await transport.stop()
      for mix in mixes:
        await mix.stop()
      for switch in switches:
        await switch.stop()
