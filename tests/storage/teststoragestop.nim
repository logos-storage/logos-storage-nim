import std/os

import pkg/chronos
import pkg/confutils
import pkg/questionable/results

import ../asynctest
import ./helpers
import ./examples
import ../../storage/conf
import ../../storage/storage
import ../../storage/utils/spr

suite "StorageServer - stop":
  let dataDir = getTempDir() / "StorageServerStopTest"

  setup:
    createDir(dataDir / "repo")

  teardown:
    removeDir(dataDir)

  test "a stopped node closes its listen port while a DHT dial is pending":
    # This peer accepts the TCP connection and never answers, so a dial to it
    # lasts the whole dialer timeout.
    var held: seq[StreamTransport]
    let dialed = newAsyncEvent()

    # Hold the connection and do nothing else, no answer.
    proc holdConnection(
        server: StreamServer, transp: StreamTransport
    ) {.async: (raises: []).} =
      held.add(transp)
      dialed.fire()

    # Use StreamServer instead of SwitchBuilder in order to simulate
    # a peer that does not reply.
    # In a StandardSwitch, the peer replies automatically.
    let silentPeer =
      createStreamServer(initTAddress("127.0.0.1:0"), holdConnection, {ReuseAddr})
    silentPeer.start()

    # Construct the PeerInfo and then use the silent peer address.
    let bootstrap = PeerInfo.new(PrivateKey.example)
    bootstrap.addrs = @[
      MultiAddress.init("/ip4/127.0.0.1/tcp/" & $silentPeer.localAddress.port).tryGet()
    ]

    # Finally get the signed record using `toSpr`.
    let spr = bootstrap.toSpr().tryGet()

    # We use extip here because our policy filters the private addresses.
    # Kad runs refreshTable during the start:
    # https://github.com/vacp2p/nim-libp2p/blob/ab8e5e613b2d6c70287a8333e891c8529ed90740/libp2p/protocols/kademlia.nim#L228-L265
    let
      port = await nextFreePort(40700)
      config = StorageConf.load(
        cmdLine = @[
          "--data-dir=" & dataDir,
          "--nat=extip:127.0.0.1",
          "--bootstrap-node=" & spr,
          "--listen-ip=127.0.0.1",
          "--listen-port=" & $port,
        ],
        quitOnFailure = false,
      )
      server = StorageServer.new(config, PrivateKey.example)

    await server.start()

    # Wait until the node dials the silent peer.
    let dialedInTime = await dialed.wait().withTimeout(10.seconds)

    # Stop the node right after it dials the silent peer.
    await server.stop()
    await server.close()

    # We try a new connection on the listen port.
    # The port is expected to be closed, so TransportOsError is
    # expected to be raised.
    # Otherwise, the listener is still open: the switch stop still waits for
    # the dial to the silent peer.
    var listening = true
    try:
      let transp = await connect(initTAddress("127.0.0.1", port))
      await transp.closeWait()
    except TransportOsError:
      listening = false

    # Cleanup
    for transp in held:
      await transp.closeWait()
    silentPeer.stop()
    await silentPeer.closeWait()

    # The silent peer is expected to be dialed.
    check dialedInTime

    # The port should not be listening anymore.
    check not listening
