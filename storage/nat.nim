# Copyright (c) 2019-2023 Status Research & Development GmbH
# Licensed under either of
#  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
#  * MIT license ([LICENSE-MIT](LICENSE-MIT))
# at your option.
# This file may not be copied, modified, or distributed except according to
# those terms.

{.push raises: [].}

import std/[options, net, os, random, sequtils, sets, json, strutils]
import results

import pkg/chronos
import pkg/chronicles
import pkg/libp2p
import pkg/libp2p/services/autorelayservice
from pkg/libp2p/protocols/connectivity/autonatv2/utils import hasIncomingConn
import pkg/libp2p/protocols/connectivity/autonatv2/service
import pkg/libp2p/protocols/connectivity/relay/relay as relayProtocol
import pkg/libp2p/protocols/connectivity/dcutr/client as dcutrClientModule
import pkg/libp2p/protocols/connectivity/dcutr/server as dcutrServerModule
import pkg/libp2p/wire

import ./utils
import ./utils/addrutils
import ./utils/natutils
import ./discovery

logScope:
  topics = "nat"

type NatConfig* = object
  case hasExtIp*: bool
  of true: extIp*: IpAddress
  of false: nat*: NatStrategy

const
  UnspecifiedIpv4 = IpAddress(family: IpAddressFamily.IPv4, address_v4: [0'u8, 0, 0, 0])
  VerifyTriggerDelay = 50.milliseconds

type
  MappedAddressOrigin* = enum
    Router
    Observed

  ResolvedMappedAddr* = object
    address*: MultiAddress
    origin*: MappedAddressOrigin

  PortMapping* = object
    tcpMappingId: cint
    activeMappingProtocol*: MappingProtocol
    activeTcpPort*: Port
    externalHost*: string

  NatPortMapper* = ref object of RootObj
    natConfig*: NatConfig
    tcpPort*: Port
    discoverTimeout*: int
    mappingTimeout*: int
    recheckPeriod*: int
    portMapping*: Option[PortMapping]
    plumInitialized: bool
    stopped: bool
    addressManager: AddressManager
    routerAddressMapper: AddressMapper
    observedAddressMapper: AddressMapper
    routerMapperSource: Option[AddrSource]
    lastMappedAddr: Option[MultiAddress]
    lastMappedSource: Option[AddrSource]
    lastTriggeredAddr: Option[MultiAddress]
    verifyTriggerFut: Future[void].Raising([])

func toAddrSource*(protocol: MappingProtocol): AddrSource =
  case protocol
  of MappingProtocol.UPnP:
    AddrSource.Upnp
  of MappingProtocol.NatPmp:
    AddrSource.NatPmp
  of MappingProtocol.PCP, MappingProtocol.Direct, MappingProtocol.Unknown:
    AddrSource.PortMapped

proc resolveMappedAddressWithOrigin*(
    externalHost: string, externalPort: Port, addressManager: AddressManager
): Option[ResolvedMappedAddr] =
  ## Builds a public TCP multiaddress for a router port mapping and records
  ## whether the IP came from the router (`Router`) or from peer Identify
  ## observations (`Observed`).
  ##
  ## Note: the `addressManager.externalAddrFor` fallback/override is IPv4-only.
  ## A globally routable IPv6 `externalHost` is always used directly.
  ## For IPv4, when `addressManager` has a public observed IPv4 that differs
  ## from a cached `externalHost` (e.g. after an ISP IP rotation on a live
  ## mapping) or when `externalHost` is non-public/empty/unparseable (e.g.
  ## behind double NAT where the inner router reports a private WAN IP), the
  ## observed IPv4 is combined with `externalPort` and tagged `Observed` so
  ## `AddressManager` keeps it under `AddrSource.Identify` until AutoNAT
  ## confirms it. Otherwise, a globally routable `externalHost` is used directly
  ## with origin `Router`.
  if externalPort == Port(0):
    return none(ResolvedMappedAddr)

  var
    routerAddr = none(MultiAddress)
    routerIsIpv4 = false

  let host = externalHost.strip()
  if host.len > 0:
    try:
      let ip = parseIpAddress(host)
      let mapped = getMultiAddrWithIpAndTcpPort(ip, externalPort)
      if mapped.isPublicMA():
        routerAddr = some(mapped)
        routerIsIpv4 = ip.family == IpAddressFamily.IPv4
    except ValueError:
      discard

  if routerAddr.isSome and not routerIsIpv4:
    return some(
      ResolvedMappedAddr(address: routerAddr.get, origin: MappedAddressOrigin.Router)
    )

  if not addressManager.isNil:
    let templateAddr = getMultiAddrWithIpAndTcpPort(UnspecifiedIpv4, externalPort)
    let observed = addressManager.externalAddrFor(templateAddr)
    if observed.isPublicMA():
      if routerAddr.isSome and observed == routerAddr.get:
        return some(
          ResolvedMappedAddr(
            address: routerAddr.get, origin: MappedAddressOrigin.Router
          )
        )
      return some(
        ResolvedMappedAddr(address: observed, origin: MappedAddressOrigin.Observed)
      )

  if routerAddr.isSome:
    return some(
      ResolvedMappedAddr(address: routerAddr.get, origin: MappedAddressOrigin.Router)
    )

  none(ResolvedMappedAddr)

proc resolveMappedAddress*(
    externalHost: string, externalPort: Port, addressManager: AddressManager
): Option[MultiAddress] =
  ## Convenience wrapper returning only the resolved public TCP multiaddress.
  ## See `resolveMappedAddressWithOrigin` for IPv4-only observation behavior.
  resolveMappedAddressWithOrigin(externalHost, externalPort, addressManager).map(
    proc(r: ResolvedMappedAddr): MultiAddress =
      r.address
  )

# libplum seams, extracted as methods so tests can override them without I/O.

method initPlum*(m: NatPortMapper): Result[void, string] {.base, gcsafe.} =
  let plumLogLevel =
    if getEnv("DEBUG") == "1": PlumLogLevel.Verbose else: PlumLogLevel.None
  init(
    logLevel = plumLogLevel,
    discoverTimeout = m.discoverTimeout.int32,
    mappingTimeout = m.mappingTimeout.int32,
    recheckPeriod = m.recheckPeriod.int32,
  )

method createMappingFor*(
    m: NatPortMapper, protocol: PlumProtocol, port: uint16
): Future[Result[MappingResult, string]] {.
    base, async: (raises: [CancelledError]), gcsafe
.} =
  await createMapping(protocol, port, port)

method destroyMappingFor*(m: NatPortMapper, id: cint) {.base, gcsafe.} =
  destroyMapping(id)

method hasLivePortMapping*(m: NatPortMapper): bool {.base, gcsafe.} =
  ## True only when a mapping was created AND the TCP mapping is still live in
  ## the router.
  if m.portMapping.isNone:
    return false

  let pm = m.portMapping.get
  hasMapping(pm.tcpMappingId)

proc resetMappings(m: NatPortMapper) =
  if m.portMapping.isSome:
    let pm = m.portMapping.get
    m.destroyMappingFor(pm.tcpMappingId)
    m.portMapping = none(PortMapping)

method mapNatPorts*(
    m: NatPortMapper
): Future[Option[(Port, MappingProtocol)]] {.
    async: (raises: [CancelledError]), base, gcsafe
.} =
  if m.stopped or m.natConfig.hasExtIp:
    return none((Port, MappingProtocol))

  # If the mapping is still live, return the stored port without recreating.
  if m.hasLivePortMapping():
    let pm = m.portMapping.get
    return some((pm.activeTcpPort, pm.activeMappingProtocol))

  if not m.plumInitialized:
    let res = m.initPlum()
    if res.isErr:
      warn "Failed to initialize plum", msg = res.error
      return none((Port, MappingProtocol))
    m.plumInitialized = true

  # If there is only one mapping, something went wrong somewhere
  # so we delete the mappings to recreate them.
  m.resetMappings()

  let tcpRes = await m.createMappingFor(TCP, m.tcpPort.uint16)

  if m.stopped:
    # Double check in case the node is stopping
    return none((Port, MappingProtocol))

  if tcpRes.isErr:
    warn "TCP port mapping failed", msg = tcpRes.error
    return none((Port, MappingProtocol))

  m.portMapping = some(
    PortMapping(
      tcpMappingId: tcpRes.value.id,
      activeMappingProtocol: tcpRes.value.mapping.mappingProtocol,
      activeTcpPort: Port(tcpRes.value.mapping.externalPort),
      externalHost: tcpRes.value.mapping.externalHost,
    )
  )

  let pm = m.portMapping.get
  some((pm.activeTcpPort, pm.activeMappingProtocol))

proc unregisterAddressMapper(m: NatPortMapper) =
  if not m.verifyTriggerFut.isNil:
    m.verifyTriggerFut.cancelSoon()
    m.verifyTriggerFut = nil

  if not m.addressManager.isNil:
    if not m.routerAddressMapper.isNil:
      m.addressManager.removeMapper(m.routerAddressMapper)
    if not m.observedAddressMapper.isNil:
      m.addressManager.removeMapper(m.observedAddressMapper)
    if m.lastMappedAddr.isSome and m.lastMappedSource.isSome:
      let
        mapped = m.lastMappedAddr.get
        source = m.lastMappedSource.get
      # If no other source owns this candidate, drop it immediately so callers
      # do not see a stale candidate before the next peerInfo.update() or
      # during shutdown when peerInfo.update() must not run.
      for candidate in m.addressManager.candidates():
        if candidate.address == mapped and candidate.sources == {source}:
          discard m.addressManager.remove(mapped)
          break

  m.routerAddressMapper = nil
  m.observedAddressMapper = nil
  m.routerMapperSource = none(AddrSource)
  m.lastMappedAddr = none(MultiAddress)
  m.lastMappedSource = none(AddrSource)
  m.lastTriggeredAddr = none(MultiAddress)
  m.addressManager = nil

proc buildAddressMapper(
    m: NatPortMapper, targetOrigin: MappedAddressOrigin, mapperSource: AddrSource
): AddressMapper =
  proc(
      listenAddrs: seq[MultiAddress]
  ): Future[seq[MultiAddress]] {.async: (raises: [CancelledError]).} =
    if m.stopped or m.portMapping.isNone:
      m.lastMappedAddr = none(MultiAddress)
      m.lastMappedSource = none(AddrSource)
      return listenAddrs

    let pm = m.portMapping.get
    let resolvedOpt = resolveMappedAddressWithOrigin(
      pm.externalHost, pm.activeTcpPort, m.addressManager
    )
    if resolvedOpt.isNone:
      m.lastMappedAddr = none(MultiAddress)
      m.lastMappedSource = none(AddrSource)
      return listenAddrs

    let resolved = resolvedOpt.get
    if resolved.origin != targetOrigin:
      return listenAddrs

    m.lastMappedAddr = some(resolved.address)
    m.lastMappedSource = some(mapperSource)
    if resolved.address in listenAddrs:
      return listenAddrs
    listenAddrs & @[resolved.address]

proc registerMappedAddress(
    m: NatPortMapper, switch: Switch, forceVerify = false
): Future[bool] {.async: (raises: [CancelledError]).} =
  ## Ensures `switch.addressManager` has mappers for the active port mapping
  ## and refreshes `peerInfo` so the resolved public address enters
  ## `AddressManager`'s candidates. Router-reported IPs are tagged with the
  ## port-mapping protocol (`Upnp`/`NatPmp`/`PortMapped`); peer-observed IPs
  ## (double NAT or ISP IP change) are tagged `AddrSource.Identify` so they
  ## stay hidden from `peerInfo.addrs` until AutoNAT confirms them.
  ## Returns true when an immediate verification pass should probe the mapped
  ## address.
  if m.stopped or m.portMapping.isNone or switch.addressManager.isNil:
    return false

  let
    pm = m.portMapping.get
    routerSource = toAddrSource(pm.activeMappingProtocol)
    manager = switch.addressManager
    # Assumes `natMapper.stop()` runs before `AddressManager.stop()` (which
    # clears all registered mappers) — see `StorageServer.stop`.
    needsRegister =
      m.addressManager != manager or m.routerAddressMapper.isNil or
      m.observedAddressMapper.isNil or m.routerMapperSource != some(routerSource)

  if needsRegister:
    m.unregisterAddressMapper()
    m.addressManager = manager
    m.routerMapperSource = some(routerSource)
    m.routerAddressMapper =
      m.buildAddressMapper(MappedAddressOrigin.Router, routerSource)
    m.observedAddressMapper =
      m.buildAddressMapper(MappedAddressOrigin.Observed, AddrSource.Identify)
    manager.addMapper(m.routerAddressMapper, routerSource)
    manager.addMapper(m.observedAddressMapper, AddrSource.Identify)

  await switch.peerInfo.update()
  if m.stopped:
    return false

  let shouldTrigger =
    m.lastMappedAddr.isSome and
    (forceVerify or needsRegister or m.lastMappedAddr != m.lastTriggeredAddr)
  if shouldTrigger:
    m.lastTriggeredAddr = m.lastMappedAddr
  shouldTrigger

proc scheduleVerification(m: NatPortMapper, addressManager: AddressManager) =
  ## Triggers an immediate verification pass after a short bounded delay so the
  ## current `AddressManager.verifyCandidates` callback can unwind first.
  ## Calling `triggerVerification()` directly inside `handleNatStatus` is a
  ## no-op while `AddressManager.verifying` is still true. If a verification
  ## pass is still running when the timer fires, `triggerVerification()` is a
  ## no-op and the mapped candidate will be probed on the next `verifyInterval`
  ## heartbeat instead.
  if not m.verifyTriggerFut.isNil:
    m.verifyTriggerFut.cancelSoon()
    m.verifyTriggerFut = nil

  proc triggerAfterPass() {.async: (raises: []).} =
    try:
      await sleepAsync(VerifyTriggerDelay)
      if not m.stopped and m.addressManager == addressManager and m.portMapping.isSome:
        addressManager.triggerVerification()
    except CancelledError:
      discard

  m.verifyTriggerFut = triggerAfterPass()

proc close*(m: NatPortMapper) =
  m.resetMappings()
  m.unregisterAddressMapper()

  if m.plumInitialized:
    discard cleanup()
    m.plumInitialized = false

proc start*(m: NatPortMapper) =
  m.stopped = false

proc stop*(m: NatPortMapper) =
  ## Ensure that any future AutoNAT callback does not re-initialize libplum.
  m.stopped = true
  m.close()

method handleNatStatus*(
    m: NatPortMapper,
    networkReachability: NetworkReachability,
    dialBackAddr: Opt[MultiAddress],
    discovery: Discovery,
    switch: Switch,
    autoRelayService: AutoRelayService,
) {.async: (raises: [CancelledError]), base, gcsafe.} =
  if m.stopped:
    return

  case networkReachability
  of Unknown:
    discard
  of Reachable:
    if autoRelayService.isRunning:
      await autoRelayService.stop(switch)
      debug "AutoRelayService stopped"

    await discovery.setServerMode(isServer = true)
  of NotReachable:
    await discovery.setServerMode(isServer = false)

    var triggerVerify = false

    if not m.hasLivePortMapping():
      let maybePorts = await m.mapNatPorts()
      if m.stopped:
        return

      if maybePorts.isSome:
        # The announce happens once AutoNAT confirms Reachable.
        let (tcpPort, protocol) = maybePorts.get()
        info "Port mapping created successfully", tcpPort, protocol
        triggerVerify = await m.registerMappedAddress(switch, forceVerify = true)
        if m.stopped:
          return
      else:
        let hadMapper =
          not m.routerAddressMapper.isNil or not m.observedAddressMapper.isNil
        m.close()
        if hadMapper and not m.stopped:
          await switch.peerInfo.update()
          if m.stopped:
            return
    elif m.portMapping.isSome:
      # Live mapping already exists (e.g. Reachable -> NotReachable after an
      # ISP IP change, or a pre-existing mapping not yet registered on switch).
      # Refresh the mapper so AddressManager picks up the current public IP.
      triggerVerify = await m.registerMappedAddress(switch)
      if m.stopped:
        return

    # A mapping can succeed while the firewall still blocks incoming dials.
    # Keep the relay available until AutoNAT confirms direct reachability.
    if not autoRelayService.isRunning:
      try:
        await autoRelayService.start(switch)
        debug "AutoRelayService started"
      except LPError as exc:
        warn "Failed to start AutoRelayService", err = exc.msg

    if m.stopped:
      return

    if triggerVerify and not switch.addressManager.isNil:
      m.scheduleVerification(switch.addressManager)

proc reachabilityStr*(autonat: Option[AutonatV2Service]): string =
  if autonat.isSome:
    $autonat.get.networkReachability
  else:
    "Unknown"

proc portMappingStr*(natMapper: Option[NatPortMapper]): string =
  if natMapper.isNone or natMapper.get.portMapping.isNone:
    return "none"
  case natMapper.get.portMapping.get.activeMappingProtocol
  of MappingProtocol.UPnP: "upnp"
  of MappingProtocol.NatPmp: "pmp"
  of MappingProtocol.PCP: "pcp"
  of MappingProtocol.Direct: "direct"
  of MappingProtocol.Unknown: "none"

proc peerConnections*(switch: Switch): JsonNode =
  result = newJArray()
  for peerId, muxers in switch.connManager.getConnections():
    let entry = newJObject()
    entry["peerId"] = newJString($peerId)
    entry["direct"] = newJBool(muxers.anyIt(not isRelayed(it.connection)))
    result.add(entry)

proc countAutonatHelpers*(switch: Switch): int =
  # Match peer selection in libp2p's AutonatV2Verifier.
  switch.connectedPeers(Direction.Out).countIt(
    AutonatServiceId in switch.peerStore[ProtoBook][it] and
      not switch.hasIncomingConn(it)
  )

proc relayPeers*(relayAddresses: seq[MultiAddress]): HashSet[PeerId] =
  for address in relayAddresses:
    let circuit = address[0 .. ^2].valueOr:
      continue
    let relay = parseFullAddress(circuit).valueOr:
      continue
    result.incl(relay[0])

proc connectMissing*(
    discovery: Discovery,
    switch: Switch,
    serviceId: string,
    servers: seq[PeerRecord],
    missing: int,
) {.async: (raises: [CancelledError]).} =
  proc connect(server: PeerRecord): Future[bool] {.async: (raises: [CancelledError]).} =
    try:
      # AutoNAT and AutoRelay use outbound connections only, so an inbound one is not reused,
      # and NAT needs them even when the connection slots are full.
      await switch.connect(
        server.peerId,
        server.addresses.mapIt(it.address),
        forceDial = true,
        reuseConnection = false,
      )
      return true
    except CancelledError as exc:
      raise exc
    except CatchableError as e:
      warn "Cannot connect to NAT server",
        serviceId, peer = server.peerId, error = e.msg
      return false

  if missing <= 0:
    return

  let outbound = switch.connectedPeers(Direction.Out)
  var candidates = servers.filterIt(it.peerId notin outbound)
  shuffle(candidates)
  if candidates.len > missing:
    candidates.setLen(missing)

  debug "Connecting to NAT servers", serviceId, missing, connecting = candidates.len

  let connects = candidates.mapIt(connect(it))
  try:
    await allFutures(connects)
  except CancelledError as exc:
    await noCancel allFutures(connects.mapIt(it.cancelAndWait()))
    raise exc

  for i, fut in connects:
    if not fut.value():
      discovery.removeServiceProvider(serviceId, candidates[i].peerId)

# Hole punching logic below is adapted from libp2p's HPService
# (libp2p/services/hpservice.nim). HPService cannot be used directly because it
# depends on AutoNAT v1 and starts the relay immediately on NotReachable,
# bypassing the UPnP step.

proc tryStartingDirectConn(
    switch: Switch, peerId: PeerId
): Future[bool] {.async: (raises: [CancelledError]).} =
  proc tryConnect(
      address: MultiAddress
  ): Future[bool] {.async: (raises: [DialFailedError, CancelledError]).} =
    debug "Trying to create direct connection", peerId, address
    await switch.connect(peerId, @[address], true, false)
    debug "Direct connection created."
    return true

  await sleepAsync(500.milliseconds) # wait for AddressBook to be populated
  for address in switch.peerStore[AddressBook][peerId]:
    try:
      let isRelayedAddr = address.contains(multiCodec("p2p-circuit"))
      if not isRelayedAddr.get(false) and address.isPublicMA():
        return await tryConnect(address)
    except CancelledError as exc:
      raise exc
    except CatchableError as err:
      debug "Failed to create direct connection.", description = err.msg
      continue
  return false

proc closeRelayConn(relayedConn: Connection) {.async: (raises: [CancelledError]).} =
  await sleepAsync(2000.milliseconds) # grace period before closing relayed connection
  await relayedConn.close()

proc holePunchIfRelayed*(
    switch: Switch, peerId: PeerId
) {.async: (raises: [CancelledError]).} =
  ## Attempts to establish a direct connection when a peer connected via relay.
  ## First tries a direct TCP connect (if the peer's address is known and public),
  ## then falls back to dcutr simultaneous-open hole punching.
  ## Closes the relay connection once a direct path is established.
  let connections =
    switch.connManager.getConnections().getOrDefault(peerId).mapIt(it.connection)
  if connections.anyIt(not isRelayed(it)):
    return
  let incomingRelays = connections.filterIt(it.transportDir == Direction.In)
  if incomingRelays.len == 0:
    return

  let relayedConn = incomingRelays[0]

  if await tryStartingDirectConn(switch, peerId):
    await closeRelayConn(relayedConn)
    return

  var natAddrs = switch.addressManager.mostObservedProtosAndPorts()
  if natAddrs.len == 0:
    natAddrs =
      switch.peerInfo.listenAddrs.mapIt(switch.addressManager.externalAddrFor(it))
  try:
    await DcutrClient.new().startSync(switch, peerId, natAddrs)
    await closeRelayConn(relayedConn)
  except DcutrError as err:
    debug "Hole punching failed during dcutr", description = err.msg

proc setupHolePunching*(switch: Switch): PeerEventHandler =
  try:
    switch.mount(Dcutr.new(switch))
  except LPError as err:
    error "Failed to mount Dcutr protocol", description = err.msg

  let handler = proc(
      peerId: PeerId, event: PeerEvent
  ) {.async: (raises: [CancelledError]).} =
    await holePunchIfRelayed(switch, peerId)
  switch.addPeerEventHandler(handler, PeerEventKind.Joined)
  handler
