## Logos Storage
## Copyright (c) 2021 Status Research & Development GmbH
## Licensed under either of
##  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
##  * MIT license ([LICENSE-MIT](LICENSE-MIT))
## at your option.
## This file may not be copied, modified, or distributed except according to
## those terms.

{.push raises: [], gcsafe.}

import std/sequtils
import std/strutils
import std/mimetypes
import std/os

import pkg/questionable
import pkg/questionable/results
import pkg/chronos
import pkg/presto except toJson
import pkg/metrics except toJson
import pkg/stew/base10
import pkg/stew/byteutils
import pkg/confutils
import pkg/serde/json as serde

import pkg/libp2p except toJson
import pkg/libp2p/routing_record
import pkg/libp2p/protocols/connectivity/autonatv2/service
import pkg/libp2p/services/autorelayservice

import ../logutils
import ../node
import ../discovery
import ../blocktype
import ../storagetypes
import ../conf
import ../manifest
import ../streams/asyncstreamwrapper
import ../stores
import ../stores/repostore
import ../blockexchange
import ../units
import ../utils/options
import ../nat
import ../naming/dht
import ../naming/publisher
import ../utils/nameutils

import ./coders
import ./json

logScope:
  topics = "storage restapi"

# The DHT limits a name record to 3072 bytes, which is 4096 bytes in base64url.
const MaxNameRecordBodyLength = 4096

declareCounter(storage_api_uploads, "storage API uploads")
declareCounter(storage_api_downloads, "storage API downloads")

proc validate(pattern: string, value: string): int {.gcsafe, raises: [Defect].} =
  0

proc formatManifest(cid: Cid, manifest: Manifest): RestContent =
  return RestContent.init(cid, manifest)

proc formatManifestBlocks(node: StorageNodeRef): Future[JsonNode] {.async.} =
  var content: seq[RestContent]

  proc addManifest(cid: Cid, manifest: Manifest) =
    content.add(formatManifest(cid, manifest))

  await node.iterateManifests(addManifest)

  return %RestContentList.init(content)

proc isPending(resp: HttpResponseRef): bool =
  ## Checks that an HttpResponseRef object is still pending; i.e.,
  ## that no body has yet been sent. This helps us guard against calling
  ## sendBody(resp: HttpResponseRef, ...) twice, which is illegal.
  return resp.getResponseState() == HttpResponseState.Empty

proc retrieveCid(
    node: StorageNodeRef,
    cid: Cid,
    local: bool = true,
    resp: HttpResponseRef,
    advertise: bool,
    transport: DownloadTransport = DownloadTransport.Direct,
): Future[void] {.async: (raises: [CancelledError, HttpWriteError]).} =
  ## Download a file from the node in a streaming
  ## manner
  ##

  var lpStream: LPStream

  var bytes = 0
  try:
    without stream =? (await node.retrieve(cid, local, advertise, transport)), error:
      if error of InvalidManifestCidError:
        resp.status = Http400
        await resp.sendBody(error.msg)
        return
      elif error of BlockNotFoundError:
        resp.status = Http404
        await resp.sendBody(
          "The requested CID could not be retrieved (" & error.msg & ")."
        )
        return
      else:
        resp.status = Http500
        await resp.sendBody(error.msg)
        return

    lpStream = stream

    # It is ok to fetch again the manifest because it will hit the cache
    without manifest =? (await node.fetchManifest(cid, advertise, transport)), err:
      error "Failed to fetch manifest", err = err.msg
      resp.status = if err of InvalidManifestCidError: Http400 else: Http404
      await resp.sendBody(err.msg)
      return

    if manifest.mimetype.isSome:
      resp.setHeader("Content-Type", manifest.mimetype.get())
    else:
      resp.addHeader("Content-Type", "application/octet-stream")

    if manifest.filename.isSome:
      resp.setHeader(
        "Content-Disposition",
        "attachment; filename=\"" & manifest.filename.get() & "\"",
      )
    else:
      resp.setHeader("Content-Disposition", "attachment")

    # For erasure-coded datasets, we need to return the _original_ length; i.e.,
    # the length of the non-erasure-coded dataset, as that's what we will be
    # returning to the client.
    resp.setHeader("Content-Length", $(manifest.datasetSize.int))

    await resp.prepare(HttpResponseStreamType.Plain)

    while not stream.atEof:
      var
        buff = newSeqUninit[byte](manifest.blockSize.int)
        len = await stream.readOnce(addr buff[0], buff.len)

      buff.setLen(len)
      if buff.len <= 0:
        break

      bytes += buff.len

      await resp.send(addr buff[0], buff.len)
    await resp.finish()
    storage_api_downloads.inc()
  except CancelledError as exc:
    raise exc
  except LPStreamError as exc:
    warn "Error streaming blocks", exc = exc.msg
    resp.status = Http500
    if resp.isPending():
      await resp.sendBody(exc.msg)
  finally:
    info "Sent bytes", cid = cid, bytes
    if not lpStream.isNil:
      await lpStream.close()

proc buildCorsHeaders(
    httpMethod: string, allowedOrigin: Option[string]
): seq[(string, string)] =
  var headers: seq[(string, string)] = newSeq[(string, string)]()

  if corsOrigin =? allowedOrigin:
    headers.add(("Access-Control-Allow-Origin", corsOrigin))
    headers.add(("Access-Control-Allow-Methods", httpMethod & ", OPTIONS"))
    headers.add(("Access-Control-Max-Age", "86400"))

  return headers

proc setCorsHeaders(resp: HttpResponseRef, httpMethod: string, origin: string) =
  resp.setHeader("Access-Control-Allow-Origin", origin)
  resp.setHeader("Access-Control-Allow-Methods", httpMethod & ", OPTIONS")
  resp.setHeader("Access-Control-Max-Age", "86400")

proc getFilenameFromContentDisposition(contentDisposition: string): ?string =
  if not ("filename=" in contentDisposition):
    return string.none

  let parts = contentDisposition.split("filename=\"")

  if parts.len < 2:
    return string.none

  let filename = parts[1].strip()
  if not filename.endsWith('"'):
    return string.none

  return filename[0 ..^ 2].some

proc initDataApi(node: StorageNodeRef, repoStore: RepoStore, router: var RestRouter) =
  let allowedOrigin = router.allowedOrigin # prevents capture inside of api defintion

  router.api(MethodOptions, "/api/storage/v1/data") do(
    resp: HttpResponseRef
  ) -> RestApiResponse:
    if corsOrigin =? allowedOrigin:
      resp.setCorsHeaders("POST", corsOrigin)
      resp.setHeader(
        "Access-Control-Allow-Headers", "content-type, content-disposition"
      )

    resp.status = Http204
    await resp.sendBody("")

  router.rawApi(MethodPost, "/api/storage/v1/data") do() -> RestApiResponse:
    ## Upload a file in a streaming manner
    ##
    ## Optional query parameter:
    ##   blockSize - size of blocks in bytes (default: 64KiB, min: 4KiB, max: 512KiB)
    ##

    trace "Handling file upload"

    # Parse blockSize query parameter
    var blockSize = DefaultBlockSize
    let blockSizeStr = request.query.getString("blockSize", "")
    if blockSizeStr != "":
      let parsedSize = Base10.decode(uint64, blockSizeStr)
      if parsedSize.isErr:
        return RestApiResponse.error(Http400, "Invalid blockSize parameter")
      let size = parsedSize.get()
      # Validate block size
      if size < MinBlockSize or size > MaxBlockSize or not isPowerOfTwo(size):
        return RestApiResponse.error(
          Http400,
          "blockSize must be a power of two between " & $MinBlockSize & " and " &
            $MaxBlockSize & " bytes",
        )
      blockSize = NBytes(size)

    var bodyReader = request.getBodyReader()
    if bodyReader.isErr():
      return RestApiResponse.error(Http500, msg = bodyReader.error())

    # Attempt to handle `Expect` header
    # some clients (curl), wait 1000ms
    # before giving up
    #
    await request.handleExpect()

    var mimetype = request.headers.getString(ContentTypeHeader).some

    if mimetype.get() != "":
      let mimetypeVal = mimetype.get()
      var m = newMimetypes()
      let extension = m.getExt(mimetypeVal, "")
      if extension == "":
        return RestApiResponse.error(
          Http422, "The MIME type '" & mimetypeVal & "' is not valid."
        )
    else:
      mimetype = string.none

    const ContentDispositionHeader = "Content-Disposition"
    let contentDisposition = request.headers.getString(ContentDispositionHeader)
    let filename = getFilenameFromContentDisposition(contentDisposition)

    if filename.isSome and not isValidFilename(filename.get()):
      return RestApiResponse.error(Http422, "The filename is not valid.")

    if filename.isSome and filename.get().len > MaxFilenameSize:
      return RestApiResponse.error(
        Http422, "Filename exceeds maximum size of " & $MaxFilenameSize & " bytes"
      )

    if mimetype.isSome and mimetype.get().len > MaxMimetypeSize:
      return RestApiResponse.error(
        Http422, "Mimetype exceeds maximum size of " & $MaxMimetypeSize & " bytes"
      )

    # Here we could check if the extension matches the filename if needed

    let advertise =
      try:
        parseBool(request.query.getString("advertise", "true"))
      except ValueError as exc:
        return RestApiResponse.error(Http400, exc.msg)

    let reader = bodyReader.get()

    try:
      without cid =? (
        await node.store(
          AsyncStreamWrapper.new(reader = AsyncStreamReader(reader)),
          filename = filename,
          mimetype = mimetype,
          blockSize = blockSize,
          advertise = advertise,
        )
      ), error:
        error "Error uploading file", exc = error.msg
        return RestApiResponse.error(Http500, error.msg)

      storage_api_uploads.inc()
      trace "Uploaded file", cid, blockSize
      return RestApiResponse.response($cid)
    except CancelledError:
      trace "Upload cancelled error"
      return RestApiResponse.error(Http500)
    except AsyncStreamError:
      trace "Async stream error"
      return RestApiResponse.error(Http500)
    finally:
      await reader.closeWait()

  router.api(MethodGet, "/api/storage/v1/data") do() -> RestApiResponse:
    let json = await formatManifestBlocks(node)
    return RestApiResponse.response($json, contentType = "application/json")

  router.api(MethodOptions, "/api/storage/v1/data/{cid}") do(
    cid: Cid, resp: HttpResponseRef
  ) -> RestApiResponse:
    if corsOrigin =? allowedOrigin:
      resp.setCorsHeaders("GET,DELETE", corsOrigin)

    resp.status = Http204
    await resp.sendBody("")

  router.api(MethodGet, "/api/storage/v1/data/{cid}") do(
    cid: Cid, resp: HttpResponseRef
  ) -> RestApiResponse:
    var headers = buildCorsHeaders("GET", allowedOrigin)

    ## Download a file from the local node in a streaming
    ## manner
    if cid.isErr:
      return RestApiResponse.error(Http400, $cid.error(), headers = headers)

    if corsOrigin =? allowedOrigin:
      resp.setCorsHeaders("GET", corsOrigin)
      resp.setHeader("Access-Control-Headers", "X-Requested-With")

    await node.retrieveCid(cid.get(), local = true, resp = resp, advertise = false)

  router.api(MethodDelete, "/api/storage/v1/data/{cid}") do(
    cid: Cid, resp: HttpResponseRef
  ) -> RestApiResponse:
    ## Deletes either a single block or an entire dataset
    ## from the local node. Does nothing and returns 204
    ## if the dataset is not locally available.
    ##
    var headers = buildCorsHeaders("DELETE", allowedOrigin)

    if cid.isErr:
      return RestApiResponse.error(Http400, $cid.error(), headers = headers)

    if err =? (await node.delete(cid.get())).errorOption:
      return RestApiResponse.error(Http500, err.msg, headers = headers)

    if corsOrigin =? allowedOrigin:
      resp.setCorsHeaders("DELETE", corsOrigin)

    resp.status = Http204
    await resp.sendBody("")

  router.api(MethodGet, "/api/storage/v1/data/{cid}/advertise") do(
    cid: Cid, resp: HttpResponseRef
  ) -> RestApiResponse:
    ## Whether the dataset is announced to the DHT and served to peers
    ##
    var headers = buildCorsHeaders("GET", allowedOrigin)

    if cid.isErr:
      return RestApiResponse.error(Http400, $cid.error(), headers = headers)

    let isManifest = cid.get().isManifest
    if isManifest.isErr or not isManifest.get:
      return RestApiResponse.error(Http400, "CID is not a manifest", headers = headers)

    if not await node.hasLocalBlock(cid.get()):
      return RestApiResponse.error(Http404, "Dataset not found", headers = headers)

    let advertised = await node.isAdvertised(cid.get())
    if advertised.isErr:
      return RestApiResponse.error(Http500, advertised.error.msg, headers = headers)

    let json = %*{"cid": $cid.get(), "advertise": advertised.get}
    return RestApiResponse.response($json, contentType = "application/json")

  router.api(MethodPost, "/api/storage/v1/data/{cid}/advertise") do(
    cid: Cid, resp: HttpResponseRef
  ) -> RestApiResponse:
    ## Announce the dataset to the DHT and serve it to peers, or stop doing both
    ##
    var headers = buildCorsHeaders("POST", allowedOrigin)

    if cid.isErr:
      return RestApiResponse.error(Http400, $cid.error(), headers = headers)

    let isManifest = cid.get().isManifest
    if isManifest.isErr or not isManifest.get:
      return RestApiResponse.error(Http400, "CID is not a manifest", headers = headers)

    let advertise =
      try:
        parseBool(request.query.getString("advertise", ""))
      except ValueError as exc:
        return RestApiResponse.error(Http400, exc.msg, headers = headers)

    let res = await node.setAdvertise(cid.get(), advertise)
    if res.isErr:
      if res.error of BlockNotFoundError:
        return RestApiResponse.error(Http404, res.error.msg, headers = headers)

      return RestApiResponse.error(Http500, res.error.msg, headers = headers)

    let json = %*{"cid": $cid.get(), "advertise": advertise}
    return RestApiResponse.response($json, contentType = "application/json")

  router.api(MethodPost, "/api/storage/v1/data/{cid}/network") do(
    cid: Cid, resp: HttpResponseRef
  ) -> RestApiResponse:
    ## Download a file from the network to the local node
    ## Returns the download ID for progress tracking and cancellation.
    ##

    var headers = buildCorsHeaders("POST", allowedOrigin)

    let transport = parseDownloadTransport(
      request.query.getString("transport", "direct")
    ).valueOr:
      return RestApiResponse.error(Http400, error, headers = headers)

    if cid.isErr:
      return RestApiResponse.error(Http400, $cid.error(), headers = headers)

    let advertise =
      try:
        parseBool(request.query.getString("advertise", "true"))
      except ValueError as exc:
        return RestApiResponse.error(Http400, exc.msg, headers = headers)

    without manifest =? (await node.fetchManifest(cid.get(), advertise, transport)), err:
      error "Failed to fetch manifest", err = err.msg
      let status = if err of InvalidManifestCidError: Http400 else: Http404
      return RestApiResponse.error(status, err.msg, headers = headers)

    # Start fetching the dataset in the background
    let md = ManifestDescriptor(manifest: manifest, manifestCid: cid.get())
    without downloadId =? (
      await node.startBackgroundDownload(
        md, selectionPolicy = spRandomWindow, transport = transport
      )
    ), err:
      return RestApiResponse.error(Http409, err.msg, headers = headers)

    var json = %formatManifest(cid.get(), manifest)
    json["downloadId"] = %downloadId
    return RestApiResponse.response($json, contentType = "application/json")

  router.api(MethodDelete, "/api/storage/v1/data/{cid}/network/{downloadId}") do(
    cid: Cid, downloadId: uint64, resp: HttpResponseRef
  ) -> RestApiResponse:
    ## Cancel a specific background download
    ##

    var headers = buildCorsHeaders("DELETE", allowedOrigin)

    if cid.isErr:
      return RestApiResponse.error(Http400, $cid.error(), headers = headers)

    if downloadId.isErr:
      return RestApiResponse.error(Http400, "Invalid download ID", headers = headers)

    if not node.cancelBackgroundDownload(downloadId.get(), cid.get()):
      return RestApiResponse.error(
        Http404, "Background download not found", headers = headers
      )

    resp.status = Http204
    await resp.sendBody("")

  router.api(MethodGet, "/api/storage/v1/data/{cid}/network/progress/{downloadId}") do(
    cid: Cid, downloadId: uint64, resp: HttpResponseRef
  ) -> RestApiResponse:
    ## Get progress of a specific background download
    ##
    var headers = buildCorsHeaders("GET", allowedOrigin)

    if cid.isErr:
      return RestApiResponse.error(Http400, $cid.error(), headers = headers)

    if downloadId.isErr:
      return RestApiResponse.error(Http400, "Invalid download ID", headers = headers)

    let progress = node.getDownloadProgress(downloadId.get(), cid.get())
    if progress.isSome:
      let
        p = progress.get()
        json = %*{
          "active": true,
          "received": p.blocksCompleted,
          "total": p.totalBlocks,
          "bytes": p.bytesTransferred,
        }
      return RestApiResponse.response($json, contentType = "application/json")
    else:
      let json = %*{"active": false}
      return RestApiResponse.response($json, contentType = "application/json")

  router.api(MethodGet, "/api/storage/v1/data/{cid}/network/stream") do(
    cid: Cid, resp: HttpResponseRef
  ) -> RestApiResponse:
    ## Download a file from the network in a streaming
    ## manner
    ##

    var headers = buildCorsHeaders("GET", allowedOrigin)

    if cid.isErr:
      return RestApiResponse.error(Http400, $cid.error(), headers = headers)

    if corsOrigin =? allowedOrigin:
      resp.setCorsHeaders("GET", corsOrigin)
      resp.setHeader("Access-Control-Headers", "X-Requested-With")

    let advertise =
      try:
        parseBool(request.query.getString("advertise", "true"))
      except ValueError as exc:
        return RestApiResponse.error(Http400, exc.msg, headers = headers)

    resp.setHeader("Access-Control-Expose-Headers", "Content-Disposition")
    let transport = parseDownloadTransport(
      request.query.getString("transport", "direct")
    ).valueOr:
      return RestApiResponse.error(Http400, error, headers = headers)
    await node.retrieveCid(
      cid.get(),
      local = false,
      resp = resp,
      transport = transport,
      advertise = advertise,
    )

  router.api(MethodGet, "/api/storage/v1/data/{cid}/network/manifest") do(
    cid: Cid, resp: HttpResponseRef
  ) -> RestApiResponse:
    ## Download only the manifest.
    ##

    var headers = buildCorsHeaders("GET", allowedOrigin)

    let transport = parseDownloadTransport(
      request.query.getString("transport", "direct")
    ).valueOr:
      return RestApiResponse.error(Http400, error, headers = headers)

    if cid.isErr:
      return RestApiResponse.error(Http400, $cid.error(), headers = headers)

    let advertise =
      try:
        parseBool(request.query.getString("advertise", "true"))
      except ValueError as exc:
        return RestApiResponse.error(Http400, exc.msg, headers = headers)

    without manifest =? (await node.fetchManifest(cid.get(), advertise, transport)), err:
      error "Failed to fetch manifest", err = err.msg
      let status = if err of InvalidManifestCidError: Http400 else: Http404
      return RestApiResponse.error(status, err.msg, headers = headers)

    let json = %formatManifest(cid.get(), manifest)
    return RestApiResponse.response($json, contentType = "application/json")

  router.api(MethodGet, "/api/storage/v1/data/{cid}/exists") do(
    cid: Cid, resp: HttpResponseRef
  ) -> RestApiResponse:
    ## Only test if the give CID is available in the local store
    ##
    var headers = buildCorsHeaders("GET", allowedOrigin)

    if cid.isErr:
      return RestApiResponse.error(Http400, $cid.error(), headers = headers)

    let cid = cid.get()
    let hasCid = await node.hasLocalBlock(cid)

    let json = %*{$cid: hasCid}
    return RestApiResponse.response($json, contentType = "application/json")

  router.api(MethodGet, "/api/storage/v1/space") do() -> RestApiResponse:
    let json = %RestRepoStore(
      totalBlocks: repoStore.totalBlocks,
      quotaMaxBytes: repoStore.quotaMaxBytes,
      quotaUsedBytes: repoStore.quotaUsedBytes,
      quotaReservedBytes: repoStore.quotaReservedBytes,
    )
    return RestApiResponse.response($json, contentType = "application/json")

proc initNodeApi(node: StorageNodeRef, conf: StorageConf, router: var RestRouter) =
  let allowedOrigin = router.allowedOrigin

  ## various node management api's
  ##
  router.api(MethodGet, "/api/storage/v1/spr") do() -> RestApiResponse:
    ## Returns node SPR in requested format, json or text.
    ##
    var headers = buildCorsHeaders("GET", allowedOrigin)

    try:
      let spr = node.discovery.getSpr().valueOr:
        trace "Unable to build the signed peer record", err = error.msg
        return RestApiResponse.error(Http500, headers = headers)

      if $preferredContentType().get() == "text/plain":
        return
          RestApiResponse.response(spr, contentType = "text/plain", headers = headers)
      else:
        return RestApiResponse.response(
          $ %*{"spr": spr}, contentType = "application/json", headers = headers
        )
    except CatchableError as exc:
      trace "Excepting processing request", exc = exc.msg
      return RestApiResponse.error(Http500, headers = headers)

  router.api(MethodGet, "/api/storage/v1/peerid") do() -> RestApiResponse:
    ## Returns node's peerId in requested format, json or text.
    ##
    var headers = buildCorsHeaders("GET", allowedOrigin)

    try:
      let id = $node.switch.peerInfo.peerId

      if $preferredContentType().get() == "text/plain":
        return
          RestApiResponse.response(id, contentType = "text/plain", headers = headers)
      else:
        return RestApiResponse.response(
          $ %*{"id": id}, contentType = "application/json", headers = headers
        )
    except CatchableError as exc:
      trace "Excepting processing request", exc = exc.msg
      return RestApiResponse.error(Http500, headers = headers)

  router.api(MethodGet, "/api/storage/v1/connect/{peerId}") do(
    peerId: PeerId, addrs: seq[MultiAddress]
  ) -> RestApiResponse:
    ## Connect to a peer
    ##
    ## If `addrs` param is supplied, it will be used to
    ## dial the peer, otherwise the `peerId` is used
    ## to invoke peer discovery, if it succeeds
    ## the returned addresses will be used to dial
    ##
    ## `addrs` the listening addresses of the peers to dial, which is
    ## /ip4/0.0.0.0/tcp/<port>, where port is specified with the
    ## `--listen-port` CLI flag.
    ##
    var headers = buildCorsHeaders("GET", allowedOrigin)

    if peerId.isErr:
      return RestApiResponse.error(Http400, $peerId.error(), headers = headers)

    let addresses =
      if addrs.isOk and addrs.get().len > 0:
        addrs.get()
      else:
        without peerRecord =? (await node.findPeer(peerId.get())):
          return
            RestApiResponse.error(Http400, "Unable to find Peer!", headers = headers)
        peerRecord.addresses.mapIt(it.address)
    try:
      await node.connect(peerId.get(), addresses)
      return
        RestApiResponse.response("Successfully connected to peer", headers = headers)
    except DialFailedError:
      return RestApiResponse.error(Http400, "Unable to dial peer", headers = headers)
    except CatchableError:
      return
        RestApiResponse.error(Http500, "Unknown error dialling peer", headers = headers)

proc initDebugApi(
    node: StorageNodeRef,
    autonat: Option[AutonatV2Service],
    autoRelay: Option[AutoRelayService],
    natMapper: Option[NatPortMapper],
    router: var RestRouter,
) =
  let allowedOrigin = router.allowedOrigin

  router.api(MethodGet, "/api/storage/v1/debug/info") do() -> RestApiResponse:
    ## Print rudimentary node information
    ##
    var headers = buildCorsHeaders("GET", allowedOrigin)

    try:
      # return pretty json for human readability
      return RestApiResponse.response(
        serde.toJson(DebugInfo.init(node, autonat, autoRelay, natMapper), pretty = true),
        contentType = "application/json",
        headers = headers,
      )
    except CatchableError as exc:
      trace "Excepting processing request", exc = exc.msg
      return RestApiResponse.error(Http500, headers = headers)

  router.api(MethodPost, "/api/storage/v1/nat/recheck") do() -> RestApiResponse:
    ## Trigger a manual reachability check.
    ##
    var headers = buildCorsHeaders("POST", allowedOrigin)

    if autonat.isNone:
      return RestApiResponse.error(
        Http400, "The node has no AutoNAT client", headers = headers
      )

    recheckReachability(node.switch)

    return RestApiResponse.response("", headers = headers)

  router.api(MethodPost, "/api/storage/v1/debug/chronicles/loglevel") do(
    level: Option[string]
  ) -> RestApiResponse:
    ## Set log level at run time
    ##
    ## e.g. `chronicles/loglevel?level=DEBUG`
    ##
    ## `level` - chronicles log level
    ##
    var headers = buildCorsHeaders("POST", allowedOrigin)

    try:
      without res =? level and level =? res:
        return RestApiResponse.error(Http400, "Missing log level", headers = headers)

      try:
        {.gcsafe.}:
          updateLogLevel(level)
      except CatchableError as exc:
        return RestApiResponse.error(Http500, exc.msg, headers = headers)

      return RestApiResponse.response("")
    except CatchableError as exc:
      trace "Excepting processing request", exc = exc.msg
      return RestApiResponse.error(Http500, headers = headers)

  when storage_enable_api_debug_peers:
    router.api(MethodGet, "/api/storage/v1/debug/peer/{peerId}") do(
      peerId: PeerId
    ) -> RestApiResponse:
      var headers = buildCorsHeaders("GET", allowedOrigin)

      try:
        trace "debug/peer start"
        without peerRecord =? (await node.findPeer(peerId.get())):
          trace "debug/peer peer not found!"
          return
            RestApiResponse.error(Http400, "Unable to find Peer!", headers = headers)

        let json = %RestPeerRecord.init(peerRecord)
        trace "debug/peer returning peer record"
        return RestApiResponse.response($json, headers = headers)
      except CatchableError as exc:
        trace "Excepting processing request", exc = exc.msg
        return RestApiResponse.error(Http500, headers = headers)

proc isOriginAllowed(request: HttpRequestRef, allowedOrigin: Option[string]): bool =
  ## A request without an Origin header is accepted. Otherwise the Origin must
  ## be the one of `--api-cors-origin`, or any origin but `null` when it is `*`.
  let origins = request.headers.getList("Origin")

  if origins.len == 0:
    return true

  if origins.len > 1 or origins[0] == "null":
    return false

  without corsOrigin =? allowedOrigin:
    return false

  if corsOrigin == "*":
    return true

  # The same rule as the CORS check of presto
  if corsOrigin.startsWith("http://") or corsOrigin.startsWith("https://"):
    return origins[0] == corsOrigin

  if origins[0].startsWith("http://"):
    return origins[0][7 ..^ 1] == corsOrigin

  if origins[0].startsWith("https://"):
    return origins[0][8 ..^ 1] == corsOrigin

  return false

proc initNamesApi(
    node: StorageNodeRef, namePublisher: NamePublisherRef, router: var RestRouter
) =
  let allowedOrigin = router.allowedOrigin

  router.api(MethodPost, "/api/storage/v1/names") do() -> RestApiResponse:
    ## Publish a name record for the label and the CID, and return the name key.
    ## A seqnum of 0 or a missing seqnum means the current time.
    ##
    var headers = buildCorsHeaders("POST", allowedOrigin)

    if not request.isOriginAllowed(allowedOrigin):
      return RestApiResponse.error(Http403, "The Origin is not allowed")

    let cid = Cid.init(request.query.getString("cid", "")).valueOr:
      return RestApiResponse.error(Http400, "Invalid CID: " & $error, headers = headers)

    let seqnumText = request.query.getString("seqnum", "")
    let seqnum =
      if seqnumText == "":
        Opt.none(uint64)
      else:
        let parsed = Base10.decode(uint64, seqnumText).valueOr:
          return RestApiResponse.error(
            Http400, "Invalid seqnum: " & $error, headers = headers
          )

        if parsed == 0:
          Opt.none(uint64)
        else:
          Opt.some(parsed)

    let signed = (
      await namePublisher.publish(request.query.getString("label", ""), cid, seqnum)
    ).valueOr:
      return RestApiResponse.error(Http400, error.msg, headers = headers)

    return RestApiResponse.response(
      nameKeyString(signed), contentType = "text/plain", headers = headers
    )

  router.api(MethodGet, "/api/storage/v1/names") do() -> RestApiResponse:
    ## Return the names the node publishes.
    ##
    var headers = buildCorsHeaders("GET", allowedOrigin)

    let records = (await namePublisher.getNameRecords()).valueOr:
      return RestApiResponse.error(Http500, error.msg, headers = headers)

    return RestApiResponse.response(
      serde.toJson(publishedNames(records.mapIt(it[1]))),
      contentType = "application/json",
      headers = headers,
    )

  router.api(MethodDelete, "/api/storage/v1/names") do(
    resp: HttpResponseRef
  ) -> RestApiResponse:
    ## Stop publishing the name record of the label.
    ##
    var headers = buildCorsHeaders("DELETE", allowedOrigin)

    (await namePublisher.stopPublishing(request.query.getString("label", ""))).isOkOr:
      return RestApiResponse.error(Http400, error.msg, headers = headers)

    resp.status = Http204

    await resp.sendBody("")

  router.api(MethodGet, "/api/storage/v1/names/{nameKey}") do(
    nameKey: string
  ) -> RestApiResponse:
    ## Return the CID of the name key.
    ##
    var headers = buildCorsHeaders("GET", allowedOrigin)

    let name = parseName(nameKey.get()).valueOr:
      return RestApiResponse.error(Http400, error.msg, headers = headers)

    let cid = (await node.discovery.resolve(name)).valueOr:
      return RestApiResponse.error(Http500, error.msg, headers = headers)

    if cid.isNone:
      return RestApiResponse.error(
        Http404,
        "The DHT doesn't have a name record for the name key",
        headers = headers,
      )

    return RestApiResponse.response(
      $cid.get(), contentType = "text/plain", headers = headers
    )

  router.rawApi(MethodPost, "/api/storage/v1/names/{nameKey}/refresh") do(
    nameKey: string, resp: HttpResponseRef
  ) -> RestApiResponse:
    ## Advertise the signed name record of the body, in base64url, in the DHT.
    ##
    var headers = buildCorsHeaders("POST", allowedOrigin)

    if not request.isOriginAllowed(allowedOrigin):
      return RestApiResponse.error(Http403, "The Origin is not allowed")

    let name = parseName(nameKey.get()).valueOr:
      return RestApiResponse.error(Http400, error.msg, headers = headers)

    # Refuse a body that is too long, or sent in chunks because chronos doesn't
    # know the length of a body sent in chunks.
    # https://github.com/status-im/nim-chronos/blob/2d81a7625d74269581ba24c8bc40b69fccf27d47/chronos/apps/http/httpserver.nim#L507-L529
    if HttpRequestFlags.UnboundBody in request.requestFlags or
        request.contentLength > MaxNameRecordBodyLength:
      return RestApiResponse.error(
        Http413,
        "The body must have a Content-Length of " & $MaxNameRecordBodyLength &
          " bytes at most",
        headers = headers,
      )

    let body =
      try:
        await request.getBody()
      except HttpError as exc:
        return RestApiResponse.error(Http400, exc.msg, headers = headers)

    let record = parseNameRecord(name, string.fromBytes(body)).valueOr:
      return RestApiResponse.error(Http400, error.msg, headers = headers)

    (await node.discovery.refresh(name, record)).isOkOr:
      return RestApiResponse.error(Http500, error.msg, headers = headers)

    resp.status = Http204

    await resp.sendBody("")

  router.api(MethodGet, "/api/storage/v1/names/{peerId}/{label}") do(
    peerId: string, label: string
  ) -> RestApiResponse:
    ## Return the CID that the peer publishes for the label. The router has
    ## already decoded the percent-encoded label.
    ##
    var headers = buildCorsHeaders("GET", allowedOrigin)

    let publicKey = parsePublicKey(peerId.get()).valueOr:
      return RestApiResponse.error(Http400, error.msg, headers = headers)

    let nameBytes = name(publicKey, label.get()).valueOr:
      return RestApiResponse.error(Http400, error.msg, headers = headers)

    let cid = (await node.discovery.resolve(nameBytes)).valueOr:
      return RestApiResponse.error(Http500, error.msg, headers = headers)

    if cid.isNone:
      return RestApiResponse.error(
        Http404, "The DHT doesn't have a name record for the name", headers = headers
      )

    return RestApiResponse.response(
      $cid.get(), contentType = "text/plain", headers = headers
    )

proc initRestApi*(
    node: StorageNodeRef,
    conf: StorageConf,
    repoStore: RepoStore,
    namePublisher: NamePublisherRef,
    autonat: Option[AutonatV2Service],
    autoRelay: Option[AutoRelayService],
    natMapper: Option[NatPortMapper],
    corsAllowedOrigin: ?string,
): RestRouter =
  var router = RestRouter.init(validate, corsAllowedOrigin)

  initDataApi(node, repoStore, router)
  initNodeApi(node, conf, router)
  initNamesApi(node, namePublisher, router)
  initDebugApi(node, autonat, autoRelay, natMapper, router)

  return router
