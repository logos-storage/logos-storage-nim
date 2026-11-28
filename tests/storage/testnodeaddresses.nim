import std/os
import std/sequtils
import std/strutils

import pkg/libp2p_mix
import pkg/libp2p_mix_transport/address/parse
import pkg/libp2p/crypto/crypto
import ../../storage/rng as storage_rng
import pkg/chronos
import pkg/confutils
import pkg/questionable/results

import ../asynctest
import ./helpers
import ./examples
import ../../storage/conf
import ../../storage/discovery
import ../../storage/node
import ../../storage/storage
import ../../storage/utils/mixidentity
import ../../storage/utils/spr

suite "StorageServer - extip":
  let dataDir = getTempDir() / "StorageServerTest"

  setup:
    createDir(dataDir / "repo")

  teardown:
    removeDir(dataDir)

  test "an extip node only announces its extip address during the startup":
    let
      port = await nextFreePort(40500)
      config = StorageConf.load(
        cmdLine =
          @["--data-dir=" & dataDir, "--nat=extip:7.7.7.2", "--listen-port=" & $port],
        quitOnFailure = false,
      )
      server = StorageServer.new(config, PrivateKey.example)

    var announced: seq[seq[string]]
    server.node.switch.peerInfo.addObserver(
      proc(p: PeerInfo) {.gcsafe, raises: [].} =
        announced.add(p.addrs.mapIt($it))
    )

    await server.start()
    await server.stop()
    await server.close()

    check announced.deduplicate() == @[@["/ip4/7.7.7.2/tcp/" & $port]]

  test "a startup observer sees the signed extip Mix address already in the live identity":
    let
      port = await nextFreePort(40500)
      config = StorageConf.load(
        cmdLine = @[
          "--data-dir=" & dataDir,
          "--nat=extip:7.7.7.2",
          "--listen-port=" & $port,
          "--mix-enabled=true",
        ],
        quitOnFailure = false,
      )
      key = PrivateKey.random(Secp256k1, storage_rng.Rng.instance().libp2pRng).tryGet()
      server = StorageServer.new(config, key)

    var published: seq[MultiAddress]
    server.node.switch.peerInfo.addObserver(
      proc(p: PeerInfo) {.gcsafe, raises: [].} =
        for entry in p.signedPeerRecord.data.addresses:
          if entry.address.isMTAddress():
            let live =
              server.node.discovery.mixProto.localMixPubInfo.expect("Mix identity")
            doAssert entry.address == live.toMixAddress().expect("live Mix address")
            published.add(live.multiAddr)
    )

    await server.start()
    await server.stop()
    await server.close()
    check published.mapIt($it).deduplicate() == @["/ip4/7.7.7.2/tcp/" & $port]

  test "an extip Mix node never publishes its extip address without the Mix address":
    let
      config = StorageConf.load(
        cmdLine = @[
          "--data-dir=" & dataDir, "--nat=extip:7.7.7.2", "--listen-port=0",
          "--mix-enabled=true",
        ],
        quitOnFailure = false,
      )
      key = PrivateKey.random(Secp256k1, storage_rng.Rng.instance().libp2pRng).tryGet()
      server = StorageServer.new(config, key)

    # The OS picks the port, so the extip address is known only after the start.
    var withMix, withoutMix: int
    server.node.switch.peerInfo.addObserver(
      proc(p: PeerInfo) {.gcsafe, raises: [].} =
        let addrs = p.signedPeerRecord.data.addresses.mapIt(it.address)
        if addrs.anyIt(it.isMTAddress()):
          inc withMix
        elif addrs.anyIt(($it).startsWith("/ip4/7.7.7.2/")):
          inc withoutMix
    )

    await server.start()
    await server.stop()
    await server.close()
    check withMix > 0
    check withoutMix == 0

suite "StorageServer - Mix address on stop":
  let dataDir = getTempDir() / "StorageServerTest"

  setup:
    createDir(dataDir / "repo")

  teardown:
    removeDir(dataDir)

  test "the services stopped with the node do not publish the Mix address again":
    # `--nat=auto` requires a bootstrap node. Nothing listens at this one.
    let bootstrap = newStandardSwitch().peerInfo
    bootstrap.addrs = @[
      MultiAddress.init("/ip4/127.0.0.1/tcp/" & $(await nextFreePort(40600))).tryGet()
    ]

    let
      port = await nextFreePort(40500)
      config = StorageConf.load(
        cmdLine = @[
          "--data-dir=" & dataDir,
          "--nat=auto",
          "--bootstrap-node=" & bootstrap.toSpr().tryGet(),
          "--listen-ip=127.0.0.1",
          "--listen-port=" & $port,
          "--mix-enabled=true",
        ],
        quitOnFailure = false,
      )
      key = PrivateKey.random(Secp256k1, storage_rng.Rng.instance().libp2pRng).tryGet()
      server = StorageServer.new(config, key)
      peerInfo = server.node.switch.peerInfo

    # Let the loopback listen address carry Mix, as a public address does on a
    # real node.
    peerInfo.addressPolicy = defaultAddressPolicy

    await server.start()
    check peerInfo.addrs.anyIt(it.isMTAddress())

    # AutoNAT updates the peer record while the node stops.
    await server.stop()
    check not peerInfo.addrs.anyIt(it.isMTAddress())
    check server.node.discovery.mixProto.localMixPubInfo.tryGet().multiAddr ==
      mixUnsetMultiAddr()
    await server.close()

suite "StorageServer - Kad address policy":
  let
    dataDir = getTempDir() / "StorageServerTest"
    publicAddr = MultiAddress.init("/ip4/204.168.234.45/tcp/8070").expect("valid")
    privateAddr = MultiAddress.init("/ip4/10.1.0.85/tcp/8070").expect("valid")

  setup:
    createDir(dataDir / "repo")

  teardown:
    removeDir(dataDir)

  test "on a public network, the DHT only keeps the public address of a peer":
    let peer = newStandardSwitch().peerInfo
    peer.addrs = @[publicAddr, privateAddr]

    let
      config = StorageConf.load(
        cmdLine =
          @["--data-dir=" & dataDir, "--bootstrap-node=" & peer.toSpr().tryGet()],
        quitOnFailure = false,
      )
      server = StorageServer.new(config, PrivateKey.example)
      dhtAddrs = server.node.discovery.routingTable().peers[0].record.addresses.mapIt(
        $it.address
      )

    await server.close()

    check dhtAddrs == @[$publicAddr]
