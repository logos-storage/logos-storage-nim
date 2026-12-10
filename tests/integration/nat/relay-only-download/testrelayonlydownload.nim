## NAT relay-only download scenario (both peers NATed, no hole punch). See README.md.

import std/[json, os, sequtils, strutils, times]
import pkg/chronos
import pkg/questionable/results

import ../../../asynctest
import ../../../checktest
import ../../../examples
import ../../storageclient
import ../composehelper

proc announcesCircuitAddr(info: JsonNode): bool =
  info{"addrs"}.getElems.anyIt("p2p-circuit" in it.getStr)

asyncchecksuite "NAT relay-only download":
  let
    composeFile = currentSourcePath.parentDir / "compose.yml"
    nodeApiUrl = "http://127.0.0.1:18103/api/storage/v1"
    peerApiUrl = "http://127.0.0.1:18104/api/storage/v1"
    suiteName = "NAT relay-only download"
    testName = "a file larger than the default relay limit downloads through the relay"
    services = ["router1", "router2", "bootstrap", "node", "peer"]
    startTime = now().format("yyyy-MM-dd'_'HH:mm:ss")
  var
    nodeClient: StorageClient
    peerClient: StorageClient

  setup:
    compose(composeFile, "up -d")
    nodeClient = StorageClient.new(nodeApiUrl)
    peerClient = StorageClient.new(peerApiUrl)

  teardown:
    await nodeClient.close()
    await peerClient.close()
    saveContainerLogs(composeFile, suiteName, testName, startTime, services)
    compose(composeFile, "down -v")

  test testName:
    check eventuallyInfo(
      nodeClient,
      info{"nat"}{"reachability"}.getStr == "NotReachable" and
        info.announcesCircuitAddr(),
    )
    check eventuallyInfo(
      peerClient,
      info{"nat"}{"reachability"}.getStr == "NotReachable" and
        info.announcesCircuitAddr(),
    )

    # 1 MiB, well above the 128 KiB default relay data limit
    let
      content = exampleString(1024 * 1024)
      cid = (await nodeClient.upload(content)).get
      res = await peerClient.download(cid).wait(chronos.minutes(3))

    check res.isOk
    check res.get == content

    let nodeId = (await nodeClient.info()).get{"id"}.getStr
    let connections = (await peerClient.info()).get{"connections"}.getElems
    check connections.anyIt(it{"peerId"}.getStr == nodeId)
    check not connections.anyIt(it{"peerId"}.getStr == nodeId and it{"direct"}.getBool)
