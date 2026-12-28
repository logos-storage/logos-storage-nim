## NAT detection unit tests: real AutoNAT v2 detecting
## through the NAT simulation, feeding storage's handleNatStatus, which drives
## the relay and client mode.
##
## The MockNatPortMapper simulates a failing port mapping. This is not the aspect
## of the NAT detection that is being tested: we want to test the NAT detection
## logic itself, not the port mapping logic.

import std/options
import pkg/chronos
import pkg/libp2p except setup
import pkg/libp2p/protocols/connectivity/autonatv2/service
import pkg/libp2p/protocols/connectivity/autonatv2/client except setup
import pkg/libp2p/protocols/connectivity/autonatv2/types as autonatv2Types
import pkg/libp2p/protocols/connectivity/autonatv2/server as autonatv2Server
import pkg/libp2p/protocols/connectivity/relay/client as relayClientModule
import pkg/libp2p/services/autorelayservice
import pkg/libp2p/address_manager

import ./helpers
import ./natsimulation
import ../asynctest
import ../../storage/utils/mixidentity
import ../../storage/utils/natutils
import ../../storage/nat
import ../../storage/discovery
import ../../storage/rng

const
  flags = {ServerFlags.ReuseAddr}
  listenAddr = "/ip4/127.0.0.1/tcp/0"
  # ms — AutoNAT probe + confidence + reaction
  detectTimeout = 20000
  mockMappedTcpPort = Port(40000)

type MockNatPortMapper = ref object of NatPortMapper

method mapNatPorts*(
    m: MockNatPortMapper
): Future[Option[(Port, MappingProtocol)]] {.async: (raises: [CancelledError]), gcsafe.} =
  none((Port, MappingProtocol))

# Simulates a successful PCP mapping
type MockMappingNatPortMapper = ref object of NatPortMapper

method mapNatPorts*(
    m: MockMappingNatPortMapper
): Future[Option[(Port, MappingProtocol)]] {.async: (raises: [CancelledError]), gcsafe.} =
  m.portMapping = some(
    PortMapping(
      activeMappingProtocol: MappingProtocol.PCP, activeTcpPort: mockMappedTcpPort
    )
  )
  some((mockMappedTcpPort, MappingProtocol.PCP))

# Captures the candidate addresses the service sends and answers Reachable by
# default, so the service flips to reachable and runs its address mapper — without dialing.
type MockAutonatV2Client = ref object of AutonatV2Client
  reqAddrs: seq[MultiAddress]
  reachability: NetworkReachability = Reachable

method sendDialRequest*(
    self: MockAutonatV2Client, pid: PeerId, testAddrs: seq[MultiAddress]
): Future[AutonatV2Response] {.
    async: (raises: [AutonatV2Error, CancelledError, DialFailedError, LPStreamError])
.} =
  self.reqAddrs.add(testAddrs)
  AutonatV2Response(reachability: self.reachability)

proc serverSwitch(): Switch =
  SwitchBuilder
    .new()
    .withRng(Rng.instance().libp2pRng)
    .withPrivateKey(PrivateKey.random(Rng.instance().libp2pRng).get())
    .withAddresses(@[MultiAddress.init(listenAddr).get()])
    .withTcpTransport(flags)
    .withNoise()
    .withYamux()
    .withAutonatV2Server(
      autonatv2Server.AutonatV2Config.new(allowPrivateAddresses = true)
    )
    .build()

asyncchecksuite "NAT detection - simulated NAT":
  var
    natNode: Switch
    autonat: AutonatV2Service
    relay: AutoRelayService
    disc: Discovery
    server: Switch

  proc setupTopology(router: NatRouter) {.async.} =
    let relayClient = relayClientModule.RelayClient.new()
    natNode = SwitchBuilder
      .new()
      .withRng(Rng.instance().libp2pRng)
      .withPrivateKey(PrivateKey.random(Rng.instance().libp2pRng).get())
      .withAddresses(@[MultiAddress.init(listenAddr).get()])
      .withNatTransport(router, flags)
      .withNoise()
      .withYamux()
      .withCircuitRelay(relayClient)
      .build()

    relay = AutoRelayService.new(1, relayClient, nil, Rng.instance().libp2pRng)
    # nodes start in client mode until Reachable
    disc = Discovery.new(natNode, isServer = false)

    # Setup real AutoNAT v2 client using nat simulation
    let autonatClient = AutonatV2Client.new(natNode.rng)
    client.setup(autonatClient, natNode)
    natNode.mount(autonatClient)

    # Setup AutoNAT v2 service with frequent reachability checks.
    let config = AutonatV2ServiceConfig.new(scheduleInterval = Opt.some(1.seconds))
    autonat = AutonatV2Service.new(natNode.rng, autonatClient, config)

    discard autonat.reachabilityObservers.add(
      proc(
          reachability: NetworkReachability,
          confidence: Opt[float],
          addrs: Opt[MultiAddress],
      ) {.async: (raises: [CancelledError]).} =
        # One call to our handleNatStatus handler
        await MockNatPortMapper().handleNatStatus(
          reachability, addrs, disc, natNode, relay
        )
    )

    # Create and start one AutoNAT server.
    server = serverSwitch()
    await server.start()

    # Start AutoNAT before connecting so the identified peer triggers verification.
    await natNode.start()
    await autonat.start(natNode)
    await natNode.connect(server.peerInfo.peerId, server.peerInfo.addrs)

  teardown:
    await autonat.stop(natNode)

    if relay.isRunning:
      await relay.stop(natNode)

    await natNode.stop()
    await server.stop()

  test "node behind EIF nat ends up reachable: no relay, not in client mode":
    await setupTopology(NatRouter.new(EndpointIndependent))
    check eventually(
      not relay.isRunning and disc.isServerMode(), timeout = detectTimeout
    )

  test "node behind APDF nat ends up not reachable: relay running, client mode":
    await setupTopology(NatRouter.new(AddressAndPortDependent))
    check eventually(
      relay.isRunning and not disc.isServerMode(), timeout = detectTimeout
    )

  test "node behind double NAT ends up not reachable: relay running, client mode":
    await setupTopology(NatRouter.new(DoubleNat))
    check eventually(
      relay.isRunning and not disc.isServerMode(), timeout = detectTimeout
    )

  test "node recovers (relay stops) when nat switches from APDF to EIF":
    let router = NatRouter.new(AddressAndPortDependent)
    await setupTopology(router)
    check eventually(
      relay.isRunning and not disc.isServerMode(), timeout = detectTimeout
    )

    router.setFiltering(EndpointIndependent)
    check eventually(
      not relay.isRunning and disc.isServerMode(), timeout = detectTimeout
    )

  test "node degrades (relay starts) when nat switches from EIF to APDF":
    let router = NatRouter.new(EndpointIndependent)
    await setupTopology(router)
    check eventually(
      not relay.isRunning and disc.isServerMode(), timeout = detectTimeout
    )

    router.setFiltering(AddressAndPortDependent)
    check eventually(
      relay.isRunning and not disc.isServerMode(), timeout = detectTimeout
    )

asyncchecksuite "NAT detection - dial request candidates":
  # This detects is useful to detect behaviour changes in libp2p
  # that may break our autonat dial request candidate handling.
  #
  # By default, Autonat V2 dials the addresses passed to peerInfo.addrs and
  # uses the first attempt to dial as the primary candidate.
  #
  # With enableDialableCandidates, Autonat V2 also dials the guessDialableAddress
  # as first candidate and use the most observed address as the fallback.
  var sw: Switch

  setup:
    sw = newStandardSwitch()
    await sw.start()

  teardown:
    await sw.stop()

  test "autonat handles the observed dialable address":
    let mockClient = MockAutonatV2Client()
    let autonat = AutonatV2Service.new(
      Rng.instance().libp2pRng,
      mockClient,
      AutonatV2ServiceConfig.new(
        scheduleInterval = Opt.some(50.milliseconds), enableDialableCandidates = true
      ),
    )
    await autonat.start(sw) # registers the address mapper on peerInfo
    defer:
      await noCancel autonat.stop(sw)

    # observations before the manager trusts an addr in libp2p; the observed
    # port (4001) differs from our listen port on purpose (see dialable below)
    let quorum = 3
    let observed = MultiAddress.init("/ip4/8.8.8.8/tcp/4001").expect("valid")
    for _ in 0 ..< quorum:
      let observer = PeerId.random(Rng.instance().libp2pRng).expect("valid")
      discard sw.addressManager.addObservation(observer, observed)

    let sw2 = newStandardSwitch()
    sw2.mount(autonatv2Server.AutonatV2.new(sw2))
    await sw2.start()
    defer:
      await noCancel sw2.stop()
    await sw.connect(sw2.peerInfo.peerId, sw2.peerInfo.addrs)

    # The dialable candidate keeps our real listen port and swaps in the
    # observed IP. It must be reached via AutoNAT and peerInfo, so it can only
    # come from guessDialableAddr.
    let tcpPart = sw.peerInfo.listenAddrs[0][1].expect("valid")
    let dialable =
      concat(MultiAddress.init("/ip4/8.8.8.8").expect("valid"), tcpPart).expect("valid")

    # Phase 1: it is submitted as a dial candidate, not 127.0.0.1 from
    # newStandardSwitch.
    check eventually(dialable in mockClient.reqAddrs)

    # Phase 2: the address mapper promotes it into peerInfo.
    check eventually(dialable in sw.peerInfo.addrs)

  test "a manual recheck finds the node reachable after the node was detected not reachable":
    let mockClient = MockAutonatV2Client(reachability: NotReachable)
    let autonatService = AutonatV2Service.new(
      Rng.instance().libp2pRng,
      mockClient,
      # Long enough that only the new peer and the recheck start a verification.
      AutonatV2ServiceConfig.new(
        scheduleInterval = Opt.some(1.hours), enableDialableCandidates = true
      ),
    )

    # Apply our policy to filter private addresses.
    sw.peerInfo.addressPolicy = dialableMixAddressPolicy

    await autonatService.start(sw)

    defer:
      await noCancel autonatService.stop(sw)

    # The node is seen by other peers with ip:port 8.8.8.8:4001.
    let observed = MultiAddress.init("/ip4/8.8.8.8/tcp/4001").expect("valid")
    for _ in 0 ..< 3:
      let observer = PeerId.random(Rng.instance().libp2pRng).expect("valid")
      discard sw.addressManager.addObservation(observer, observed)

    let autonatServer = newStandardSwitch()
    autonatServer.mount(autonatv2Server.AutonatV2.new(autonatServer))
    await autonatServer.start()

    defer:
      await noCancel autonatServer.stop()

    # Connect the node to the AutoNAT server to trigger the first verification.
    # The AutoNAT client subscribes to the Identified event to detect new peers
    # and trigger the detection when the status is Unknown.
    await sw.connect(autonatServer.peerInfo.peerId, autonatServer.peerInfo.addrs)

    check eventually(autonatService.networkReachability == NotReachable)

    mockClient.reachability = Reachable

    recheckReachability(sw)

    check eventually(autonatService.networkReachability == Reachable)
