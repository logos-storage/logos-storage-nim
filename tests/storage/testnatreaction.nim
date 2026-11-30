import std/[importutils, net, sequtils, sets]
import pkg/chronos
import pkg/libp2p/[address_manager, multiaddress, multihash, multicodec]
import pkg/libp2p/protocols/connectivity/autonat/types
import pkg/libp2p/protocols/connectivity/relay/client as relayClientModule
from pkg/libp2p/protocols/connectivity/autonatv2/server import AutonatV2, new
import pkg/libp2p/protocols/connectivity/autonatv2/service as autonatv2ServiceModule
import pkg/libp2p/services/autorelayservice
import pkg/libp2p_mix
import pkg/libp2p_mix/mix_node
import pkg/libp2p_mix_transport/address/parse
import pkg/results

import ./helpers
import ../asynctest
import ../../storage/utils/addrutils
import ../../storage/utils/mixidentity
import ../../storage/utils/natutils
import ../../storage/nat
import ../../storage/discovery
import ../../storage/rng
import ../../storage/utils

type MockNatPortMapper = ref object of NatPortMapper
  mappedPorts: Option[(Port, MappingProtocol)]

method mapNatPorts*(
    m: MockNatPortMapper
): Future[Option[(Port, MappingProtocol)]] {.async: (raises: [CancelledError]), gcsafe.} =
  m.mappedPorts

method destroyMappingFor(m: MockNatPortMapper, id: cint) {.gcsafe.} =
  discard

type MockMapNatPortMapper = ref object of NatPortMapper
  tcpResult: Result[MappingResult, string]
  live: bool
  createAttempts: seq[PlumProtocol]
  destroyed: seq[cint]
  initAttempts: int

method initPlum(m: MockMapNatPortMapper): Result[void, string] {.gcsafe.} =
  inc m.initAttempts
  ok()

method hasLivePortMapping(m: MockMapNatPortMapper): bool {.gcsafe.} =
  m.portMapping.isSome and m.live

method createMappingFor(
    m: MockMapNatPortMapper, protocol: PlumProtocol, port: uint16
): Future[Result[MappingResult, string]] {.async: (raises: [CancelledError]), gcsafe.} =
  m.createAttempts.add(protocol)
  m.tcpResult

method destroyMappingFor(m: MockMapNatPortMapper, id: cint) {.gcsafe.} =
  m.destroyed.add(id)

proc mappingOk(
    id: cint, port: uint16, externalHost = "", protocol = MappingProtocol.UPnP
): Result[MappingResult, string] =
  Result[MappingResult, string].ok(
    MappingResult(
      id: id,
      mapping: PlumMapping(
        mappingProtocol: protocol, externalPort: port, externalHost: externalHost
      ),
    )
  )

type MockVerifier = ref object of Verifier
  probed: seq[MultiAddress]
  confirmed: HashSet[MultiAddress]

method verify*(
    self: MockVerifier, address: MultiAddress
): Future[Opt[AddrState]] {.async: (raises: [CancelledError]).} =
  self.probed.add(address)
  if address in self.confirmed:
    return Opt.some(AddrState.Confirmed)
  Opt.some(AddrState.Unreachable)

proc addPublicObservation(sw: Switch, ip: string, port = 40000) =
  let
    peer = PeerId.random(Rng.instance().libp2pRng).expect("valid")
    observed = MultiAddress.init("/ip4/" & ip & "/tcp/" & $port).expect("valid")
  discard sw.addressManager.addObservation(peer, observed)

proc newAddressManagedSwitch(): Switch =
  SwitchBuilder
    .new()
    .withRng(Rng.instance().libp2pRng)
    .withPrivateKey(PrivateKey.random(Rng.instance().libp2pRng).expect("valid"))
    .withAddresses(@[MultiAddress.init("/ip4/127.0.0.1/tcp/0").expect("valid")])
    .withAddressManager(AddressManagerConfig(minCount: 1))
    .withAddressPolicy(dialableMixAddressPolicy)
    .withTcpTransport({ServerFlags.ReuseAddr})
    .withNoise()
    .withYamux()
    .build()

proc findCandidate(sw: Switch, address: MultiAddress): Option[AddrCandidate] =
  for c in sw.addressManager.candidates():
    if c.address == address:
      return some(c)
  none(AddrCandidate)

asyncchecksuite "NAT reaction - port mapping":
  var sw: Switch
  var autoRelay: AutoRelayService
  var disc: Discovery

  setup:
    autoRelay = AutoRelayService.new(
      1, relayClientModule.RelayClient.new(), nil, Rng.instance().libp2pRng
    )
    sw = newStandardSwitch()
    await sw.start()
    disc = Discovery.new(sw, isServer = false)

  teardown:
    await sw.stop()

    if autoRelay.isRunning:
      await autoRelay.stop(sw)

  test "a new mapping keeps the relay running until direct reachability is confirmed":
    let mapper = MockMapNatPortMapper(tcpResult: mappingOk(cint(1), 9000))

    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )
    check mapper.portMapping.isSome
    check autoRelay.isRunning
    check not disc.isServerMode()

    await mapper.handleNatStatus(Reachable, Opt.none(MultiAddress), disc, sw, autoRelay)
    check mapper.portMapping.isSome
    check not autoRelay.isRunning
    check disc.isServerMode()

  test "handleNatStatus starts autoRelay when NotReachable with no mapped ports":
    let mapper = MockNatPortMapper(mappedPorts: none((Port, MappingProtocol)))

    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )

    check autoRelay.isRunning
    check not disc.isServerMode()

  test "handleNatStatus keeps a live mapping and starts relay when NotReachable":
    privateAccess(PortMapping)
    let dialBack = MultiAddress.init("/ip4/1.2.3.4/tcp/8080").expect("valid")
    let mapper = MockMapNatPortMapper(live: true)
    mapper.portMapping = some(
      PortMapping(
        tcpMappingId: cint(1),
        activeMappingProtocol: MappingProtocol.UPnP,
        activeTcpPort: Port(9000),
      )
    )

    await mapper.handleNatStatus(NotReachable, Opt.some(dialBack), disc, sw, autoRelay)

    check autoRelay.isRunning
    check mapper.portMapping.isSome # the live mapping is kept
    check mapper.destroyed.len == 0 # never torn down
    check not disc.isServerMode()

  test "handleNatStatus recreates a dead mapping instead of pinning it":
    privateAccess(PortMapping)
    let dialBack = MultiAddress.init("/ip4/1.2.3.4/tcp/8080").expect("valid")
    let mapper = MockMapNatPortMapper(live: false, tcpResult: mappingOk(cint(10), 9000))
    mapper.portMapping = some(
      PortMapping(
        tcpMappingId: cint(1),
        activeMappingProtocol: MappingProtocol.UPnP,
        activeTcpPort: Port(9000),
      )
    )

    await mapper.handleNatStatus(NotReachable, Opt.some(dialBack), disc, sw, autoRelay)

    check mapper.destroyed == @[cint(1)] # the dead mapping is torn down
    check mapper.portMapping.isSome # replaced by a fresh one
    check autoRelay.isRunning

  test "handleNatStatus stops relay and exits client mode when mapping is created and node is Reachable":
    let dialBack = MultiAddress.init("/ip4/1.2.3.4/tcp/8080").expect("valid")
    let mapper = MockNatPortMapper(mappedPorts: none((Port, MappingProtocol)))

    await mapper.handleNatStatus(Reachable, Opt.some(dialBack), disc, sw, autoRelay)

    check not autoRelay.isRunning
    check disc.isServerMode()

  test "Reachable without a dialback address stops relay and enables DHT server mode":
    let mapper = MockNatPortMapper(mappedPorts: none((Port, MappingProtocol)))
    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )
    check autoRelay.isRunning
    check not disc.isServerMode()

    # AddressManager reachability notifications no longer carry a dialback address.
    await mapper.handleNatStatus(Reachable, Opt.none(MultiAddress), disc, sw, autoRelay)
    check not autoRelay.isRunning
    check disc.isServerMode()

  test "handleNatStatus does nothing after the mapper is stopped":
    let dialBack = MultiAddress.init("/ip4/1.2.3.4/tcp/8080").expect("valid")
    let mapper =
      MockNatPortMapper(mappedPorts: some((Port(9000), MappingProtocol.UPnP)))
    mapper.stop()

    await mapper.handleNatStatus(NotReachable, Opt.some(dialBack), disc, sw, autoRelay)

    check not autoRelay.isRunning

  test "handleNatStatus retries the port mapping on the next NotReachable after a failure":
    # A failed mapping must not disable the mapper: close() resets plum so the
    # next AutoNAT iteration re-runs discover and tries again.
    let mapper = MockMapNatPortMapper(
      tcpResult: Result[MappingResult, string].err("tcp mapping failed")
    )

    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )
    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )

    check mapper.initAttempts == 2
    check mapper.createAttempts == @[PlumProtocol.TCP, PlumProtocol.TCP]

proc mapperWith(protocol: MappingProtocol): Option[NatPortMapper] =
  some(NatPortMapper(portMapping: some(PortMapping(activeMappingProtocol: protocol))))

asyncchecksuite "NAT - portMappingStr":
  test "no mapper is none":
    check portMappingStr(none(NatPortMapper)) == "none"

  test "mapper without an active protocol is none":
    check portMappingStr(some(NatPortMapper())) == "none"

  test "UPnP maps to upnp":
    check portMappingStr(mapperWith(MappingProtocol.UPnP)) == "upnp"

  test "NAT-PMP maps to pmp":
    check portMappingStr(mapperWith(MappingProtocol.NatPmp)) == "pmp"

  test "PCP maps to pcp":
    check portMappingStr(mapperWith(MappingProtocol.PCP)) == "pcp"

  test "Direct maps to direct":
    check portMappingStr(mapperWith(MappingProtocol.Direct)) == "direct"

  test "Unknown maps to none":
    check portMappingStr(mapperWith(MappingProtocol.Unknown)) == "none"

asyncchecksuite "NAT - mapNatPorts":
  test "returns the mapped port when the mapping succeeds":
    let mapper = MockMapNatPortMapper(tcpResult: mappingOk(cint(1), 9000))

    check (await mapper.mapNatPorts()) == some((Port(9000), MappingProtocol.UPnP))
    check mapper.destroyed.len == 0

  test "gives up when the TCP mapping fails":
    let mapper = MockMapNatPortMapper(
      tcpResult: Result[MappingResult, string].err("tcp mapping failed")
    )

    check (await mapper.mapNatPorts()).isNone
    check mapper.createAttempts == @[PlumProtocol.TCP]
    check mapper.destroyed.len == 0 # nothing to clean up

  test "does not map when configured with an external IP":
    let mapper = MockMapNatPortMapper(
      natConfig: nat.NatConfig(hasExtIp: true, extIp: parseIpAddress("1.2.3.4"))
    )

    check (await mapper.mapNatPorts()).isNone
    check mapper.createAttempts.len == 0 # short-circuits before any mapping

  test "reuses the existing mapping when it is still live":
    privateAccess(PortMapping)
    let mapper = MockMapNatPortMapper(live: true)
    mapper.portMapping = some(
      PortMapping(
        tcpMappingId: cint(1),
        activeMappingProtocol: MappingProtocol.UPnP,
        activeTcpPort: Port(9000),
      )
    )

    check (await mapper.mapNatPorts()) == some((Port(9000), MappingProtocol.UPnP))
    check mapper.createAttempts.len == 0

  test "does not map after stop, maps again after start":
    let mapper = MockMapNatPortMapper(tcpResult: mappingOk(cint(1), 9000))

    mapper.stop()

    check (await mapper.mapNatPorts()).isNone
    check mapper.createAttempts.len == 0

    mapper.start()

    check (await mapper.mapNatPorts()) == some((Port(9000), MappingProtocol.UPnP))

proc mountAndStart(switch: Switch, discovery: Discovery) {.async.} =
  switch.mount(discovery.kad)
  switch.mount(discovery.serviceDiscovery)
  await switch.start()

proc waitForProvider(
    discovery: Discovery, serviceId: string, provider: PeerId
): Future[seq[PeerRecord]] {.async.} =
  for _ in 0 ..< 50:
    let found = (await discovery.findServiceProviders(serviceId)).tryGet()
    if found.anyIt(it.peerId == provider):
      return found
    await sleepAsync(100.milliseconds)

asyncchecksuite "NAT - connecting to NAT servers":
  var
    advertiserSwitch: Switch
    clientSwitch: Switch
    advertiser: Discovery
    client: Discovery

  setup:
    advertiserSwitch = newStandardSwitch()
    advertiser = Discovery.new(advertiserSwitch, providedServices = [AutonatServiceId])
    await advertiserSwitch.mountAndStart(advertiser)
    advertiser.startAdvertisingServices()

    clientSwitch = newStandardSwitch()
    client = Discovery.new(
      clientSwitch,
      bootstrapNodes =
        [(advertiserSwitch.peerInfo.peerId, advertiserSwitch.peerInfo.addrs)],
      isServer = false,
    )
    await clientSwitch.mountAndStart(client)

  teardown:
    await clientSwitch.stop()
    await advertiserSwitch.stop()

  proc connectedOutbound(switch: Switch): bool =
    advertiserSwitch.peerInfo.peerId in switch.connectedPeers(Direction.Out)

  proc inboundSwitch(): Future[Switch] {.async.} =
    let switch = newStandardSwitch()
    await switch.start()
    await advertiserSwitch.connect(switch.peerInfo.peerId, switch.peerInfo.addrs)
    check eventually(switch.isConnected(advertiserSwitch.peerInfo.peerId))
    check not switch.connectedOutbound()
    switch

  test "connecting to service providers connects to the advertiser":
    discard
      await client.waitForProvider(AutonatServiceId, advertiserSwitch.peerInfo.peerId)
    await clientSwitch.disconnect(advertiserSwitch.peerInfo.peerId)
    check not clientSwitch.isConnected(advertiserSwitch.peerInfo.peerId)

    await connectMissing(
      client, clientSwitch, AutonatServiceId, client.autonatServers(), 1
    )

    check clientSwitch.connectedOutbound()

  test "connecting to service providers connects to none with a limit of zero":
    discard
      await client.waitForProvider(AutonatServiceId, advertiserSwitch.peerInfo.peerId)
    await clientSwitch.disconnect(advertiserSwitch.peerInfo.peerId)

    await connectMissing(
      client, clientSwitch, AutonatServiceId, client.autonatServers(), 0
    )

    check not clientSwitch.isConnected(advertiserSwitch.peerInfo.peerId)

  test "connecting to service providers dials out to a server connected inbound":
    let switch = await inboundSwitch()

    await connectMissing(client, switch, AutonatServiceId, client.autonatServers(), 1)

    check switch.connectedOutbound()

    await switch.stop()

  test "connecting to service providers connects when the connection slots are full":
    discard
      await client.waitForProvider(AutonatServiceId, advertiserSwitch.peerInfo.peerId)
    let
      fullSwitch = newStandardSwitch(maxConnections = 1)
      otherSwitch = newStandardSwitch()
    await fullSwitch.start()
    await otherSwitch.start()
    await fullSwitch.connect(otherSwitch.peerInfo.peerId, otherSwitch.peerInfo.addrs)

    expect DialFailedError:
      await fullSwitch.connect(
        advertiserSwitch.peerInfo.peerId, advertiserSwitch.peerInfo.addrs
      )

    await connectMissing(
      client, fullSwitch, AutonatServiceId, client.autonatServers(), 1
    )

    check fullSwitch.connectedOutbound()

    await fullSwitch.stop()
    await otherSwitch.stop()

asyncchecksuite "NAT - AutoNAT helper target":
  var bootstrap, clientSwitch: Switch
  var client: Discovery

  setup:
    bootstrap = newStandardSwitch()
    clientSwitch = newStandardSwitch()

  teardown:
    await clientSwitch.stop()
    await bootstrap.stop()

  proc bootstrapClient() {.async.} =
    await bootstrap.mountAndStart(Discovery.new(bootstrap))
    client = Discovery.new(
      clientSwitch,
      bootstrapNodes = [(bootstrap.peerInfo.peerId, bootstrap.peerInfo.addrs)],
      isServer = false,
    )
    await clientSwitch.mountAndStart(client)
    await clientSwitch.connect(bootstrap.peerInfo.peerId, bootstrap.peerInfo.addrs)

  test "a plain bootstrap leaves room for a separately advertised AutoNAT server":
    await bootstrapClient()
    check clientSwitch.countAutonatHelpers() == 0

    let server = newStandardSwitch()
    server.mount(AutonatV2.new(server))
    let serverDiscovery = Discovery.new(
      server,
      bootstrapNodes = [(bootstrap.peerInfo.peerId, bootstrap.peerInfo.addrs)],
      providedServices = [AutonatServiceId],
    )
    await server.mountAndStart(serverDiscovery)
    defer:
      await server.stop()
    serverDiscovery.startAdvertisingServices()
    let found = await client.waitForProvider(AutonatServiceId, server.peerInfo.peerId)
    check found.anyIt(it.peerId == server.peerInfo.peerId)
    await connectMissing(
      client,
      clientSwitch,
      AutonatServiceId,
      client.autonatServers(),
      1 - clientSwitch.countAutonatHelpers(),
    )
    check eventually(clientSwitch.countAutonatHelpers() == 1)

  test "a capable bootstrap counts without a service advertisement":
    bootstrap.mount(AutonatV2.new(bootstrap))
    await bootstrapClient()
    check eventually(clientSwitch.countAutonatHelpers() == 1)

    await bootstrap.connect(
      clientSwitch.peerInfo.peerId, clientSwitch.peerInfo.addrs, reuseConnection = false
    )
    check eventually(clientSwitch.countAutonatHelpers() == 0)

asyncchecksuite "NAT - mapped address resolution":
  test "toAddrSource maps MappingProtocol to AddrSource":
    check toAddrSource(MappingProtocol.UPnP) == AddrSource.Upnp
    check toAddrSource(MappingProtocol.NatPmp) == AddrSource.NatPmp
    check toAddrSource(MappingProtocol.PCP) == AddrSource.PortMapped
    check toAddrSource(MappingProtocol.Direct) == AddrSource.PortMapped
    check toAddrSource(MappingProtocol.Unknown) == AddrSource.PortMapped

  test "resolveMappedAddresses uses public externalHost alone when observations match or are absent":
    let sw = newAddressManagedSwitch()
    await sw.start()
    defer:
      await sw.stop()

    let expected = MappedAddressCandidates(
      router: some(MultiAddress.init("/ip4/1.2.3.4/tcp/49152").expect("valid")),
      observed: none(MultiAddress),
    )

    # No peer observations yet
    check resolveMappedAddresses("1.2.3.4", Port(49152), sw.addressManager) == expected
    # Whitespace-padded externalHost is trimmed
    check resolveMappedAddresses("  1.2.3.4  ", Port(49152), sw.addressManager) ==
      expected

    # Matching peer observation avoids duplicate observed candidate
    sw.addPublicObservation("1.2.3.4")
    check resolveMappedAddresses("1.2.3.4", Port(49152), sw.addressManager) == expected

  test "resolveMappedAddresses offers both router and differing observed IPv4 side-by-side":
    let sw = newAddressManagedSwitch()
    await sw.start()
    defer:
      await sw.stop()

    sw.addPublicObservation("8.8.8.8")
    let resolved = resolveMappedAddresses("1.2.3.4", Port(49152), sw.addressManager)
    check resolved ==
      MappedAddressCandidates(
        router: some(MultiAddress.init("/ip4/1.2.3.4/tcp/49152").expect("valid")),
        observed: some(MultiAddress.init("/ip4/8.8.8.8/tcp/49152").expect("valid")),
      )

  test "resolveMappedAddresses keeps public IPv6 externalHost router-only even with IPv4 observation":
    let sw = newAddressManagedSwitch()
    await sw.start()
    defer:
      await sw.stop()

    sw.addPublicObservation("8.8.8.8")
    let resolved =
      resolveMappedAddresses("2606:4700:4700::1111", Port(49152), sw.addressManager)
    check resolved ==
      MappedAddressCandidates(
        router:
          some(MultiAddress.init("/ip6/2606:4700:4700::1111/tcp/49152").expect("valid")),
        observed: none(MultiAddress),
      )

  test "resolveMappedAddresses falls back to observed public IP behind double NAT":
    let sw = newAddressManagedSwitch()
    await sw.start()
    defer:
      await sw.stop()

    sw.addPublicObservation("8.8.8.8")

    # RFC1918 private WAN IP on inner router (e.g. ISP DMZ -> UniFi WAN)
    check resolveMappedAddresses("192.168.30.100", Port(49152), sw.addressManager) ==
      MappedAddressCandidates(
        router: none(MultiAddress),
        observed: some(MultiAddress.init("/ip4/8.8.8.8/tcp/49152").expect("valid")),
      )

    # CGNAT RFC6598 WAN IP
    check resolveMappedAddresses("100.64.1.2", Port(8500), sw.addressManager) ==
      MappedAddressCandidates(
        router: none(MultiAddress),
        observed: some(MultiAddress.init("/ip4/8.8.8.8/tcp/8500").expect("valid")),
      )

    # Link-local RFC3927 IPv4 and link-local IPv6
    check resolveMappedAddresses("169.254.1.2", Port(8500), sw.addressManager) ==
      MappedAddressCandidates(
        router: none(MultiAddress),
        observed: some(MultiAddress.init("/ip4/8.8.8.8/tcp/8500").expect("valid")),
      )
    check resolveMappedAddresses("fe80::1", Port(8500), sw.addressManager) ==
      MappedAddressCandidates(
        router: none(MultiAddress),
        observed: some(MultiAddress.init("/ip4/8.8.8.8/tcp/8500").expect("valid")),
      )

    # Empty or unparseable externalHost
    let expected8500 = MappedAddressCandidates(
      router: none(MultiAddress),
      observed: some(MultiAddress.init("/ip4/8.8.8.8/tcp/8500").expect("valid")),
    )
    check resolveMappedAddresses("", Port(8500), sw.addressManager) == expected8500
    check resolveMappedAddresses("not-an-ip", Port(8500), sw.addressManager) ==
      expected8500

  test "resolveMappedAddresses skips private externalHost when no public IP is observed":
    let sw = newAddressManagedSwitch()
    await sw.start()
    defer:
      await sw.stop()

    let empty = MappedAddressCandidates()
    check resolveMappedAddresses("192.168.30.100", Port(49152), sw.addressManager) ==
      empty

    # Private LAN observation must not be treated as a public IP either
    sw.addPublicObservation("10.0.0.5")
    check resolveMappedAddresses("192.168.30.100", Port(49152), sw.addressManager) ==
      empty

  test "resolveMappedAddresses returns none for port 0":
    let sw = newAddressManagedSwitch()
    await sw.start()
    defer:
      await sw.stop()

    check resolveMappedAddresses("1.2.3.4", Port(0), sw.addressManager) ==
      MappedAddressCandidates()

asyncchecksuite "NAT reaction - feeding mapped address to AddressManager":
  var sw: Switch
  var autoRelay: AutoRelayService
  var disc: Discovery

  setup:
    autoRelay = AutoRelayService.new(
      1, relayClientModule.RelayClient.new(), nil, Rng.instance().libp2pRng
    )
    sw = newAddressManagedSwitch()
    await sw.start()
    disc = Discovery.new(sw, isServer = false)

  teardown:
    if autoRelay.isRunning:
      await autoRelay.stop(sw)
    await sw.stop()

  test "previously refuted Identify guess is healed immediately once port mapping succeeds":
    let listenPort = getTcpPort(sw.peerInfo.listenAddrs[0]).get()
    let mappedAddr =
      MultiAddress.init("/ip4/1.2.3.4/tcp/" & $listenPort).expect("valid")
    let verifier = MockVerifier()
    let mapper = MockMapNatPortMapper(
      live: true,
      tcpResult: mappingOk(cint(1), listenPort.uint16, externalHost = "1.2.3.4"),
    )
    defer:
      mapper.stop()

    sw.addressManager.deriveIdentifyCandidates = true
    sw.addressManager.verifyInterval = 1.hours
    sw.addPublicObservation("1.2.3.4")

    sw.addressManager.onReachabilityChange = proc(
        reachability: NetworkReachability
    ) {.async: (raises: [CancelledError]).} =
      if reachability == NotReachable:
        # Simulate the router opening the port right as UPnP mapping succeeds.
        verifier.confirmed.incl(mappedAddr)
      await mapper.handleNatStatus(
        reachability, Opt.none(MultiAddress), disc, sw, autoRelay
      )

    # First verification pass refutes the Identify guess (port closed) and calls
    # handleNatStatus(NotReachable) while AddressManager.verifying is still true.
    sw.addressManager.verifier = verifier

    # Must verify and confirm immediately (no 1-hour / 12-run refuted-guess wait).
    check eventually(sw.addressManager.reachability() == NetworkReachability.Reachable)
    check eventually(not autoRelay.isRunning)
    check eventually(disc.isServerMode())
    check mappedAddr in sw.addressManager.confirmedAddrs()
    check mappedAddr in sw.peerInfo.addrs
    let candidate = sw.findCandidate(mappedAddr)
    check candidate.isSome
    check AddrSource.Upnp in candidate.get.sources
    check verifier.probed.count(mappedAddr) >= 2

  test "remapped external port with NAT-PMP is registered and verified immediately":
    let listenPort = getTcpPort(sw.peerInfo.listenAddrs[0]).get()
    let extPort =
      if listenPort == Port(49152):
        Port(49153)
      else:
        Port(49152)
    let mappedAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/" & $extPort).expect("valid")
    let verifier = MockVerifier(confirmed: [mappedAddr].toHashSet)
    let mapper = MockMapNatPortMapper(
      live: true,
      tcpResult: mappingOk(
        cint(1),
        extPort.uint16,
        externalHost = "1.2.3.4",
        protocol = MappingProtocol.NatPmp,
      ),
    )
    defer:
      mapper.stop()

    sw.addressManager.deriveIdentifyCandidates = true
    sw.addressManager.verifyInterval = 1.hours
    sw.addPublicObservation("1.2.3.4")

    sw.addressManager.onReachabilityChange = proc(
        reachability: NetworkReachability
    ) {.async: (raises: [CancelledError]).} =
      await mapper.handleNatStatus(
        reachability, Opt.none(MultiAddress), disc, sw, autoRelay
      )

    sw.addressManager.verifier = verifier

    check eventually(sw.addressManager.reachability() == NetworkReachability.Reachable)
    check eventually(not autoRelay.isRunning)
    check eventually(disc.isServerMode())
    check mappedAddr in sw.addressManager.confirmedAddrs()
    check mappedAddr in sw.peerInfo.addrs
    let candidate = sw.findCandidate(mappedAddr)
    check candidate.isSome
    check AddrSource.NatPmp in candidate.get.sources

  test "double NAT private externalHost combines observed public IP and external port":
    let extPort = Port(49152)
    let expectedAddr = MultiAddress.init("/ip4/8.8.8.8/tcp/49152").expect("valid")
    let privateWanAddr =
      MultiAddress.init("/ip4/192.168.30.100/tcp/49152").expect("valid")
    let verifier = MockVerifier(confirmed: [expectedAddr].toHashSet)
    let mapper = MockMapNatPortMapper(
      live: true,
      tcpResult: mappingOk(
        cint(1),
        extPort.uint16,
        externalHost = "192.168.30.100",
        protocol = MappingProtocol.UPnP,
      ),
    )
    defer:
      mapper.stop()

    sw.addressManager.deriveIdentifyCandidates = true
    sw.addressManager.verifyInterval = 1.hours
    sw.addPublicObservation("8.8.8.8")

    sw.addressManager.onReachabilityChange = proc(
        reachability: NetworkReachability
    ) {.async: (raises: [CancelledError]).} =
      await mapper.handleNatStatus(
        reachability, Opt.none(MultiAddress), disc, sw, autoRelay
      )

    sw.addressManager.verifier = verifier

    check eventually(sw.addressManager.reachability() == NetworkReachability.Reachable)
    check eventually(not autoRelay.isRunning)
    check eventually(disc.isServerMode())
    check expectedAddr in sw.addressManager.confirmedAddrs()
    check expectedAddr in sw.peerInfo.addrs
    let candidate = sw.findCandidate(expectedAddr)
    check candidate.isSome
    check candidate.get.sources == {AddrSource.Identify}
    check privateWanAddr notin verifier.probed
    check sw.findCandidate(privateWanAddr).isNone

  test "double NAT without observed public IP skips private WAN IP until observation arrives":
    let expectedAddr = MultiAddress.init("/ip4/8.8.8.8/tcp/49152").expect("valid")
    let privateWanAddr =
      MultiAddress.init("/ip4/192.168.30.100/tcp/49152").expect("valid")
    let mapper = MockMapNatPortMapper(
      live: true, tcpResult: mappingOk(cint(1), 49152, externalHost = "192.168.30.100")
    )
    defer:
      mapper.stop()

    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )

    check sw.findCandidate(privateWanAddr).isNone
    check sw.findCandidate(expectedAddr).isNone
    check privateWanAddr notin sw.peerInfo.addrs

    # Once Identify observes the ISP's public IP, the observed mapper adds it as
    # AddrSource.Identify so it stays hidden from peerInfo.addrs until AutoNAT confirms it.
    sw.addPublicObservation("8.8.8.8")
    await sw.peerInfo.update()

    let candidate = sw.findCandidate(expectedAddr)
    check candidate.isSome
    check candidate.get.sources == {AddrSource.Identify}
    check expectedAddr notin sw.peerInfo.addrs

    # Once AutoNAT confirms the observed mapped address, it is announced.
    sw.addressManager.verifyInterval = 1.hours
    sw.addressManager.verifier = MockVerifier(confirmed: [expectedAddr].toHashSet)
    check eventually(expectedAddr in sw.addressManager.confirmedAddrs())
    check eventually(expectedAddr in sw.peerInfo.addrs)

  test "firewall blocking mapped port keeps relay running and withdraws unverified address":
    let mappedAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/49152").expect("valid")
    let verifier = MockVerifier() # rejects everything initially
    let mapper = MockMapNatPortMapper(
      live: true, tcpResult: mappingOk(cint(1), 49152, externalHost = "1.2.3.4")
    )
    defer:
      mapper.stop()

    sw.addressManager.deriveIdentifyCandidates = true
    sw.addressManager.verifyInterval = 1.hours
    sw.addPublicObservation("1.2.3.4")

    sw.addressManager.onReachabilityChange = proc(
        reachability: NetworkReachability
    ) {.async: (raises: [CancelledError]).} =
      await mapper.handleNatStatus(
        reachability, Opt.none(MultiAddress), disc, sw, autoRelay
      )

    sw.addressManager.verifier = verifier

    # Mapped address is probed immediately and marked Unreachable, not dropped.
    check eventually(mappedAddr in verifier.probed)
    check eventually(
      sw.findCandidate(mappedAddr).isSome and
        sw.findCandidate(mappedAddr).get.state == AddrState.Unreachable
    )
    # Withdrawn from peerInfo.addrs while relay remains running.
    check eventually(mappedAddr notin sw.peerInfo.addrs)
    check autoRelay.isRunning
    check not disc.isServerMode()

    # Once the firewall opens, the retained candidate confirms on the next check.
    verifier.confirmed.incl(mappedAddr)
    sw.addressManager.triggerVerification()
    check eventually(sw.addressManager.reachability() == NetworkReachability.Reachable)
    check eventually(not autoRelay.isRunning)
    check eventually(disc.isServerMode())
    check mappedAddr in sw.peerInfo.addrs

  test "close and stop remove the mapper and stale candidate cleanly":
    let mappedAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/49152").expect("valid")
    let mapper = MockMapNatPortMapper(
      live: true, tcpResult: mappingOk(cint(1), 49152, externalHost = "1.2.3.4")
    )

    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )
    check sw.findCandidate(mappedAddr).isSome
    check AddrSource.Upnp in sw.addressManager.mapperSources()

    mapper.stop()

    check AddrSource.Upnp notin sw.addressManager.mapperSources()
    check AddrSource.Identify notin sw.addressManager.mapperSources()
    check sw.findCandidate(mappedAddr).isNone
    # A subsequent peerInfo.update() must not re-add the removed mapping.
    await sw.peerInfo.update()
    check sw.findCandidate(mappedAddr).isNone
    check mappedAddr notin sw.peerInfo.addrs

  test "failed mapping recreation clears the stale candidate and announced address":
    let mappedAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/49152").expect("valid")
    let mapper = MockMapNatPortMapper(
      live: true, tcpResult: mappingOk(cint(1), 49152, externalHost = "1.2.3.4")
    )
    defer:
      mapper.stop()

    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )
    check mappedAddr in sw.peerInfo.addrs
    check sw.findCandidate(mappedAddr).isSome

    # Mapping dies and router refuses recreation.
    mapper.live = false
    mapper.tcpResult = Result[MappingResult, string].err("mapping refused")

    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )

    check AddrSource.Upnp notin sw.addressManager.mapperSources()
    check sw.findCandidate(mappedAddr).isNone
    check mappedAddr notin sw.peerInfo.addrs

  test "recreating a dead mapping with a new port and protocol replaces the candidate":
    let firstAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/49152").expect("valid")
    let secondAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/49153").expect("valid")
    let mapper = MockMapNatPortMapper(
      live: true,
      tcpResult: mappingOk(
        cint(1), 49152, externalHost = "1.2.3.4", protocol = MappingProtocol.UPnP
      ),
    )
    defer:
      mapper.stop()

    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )
    check sw.findCandidate(firstAddr).isSome
    check AddrSource.Upnp in sw.findCandidate(firstAddr).get.sources

    # Mapping dies and is recreated on a different port with NAT-PMP.
    mapper.live = false
    mapper.tcpResult = mappingOk(
      cint(2), 49153, externalHost = "1.2.3.4", protocol = MappingProtocol.NatPmp
    )

    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )

    check sw.findCandidate(firstAddr).isNone
    check firstAddr notin sw.peerInfo.addrs
    check sw.findCandidate(secondAddr).isSome
    check AddrSource.NatPmp in sw.findCandidate(secondAddr).get.sources
    check secondAddr in sw.peerInfo.addrs
    check AddrSource.Upnp notin sw.addressManager.mapperSources()
    check AddrSource.NatPmp in sw.addressManager.mapperSources()

  test "double NAT firewall blocking Identify-sourced mapped address stays hidden and heals without tight loop":
    let extPort = Port(49152)
    let expectedAddr = MultiAddress.init("/ip4/8.8.8.8/tcp/49152").expect("valid")
    let verifier = MockVerifier() # firewall initially closed
    let mapper = MockMapNatPortMapper(
      live: true,
      tcpResult: mappingOk(
        cint(1),
        extPort.uint16,
        externalHost = "192.168.30.100",
        protocol = MappingProtocol.UPnP,
      ),
    )
    defer:
      mapper.stop()

    sw.addressManager.deriveIdentifyCandidates = true
    sw.addressManager.verifyInterval = 1.hours
    sw.addPublicObservation("8.8.8.8")

    sw.addressManager.onReachabilityChange = proc(
        reachability: NetworkReachability
    ) {.async: (raises: [CancelledError]).} =
      await mapper.handleNatStatus(
        reachability, Opt.none(MultiAddress), disc, sw, autoRelay
      )

    sw.addressManager.verifier = verifier

    check eventually(expectedAddr in verifier.probed)
    check expectedAddr notin sw.peerInfo.addrs
    check autoRelay.isRunning
    check not disc.isServerMode()

    # Wait briefly to verify no tight re-probe loop occurs while blocked.
    let probesBefore = verifier.probed.count(expectedAddr)
    await sleepAsync(150.milliseconds)
    check verifier.probed.count(expectedAddr) == probesBefore
    check expectedAddr notin sw.peerInfo.addrs

    # Once the firewall opens, the next verification pass confirms it immediately
    # without waiting for a 12-run refuted-guess lockout.
    verifier.confirmed.incl(expectedAddr)
    sw.addressManager.triggerVerification()
    check eventually(sw.addressManager.reachability() == NetworkReachability.Reachable)
    check eventually(not autoRelay.isRunning)
    check eventually(disc.isServerMode())
    check expectedAddr in sw.peerInfo.addrs

  test "ISP IP change on a live mapping confirms the new observed IPv4 while retiring the stale router address":
    let listenPort = getTcpPort(sw.peerInfo.listenAddrs[0]).get()
    let extPort =
      if listenPort == Port(49152):
        Port(49153)
      else:
        Port(49152)
    let oldAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/" & $extPort).expect("valid")
    let newAddr = MultiAddress.init("/ip4/5.6.7.8/tcp/" & $extPort).expect("valid")
    let verifier = MockVerifier(confirmed: [oldAddr].toHashSet)
    let mapper = MockMapNatPortMapper(
      live: true,
      tcpResult: mappingOk(
        cint(1),
        extPort.uint16,
        externalHost = "1.2.3.4",
        protocol = MappingProtocol.UPnP,
      ),
    )
    defer:
      mapper.stop()

    sw.addressManager.deriveIdentifyCandidates = true
    sw.addressManager.verifyInterval = 1.hours
    sw.addPublicObservation("1.2.3.4")

    sw.addressManager.onReachabilityChange = proc(
        reachability: NetworkReachability
    ) {.async: (raises: [CancelledError]).} =
      await mapper.handleNatStatus(
        reachability, Opt.none(MultiAddress), disc, sw, autoRelay
      )

    sw.addressManager.verifier = verifier

    check eventually(sw.addressManager.reachability() == NetworkReachability.Reachable)
    check eventually(not autoRelay.isRunning)
    check eventually(disc.isServerMode())
    check oldAddr in sw.peerInfo.addrs
    check sw.findCandidate(oldAddr).get.sources == {AddrSource.Upnp}

    # Let the Reachable notification's verifyCandidates pass unwind so
    # triggerVerification() below is not ignored while `verifying` is still true.
    await sleepAsync(20.milliseconds)

    # ISP rotates the WAN IP while the router's port mapping stays live with
    # its cached externalHost = "1.2.3.4". Two distinct peers observe 5.6.7.8.
    verifier.confirmed = [newAddr].toHashSet
    sw.addPublicObservation("5.6.7.8")
    sw.addPublicObservation("5.6.7.8")

    # Next verification pass sees oldAddr unreachable and flips Reachable -> NotReachable.
    # NatPortMapper offers observed 5.6.7.8:extPort (under Identify) beside the stale
    # router address and triggers an immediate verification pass to confirm it.
    sw.addressManager.triggerVerification()

    check eventually(newAddr in sw.addressManager.confirmedAddrs())
    check eventually(sw.addressManager.reachability() == NetworkReachability.Reachable)
    check eventually(not autoRelay.isRunning)
    check eventually(disc.isServerMode())
    check newAddr in sw.peerInfo.addrs
    check oldAddr notin sw.peerInfo.addrs
    let oldCandidate = sw.findCandidate(oldAddr)
    check oldCandidate.isSome
    check oldCandidate.get.sources == {AddrSource.Upnp}
    check oldCandidate.get.state == AddrState.Unreachable
    let newCandidate = sw.findCandidate(newAddr)
    check newCandidate.isSome
    check newCandidate.get.sources == {AddrSource.Identify}

  test "first NotReachable with Mix enabled skips unverified mapped address and adopts relay until confirmed":
    let
      mappedAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/49152").expect("valid")
      circuitAddr = MultiAddress
        .init(
          "/ip4/5.6.7.8/tcp/4002/p2p/16Uiu2HAmQu456Ae52JqPuqog6wCex47LLvNY8oHMBC4GRRtaStHs/p2p-circuit"
        )
        .expect("valid")

    var nodeInfo = MixNodeInfo.generateRandom(0, Rng.instance().libp2pRng)
    nodeInfo.multiAddr = mixUnsetMultiAddr()
    let
      mixPeerId = nodeInfo.peerId
      mixKey = PrivateKey(scheme: Secp256k1, skkey: nodeInfo.libp2pPrivKey)
      mixSw = SwitchBuilder
        .new()
        .withRng(Rng.instance().libp2pRng)
        .withPrivateKey(mixKey)
        .withAddresses(@[MultiAddress.init("/ip4/127.0.0.1/tcp/0").expect("valid")])
        .withAddressManager(AddressManagerConfig(minCount: 1))
        .withAddressPolicy(dialableMixAddressPolicy)
        .withTcpTransport({ServerFlags.ReuseAddr})
        .withNoise()
        .withYamux()
        .build()

    await mixSw.start()
    defer:
      await mixSw.stop()

    let
      mixDisc = Discovery.new(mixSw, isServer = false)
      mixProto = MixProtocol.new(nodeInfo, mixSw)
      mixRelay = AutoRelayService.new(
        1, relayClientModule.RelayClient.new(), nil, Rng.instance().libp2pRng
      )
    defer:
      if mixRelay.isRunning:
        await mixRelay.stop(mixSw)

    mixDisc.mixProto = mixProto
    mixSw.peerInfo.addressMappers.add(
      mixProto.addressMapper(mixSw.peerInfo.addressPolicy, mixSw.addressManager)
    )
    mixSw.peerInfo.addObserver(mixDisc.mixAddressObserver())

    var relayAddrs: seq[MultiAddress] = @[]
    let relayMapper: AddressMapper = proc(
        listenAddrs: seq[MultiAddress]
    ): Future[seq[MultiAddress]] {.async: (raises: [CancelledError]).} =
      listenAddrs & relayAddrs
    mixSw.addressManager.addMapper(relayMapper, AddrSource.Circuit)

    let verifier = MockVerifier() # firewall initially blocks mappedAddr
    let mapper = MockMapNatPortMapper(
      live: true, tcpResult: mappingOk(cint(1), 49152, externalHost = "1.2.3.4")
    )
    defer:
      mapper.stop()

    mixSw.addressManager.verifyInterval = 1.hours

    proc mixEndpoints(addrs: seq[MultiAddress]): seq[string] =
      for address in addrs:
        if address.isMTAddress():
          let info = MixPubInfo.fromMixAddress(address, Opt.some(mixPeerId)).expect(
              "a MixTransport address of this node"
            )
          result.add($info.multiAddr)

    # First NotReachable registers UPnP mappedAddr before relay reservation completes.
    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), mixDisc, mixSw, mixRelay
    )

    # Plain UPnP address is present, but Mix must NOT adopt the unverified direct endpoint.
    check mappedAddr in mixSw.peerInfo.addrs
    check mixEndpoints(mixSw.peerInfo.addrs).len == 0
    check $mixProto.localMixPubInfo.tryGet().multiAddr == $mixUnsetMultiAddr()

    # Relay reservation arrives -> Mix adopts the circuit relay.
    relayAddrs = @[circuitAddr]
    await mixSw.peerInfo.update()
    check mixEndpoints(mixSw.peerInfo.addrs) == @[$circuitAddr]
    check $mixProto.localMixPubInfo.tryGet().multiAddr == $circuitAddr

    # Firewall opens and AutoNAT confirms mappedAddr -> relay drops, Mix adopts mappedAddr.
    verifier.confirmed.incl(mappedAddr)
    mixSw.addressManager.verifier = verifier
    check eventually(mappedAddr in mixSw.addressManager.confirmedAddrs())
    check eventually(mixEndpoints(mixSw.peerInfo.addrs) == @[$mappedAddr])
    check $mixProto.localMixPubInfo.tryGet().multiAddr == $mappedAddr

  test "production AutonatV2Service reachabilityObservers wiring triggers verification on idle loop":
    let listenPort = getTcpPort(sw.peerInfo.listenAddrs[0]).get()
    let extPort =
      if listenPort == Port(49152):
        Port(49153)
      else:
        Port(49152)
    let mappedAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/" & $extPort).expect("valid")
    let verifier = MockVerifier(confirmed: [mappedAddr].toHashSet)
    let mapper = MockMapNatPortMapper(
      live: true,
      tcpResult: mappingOk(
        cint(1),
        extPort.uint16,
        externalHost = "1.2.3.4",
        protocol = MappingProtocol.UPnP,
      ),
    )
    defer:
      mapper.stop()

    let autonatService = autonatv2ServiceModule.AutonatV2Service.new(
      sw.rng,
      config = autonatv2ServiceModule.AutonatV2ServiceConfig.new(
        scheduleInterval = Opt.some(1.hours), enableDialableCandidates = true
      ),
    )
    discard autonatService.reachabilityObservers.add(
      proc(
          networkReachability: NetworkReachability,
          confidence: Opt[float],
          addrs: Opt[MultiAddress],
      ) {.async: (raises: [CancelledError]).} =
        await mapper.handleNatStatus(networkReachability, addrs, disc, sw, autoRelay)
    )
    await autonatService.start(sw)
    defer:
      await autonatService.stop(sw)

    sw.addPublicObservation("1.2.3.4")
    # Swap in MockVerifier after start() while keeping AutonatV2Service's
    # reachabilityObservers wiring intact.
    sw.addressManager.verifier = verifier

    # A single sleep (no polling wake-ups) proves the bounded sleepAsync timer
    # fires on an otherwise idle chronos event loop.
    await sleepAsync(250.milliseconds)

    check sw.addressManager.reachability() == NetworkReachability.Reachable
    check mappedAddr in sw.addressManager.confirmedAddrs()
    check mappedAddr in sw.peerInfo.addrs
    check not autoRelay.isRunning
    check disc.isServerMode()

  test "stop cancels a pending verification trigger":
    let mappedAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/49152").expect("valid")
    let verifier = MockVerifier()
    let mapper = MockMapNatPortMapper(
      live: true, tcpResult: mappingOk(cint(1), 49152, externalHost = "1.2.3.4")
    )

    sw.addressManager.verifyInterval = 1.hours
    sw.addressManager.verifier = verifier
    # Wait for initial empty verification pass to finish so verifier is idle.
    await sleepAsync(20.milliseconds)
    verifier.probed.setLen(0)

    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )
    # Stop immediately before VerifyTriggerDelay (50ms) elapses.
    mapper.stop()

    await sleepAsync(150.milliseconds)
    check mappedAddr notin verifier.probed
    check sw.findCandidate(mappedAddr).isNone

  test "production AutonatV2Service with Mix keeps confirmed remapped port instead of unverified Autonat listen-port guess":
    let circuitAddr = MultiAddress
      .init(
        "/ip4/5.6.7.8/tcp/4002/p2p/16Uiu2HAmQu456Ae52JqPuqog6wCex47LLvNY8oHMBC4GRRtaStHs/p2p-circuit"
      )
      .expect("valid")

    var nodeInfo = MixNodeInfo.generateRandom(0, Rng.instance().libp2pRng)
    nodeInfo.multiAddr = mixUnsetMultiAddr()
    let
      mixPeerId = nodeInfo.peerId
      mixKey = PrivateKey(scheme: Secp256k1, skkey: nodeInfo.libp2pPrivKey)
      mixSw = SwitchBuilder
        .new()
        .withRng(Rng.instance().libp2pRng)
        .withPrivateKey(mixKey)
        .withAddresses(@[MultiAddress.init("/ip4/127.0.0.1/tcp/0").expect("valid")])
        .withAddressManager(AddressManagerConfig(minCount: 1))
        .withAddressPolicy(dialableMixAddressPolicy)
        .withTcpTransport({ServerFlags.ReuseAddr})
        .withNoise()
        .withYamux()
        .build()

    await mixSw.start()
    defer:
      await mixSw.stop()

    let
      listenPort = getTcpPort(mixSw.peerInfo.listenAddrs[0]).get()
      extPort =
        if listenPort == Port(49152):
          Port(49153)
        else:
          Port(49152)
      mappedAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/" & $extPort).expect("valid")
      autonatGuessAddr =
        MultiAddress.init("/ip4/1.2.3.4/tcp/" & $listenPort).expect("valid")
      mixDisc = Discovery.new(mixSw, isServer = false)
      mixProto = MixProtocol.new(nodeInfo, mixSw)
      mixRelay = AutoRelayService.new(
        1, relayClientModule.RelayClient.new(), nil, Rng.instance().libp2pRng
      )
    defer:
      if mixRelay.isRunning:
        await mixRelay.stop(mixSw)

    mixDisc.mixProto = mixProto
    mixSw.peerInfo.addressMappers.add(
      mixProto.addressMapper(mixSw.peerInfo.addressPolicy, mixSw.addressManager)
    )
    mixSw.peerInfo.addObserver(mixDisc.mixAddressObserver())

    var relayAddrs: seq[MultiAddress] = @[circuitAddr]
    let relayMapper: AddressMapper = proc(
        listenAddrs: seq[MultiAddress]
    ): Future[seq[MultiAddress]] {.async: (raises: [CancelledError]).} =
      listenAddrs & relayAddrs
    mixSw.addressManager.addMapper(relayMapper, AddrSource.Circuit)

    let verifier = MockVerifier(confirmed: [mappedAddr].toHashSet)
    let mapper = MockMapNatPortMapper(
      live: true,
      tcpResult: mappingOk(
        cint(1),
        extPort.uint16,
        externalHost = "1.2.3.4",
        protocol = MappingProtocol.UPnP,
      ),
    )
    defer:
      mapper.stop()

    # Production AutonatV2Service config: enableAddressMapper defaults to true.
    let autonatService = autonatv2ServiceModule.AutonatV2Service.new(
      mixSw.rng,
      config = autonatv2ServiceModule.AutonatV2ServiceConfig.new(
        scheduleInterval = Opt.some(1.hours), enableDialableCandidates = true
      ),
    )
    discard autonatService.reachabilityObservers.add(
      proc(
          networkReachability: NetworkReachability,
          confidence: Opt[float],
          addrs: Opt[MultiAddress],
      ) {.async: (raises: [CancelledError]).} =
        await mapper.handleNatStatus(
          networkReachability, addrs, mixDisc, mixSw, mixRelay
        )
    )
    await autonatService.start(mixSw)
    defer:
      await autonatService.stop(mixSw)

    proc mixEndpoints(addrs: seq[MultiAddress]): seq[string] =
      for address in addrs:
        if address.isMTAddress():
          let info = MixPubInfo.fromMixAddress(address, Opt.some(mixPeerId)).expect(
              "a MixTransport address of this node"
            )
          result.add($info.multiAddr)

    # Relay is adopted initially while the node is not yet directly reachable.
    check mixEndpoints(mixSw.peerInfo.addrs) == @[$circuitAddr]
    check $mixProto.localMixPubInfo.tryGet().multiAddr == $circuitAddr

    mixSw.addPublicObservation("1.2.3.4")
    mixSw.addressManager.verifier = verifier

    check eventually(
      mixSw.addressManager.reachability() == NetworkReachability.Reachable
    )
    check eventually(mappedAddr in mixSw.addressManager.confirmedAddrs())
    check eventually(circuitAddr notin mixSw.peerInfo.addrs)

    # AutonatV2Service's own addressMapper adds <publicIP>:<listenPort> as
    # {Autonat}, Unverified ahead of the confirmed {Upnp} mappedAddr.
    let autonatCandidate = mixSw.findCandidate(autonatGuessAddr)
    check autonatCandidate.isSome
    check AddrSource.Autonat in autonatCandidate.get.sources
    check autonatCandidate.get.state == AddrState.Unverified

    # Mix must adopt the confirmed remapped port, never the unverified Autonat guess.
    check mixEndpoints(mixSw.peerInfo.addrs) == @[$mappedAddr]
    check $mixProto.localMixPubInfo.tryGet().multiAddr == $mappedAddr

  test "fresh public router externalHost confirms despite stale differing observations":
    let listenPort = getTcpPort(sw.peerInfo.listenAddrs[0]).get()
    let extPort =
      if listenPort == Port(49152):
        Port(49153)
      else:
        Port(49152)
    let routerAddr = MultiAddress.init("/ip4/5.6.7.8/tcp/" & $extPort).expect("valid")
    let staleObservedAddr =
      MultiAddress.init("/ip4/1.2.3.4/tcp/" & $extPort).expect("valid")
    let verifier = MockVerifier(confirmed: [routerAddr].toHashSet)
    let mapper = MockMapNatPortMapper(
      live: true,
      tcpResult: mappingOk(
        cint(1),
        extPort.uint16,
        externalHost = "5.6.7.8",
        protocol = MappingProtocol.UPnP,
      ),
    )
    defer:
      mapper.stop()

    sw.addressManager.deriveIdentifyCandidates = true
    sw.addressManager.verifyInterval = 1.hours
    # Stale observations remain in AddressManager's ring buffer after an ISP IP change.
    sw.addPublicObservation("1.2.3.4")
    sw.addPublicObservation("1.2.3.4")

    sw.addressManager.onReachabilityChange = proc(
        reachability: NetworkReachability
    ) {.async: (raises: [CancelledError]).} =
      await mapper.handleNatStatus(
        reachability, Opt.none(MultiAddress), disc, sw, autoRelay
      )

    sw.addressManager.verifier = verifier

    check eventually(sw.addressManager.reachability() == NetworkReachability.Reachable)
    check eventually(not autoRelay.isRunning)
    check eventually(disc.isServerMode())
    check routerAddr in verifier.probed
    check routerAddr in sw.addressManager.confirmedAddrs()
    check routerAddr in sw.peerInfo.addrs
    check staleObservedAddr notin sw.peerInfo.addrs
    let routerCandidate = sw.findCandidate(routerAddr)
    check routerCandidate.isSome
    check routerCandidate.get.sources == {AddrSource.Upnp}

  test "differing observed IP that never verifies does not suppress a valid router-reported address":
    let extPort = Port(49152)
    let routerAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/49152").expect("valid")
    let observedAddr = MultiAddress.init("/ip4/5.6.7.8/tcp/49152").expect("valid")
    let verifier = MockVerifier(confirmed: [routerAddr].toHashSet)
    let mapper = MockMapNatPortMapper(
      live: true,
      tcpResult: mappingOk(
        cint(1),
        extPort.uint16,
        externalHost = "1.2.3.4",
        protocol = MappingProtocol.UPnP,
      ),
    )
    defer:
      mapper.stop()

    sw.addressManager.deriveIdentifyCandidates = true
    sw.addressManager.verifyInterval = 1.hours
    # Single peer reports a differing IP (e.g. split-tunnel VPN or low-quorum minCount=1).
    sw.addPublicObservation("5.6.7.8")

    sw.addressManager.onReachabilityChange = proc(
        reachability: NetworkReachability
    ) {.async: (raises: [CancelledError]).} =
      await mapper.handleNatStatus(
        reachability, Opt.none(MultiAddress), disc, sw, autoRelay
      )

    sw.addressManager.verifier = verifier

    check eventually(sw.addressManager.reachability() == NetworkReachability.Reachable)
    check eventually(not autoRelay.isRunning)
    check eventually(disc.isServerMode())
    check routerAddr in verifier.probed
    check observedAddr in verifier.probed
    check routerAddr in sw.addressManager.confirmedAddrs()
    check observedAddr notin sw.addressManager.confirmedAddrs()
    check routerAddr in sw.peerInfo.addrs
    check observedAddr notin sw.peerInfo.addrs

  test "stop removes both sole-source router and observed candidates while preserving shared candidates":
    let routerAddr = MultiAddress.init("/ip4/1.2.3.4/tcp/49152").expect("valid")
    let observedAddr = MultiAddress.init("/ip4/5.6.7.8/tcp/49152").expect("valid")
    let mapper = MockMapNatPortMapper(
      live: true, tcpResult: mappingOk(cint(1), 49152, externalHost = "1.2.3.4")
    )

    sw.addPublicObservation("5.6.7.8")
    await mapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )

    check sw.findCandidate(routerAddr).isSome
    check sw.findCandidate(routerAddr).get.sources == {AddrSource.Upnp}
    check sw.findCandidate(observedAddr).isSome
    check sw.findCandidate(observedAddr).get.sources == {AddrSource.Identify}

    mapper.stop()

    check AddrSource.Upnp notin sw.addressManager.mapperSources()
    check AddrSource.Identify notin sw.addressManager.mapperSources()
    check sw.findCandidate(routerAddr).isNone
    check sw.findCandidate(observedAddr).isNone

    # If another source also owns one of the candidates, stop must leave it intact.
    let sharedMapper = MockMapNatPortMapper(
      live: true, tcpResult: mappingOk(cint(2), 49152, externalHost = "1.2.3.4")
    )
    discard sw.addressManager.add(routerAddr, AddrSource.ExplicitIp)
    await sharedMapper.handleNatStatus(
      NotReachable, Opt.none(MultiAddress), disc, sw, autoRelay
    )
    check sw.findCandidate(routerAddr).get.sources ==
      {AddrSource.ExplicitIp, AddrSource.Upnp}
    check sw.findCandidate(observedAddr).get.sources == {AddrSource.Identify}

    sharedMapper.stop()

    check sw.findCandidate(routerAddr).isSome
    check sw.findCandidate(observedAddr).isNone
