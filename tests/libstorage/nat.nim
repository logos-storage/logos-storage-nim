import std/json
import std/monotimes
import std/os
import std/strutils

import pkg/chronos
import pkg/libp2p except setup
import pkg/results

import ../asynctest
import ../checktest
import ../storage/helpers/switchutils
import ../../library/node_factory
import ../../library/storage_api/nat_api
import ../../storage/utils/spr

from ../../storage/storage import StorageServer, close

asyncchecksuite "Libstorage - reachability recheck":
  var
    dataDir: string
    node: StorageServer

  setup:
    dataDir = getTempDir() / "libstorage-nat" / $getMonoTime()
    createDir(dataDir)

  teardown:
    if not node.isNil:
      await node.close()

      node = nil

    removeDir(dataDir)

  test "recheck succeeds with an AutoNAT client":
    let bootstrap = newStandardSwitch().peerInfo
    bootstrap.addrs = @[MultiAddress.init("/ip4/127.0.0.1/tcp/40600").tryGet()]

    let conf =
      %*{
        "data-dir": dataDir / "repo",
        "nat": "auto",
        "bootstrap-node": [bootstrap.toSpr().tryGet()],
      }

    node = (await createStorage($conf)).tryGet()

    let res = await storage_recheck_reachability(node)

    # We just check the api returns success here, not there actual
    # result that requires machinery.
    check res.isOk

  test "recheck fails without an AutoNAT client":
    let conf = %*{"data-dir": dataDir / "repo", "nat": "extip:127.0.0.1"}

    node = (await createStorage($conf)).tryGet()

    let res = await storage_recheck_reachability(node)

    check res.isErr

    if res.isErr:
      check "no AutoNAT client" in res.error
