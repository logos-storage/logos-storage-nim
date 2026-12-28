## NAT port-opened scenario. See README.md.

import std/[json, os, sequtils, strutils, times]
import pkg/chronos
import pkg/questionable/results

import ../../../asynctest
import ../../../checktest
import ../../storageclient
import ../composehelper

proc announcesCircuitAddr(info: JsonNode): bool =
  info{"addrs"}.getElems.anyIt("p2p-circuit" in it.getStr)

asyncchecksuite "NAT port opened":
  let
    composeFile = currentSourcePath.parentDir / "compose.yml"
    nodeApiUrl = "http://127.0.0.1:18110/api/storage/v1"
    suiteName = "NAT port opened"
    testName = "node becomes Reachable after the port is opened and a recheck"
    services = ["router", "bootstrap", "node"]
    startTime = now().format("yyyy-MM-dd'_'HH:mm:ss")
  var client: StorageClient

  setup:
    compose(composeFile, "up -d")
    client = StorageClient.new(nodeApiUrl)

  teardown:
    await client.close()
    saveContainerLogs(composeFile, suiteName, testName, startTime, services)
    compose(composeFile, "down -v")

  test testName:
    # Wait for the announcements, after the relay reservation is created.
    check eventuallyInfo(client, info.announcesCircuitAddr())

    # Ensure node is behind NAT and not reachable.
    check (await client.info()).get{"nat"}{"reachability"}.getStr == "NotReachable"

    # Simulate a successful port forwarding.
    compose(composeFile, "exec -T router bash /scripts/open-port.sh")

    let response = await client.recheckReachability()

    # Ensure node is reachable.
    check response.status == 200
    check eventuallyInfo(client, info{"nat"}{"reachability"}.getStr == "Reachable")
