import std/json
import std/monotimes
import std/os

import pkg/chronos
import pkg/results
import pkg/libp2p/cid

import ../asynctest
import ../checktest
import ../../library/node_factory
import ../../library/storage_api/upload_api
import ../../library/storage_api/download_api

from ../../storage/storage import start, stop, close
from ../../storage/blocktype as bt import nil
from ../../storage/storagetypes import ManifestCodec

{.emit: "void libstorageNimMain(void) {}".}

template withUploadedFile(body: untyped) =
  let dataDir = getTempDir() / "libstorage-download" / $getMonoTime()
  let input = dataDir / "hello.txt"
  let output {.inject.} = dataDir / "downloaded.txt"

  defer:
    removeDir(dataDir)

  createDir(dataDir)
  writeFile(input, "Hello World!")

  resetUploadSessions()
  resetDownloadSessions()

  let conf =
    %*{"data-dir": dataDir / "repo", "nat": "extip:127.0.0.1", "mix-enabled": true}
  let node {.inject.} = (await createStorage($conf)).tryGet()
  defer:
    await node.close()

  await node.start()
  defer:
    await node.stop()

  let sessionId = (await storage_upload_init(node, input, 0, true)).tryGet()
  let cid {.inject.} = (await storage_upload_file(node, sessionId)).tryGet()

  body

asyncchecksuite "Libstorage - download":
  test "streams a private local download session":
    # This test ensures that a private download works for
    # a local download.
    #
    # By declaring the download as local, we don't need Mix relays
    # or a second node.
    #
    # This covers a bug where the session created with storage_download_init
    # wasn't reused by storage_download_stream, so the download failed
    # with:
    # Download privacy setting does not match the existing session.
    withUploadedFile:
      discard (
        await storage_download_init(
          node, cid, 0, local = true, isPrivate = true, advertise = true
        )
      ).tryGet()

      discard (await storage_download_stream(node, cid, 0, output)).tryGet()

      check readFile(output) == "Hello World!"

  test "streams a download without a session":
    withUploadedFile:
      discard (await storage_download_stream(node, cid, 0, output)).tryGet()

      check readFile(output) == "Hello World!"

  test "a download_init that searches does not block another download_init":
    # The fake CID has no provider, so its manifest search retries for a while.
    # The real CID is local, so its download_init should answer at once.
    withUploadedFile:
      let fakeCid =
        $bt.new(bt.Block, @[byte 1, 2, 3], codec = ManifestCodec).tryGet().cid

      let fakeInit = storage_download_init(
        node, fakeCid, 0, local = false, isPrivate = false, advertise = false
      )
      defer:
        await fakeInit.cancelAndWait()

      let realInit = storage_download_init(
        node, cid, 0, local = true, isPrivate = false, advertise = false
      )
      defer:
        await realInit.cancelAndWait()
      # Closes the stream of the real session, or the stream tracker fails the test.
      defer:
        discard await storage_download_cancel(node, cid)

      discard await race(realInit, sleepAsync(5.seconds))

      check realInit.finished() and realInit.read().isOk()
      check not fakeInit.finished()

  test "download_cancel stops a download_init that searches":
    withUploadedFile:
      let fakeCid =
        $bt.new(bt.Block, @[byte 1, 2, 3], codec = ManifestCodec).tryGet().cid

      let fakeInit = storage_download_init(
        node, fakeCid, 0, local = false, isPrivate = false, advertise = false
      )
      defer:
        await fakeInit.cancelAndWait()

      check (await storage_download_cancel(node, fakeCid)).isOk()

      discard await race(fakeInit, sleepAsync(5.seconds))

      check fakeInit.finished()
      check fakeInit.read() ==
        Result[string, string].err("Failed to init the download: download cancelled.")
