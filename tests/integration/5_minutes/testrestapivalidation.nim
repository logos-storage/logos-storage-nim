import std/strutils
import std/times
import pkg/stew/byteutils
import pkg/storage/blocktype as bt
import pkg/storage/conf
from pkg/libp2p import Cid, `$`
import ../../asynctest
import ../../checktest
import ../../examples
import ../../storage/examples
import ../storageconfig
import ../storageclient
import ../multinodes

multinodesuite "Rest API validation":
  let config = NodeConfigs(clients: StorageConfigs.init(nodes = 1).some)
  var client: StorageClient

  setup:
    client = clients()[0].client

  test "should return 204 when attempting delete of non-existing dataset", config:
    let data = await RandomChunker.example(blocks = 2)
    let cid = (await client.upload(data)).get

    let responseBefore = await client.deleteRaw($Cid.example)
    check responseBefore.status == 204
    check (await responseBefore.body) == "" # No content

  test "upload fails if content disposition contains bad filename", config:
    let headers = @[("Content-Disposition", "attachment; filename=\"exam*ple.txt\"")]
    let response = await client.uploadRaw("some file contents", headers)

    check response.status == 422
    check (await response.body) == "The filename is not valid."

  test "upload succeeds if content disposition has an empty filename", config:
    let headers = @[("Content-Disposition", "attachment; filename=\"")]
    let response = await client.uploadRaw("some file contents", headers)

    check response.status == 200

  test "upload fails if content type is invalid", config:
    let headers = @[("Content-Type", "hello/world")]
    let response = await client.uploadRaw("some file contents", headers)

    check response.status == 422
    check (await response.body) == "The MIME type 'hello/world' is not valid."

  test "has block returns error 400 when the cid is invalid", config:
    let response = await client.hasBlockRaw("invalid-cid")

    check:
      response.status == 400
      (await response.body) == "Incorrect Cid"

  test "reachability recheck returns error 400 without an AutoNAT client", config:
    let response = await client.recheckReachability()

    check:
      response.status == 400
      (await response.body) == "The node has no AutoNAT client"

  test "manifest endpoints return error 400 when the cid is not a manifest", config:
    let
      contents = repeat('a', DefaultBlockSize.int)
      localBlockCid = bt.Block.new(contents.toBytes).tryGet().cid
      nonManifestCid = bt.Block.new("not a manifest".toBytes).tryGet().cid

    discard (await client.upload(contents)).get

    let
      networkResp = await client.downloadNoStream(nonManifestCid)
      manifestResp = await client.downloadManifestOnly(nonManifestCid)
      localResp = await client.downloadRaw($localBlockCid, local = true)

    check:
      networkResp.isErr
      networkResp.error.msg == "400"
      manifestResp.isErr
      manifestResp.error.msg == "400"
      localResp.status == 400
      (await localResp.body) ==
        "CID has invalid content type for manifest " & $localBlockCid

  test "mix network stream returns error 400 when the cid is not a manifest",
    NodeConfigs(clients: StorageConfigs.init(nodes = 1).withMixEnabled().some):
    let
      nonManifestCid = bt.Block.new("not a manifest".toBytes).tryGet().cid
      response =
        await client.downloadRaw($nonManifestCid, local = false, private = true)

    check:
      response.status == 400
      (await response.body) ==
        "CID has invalid content type for manifest " & $nonManifestCid
