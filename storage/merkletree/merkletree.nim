## Logos Storage
## Copyright (c) 2023 Status Research & Development GmbH
## Licensed under either of
##  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
##  * MIT license ([LICENSE-MIT](LICENSE-MIT))
## at your option.
## This file may not be copied, modified, or distributed except according to
## those terms.

{.push raises: [].}

import std/bitops
import std/sequtils

import pkg/questionable
import pkg/questionable/results
import pkg/libp2p/[cid, multicodec, multihash]
import pkg/constantine/hashes
import pkg/taskpools
import pkg/chronos/threadsync
import pkg/merkletree
import ../utils
import ../rng
import ../errors
import ../storagetypes

from ../utils/digest import digestBytes

export merkletree

logScope:
  topics = "storage merkletree"

type
  ByteTreeKey* {.pure.} = enum
    KeyNone = 0x0.byte
    KeyBottomLayer = 0x1.byte
    KeyOdd = 0x2.byte
    KeyOddAndBottomLayer = 0x3.byte

  ByteHash* = seq[byte]
  ByteTree* = MerkleTree[ByteHash, ByteTreeKey]
  ByteProof* = MerkleProof[ByteHash, ByteTreeKey]

  StorageMerkleTree* = ref object of ByteTree
    mcodec*: MultiCodec

  StorageMerkleProof* = ref object of ByteProof
    mcodec*: MultiCodec

func getProof*(self: StorageMerkleTree, index: int): ?!StorageMerkleProof =
  var proof = StorageMerkleProof(mcodec: self.mcodec)
  ?self.getProof(index, proof)

  success proof

func verify*(self: StorageMerkleProof, leaf: ByteHash, root: ByteHash): ?!void =
  ## Verify hash bytes
  ##

  if not ?merkletree.verify(ByteProof(self), leaf, root):
    return failure "Proof verification failed"

  success()

func verify*(self: StorageMerkleProof, leaf: MultiHash, root: MultiHash): ?!void =
  ## Verify hash
  ##

  let
    rootBytes = root.digestBytes
    leafBytes = leaf.digestBytes

  if self.mcodec != root.mcodec or self.mcodec != leaf.mcodec:
    return failure "Hash codec mismatch"

  if rootBytes.len != root.size or leafBytes.len != leaf.size:
    return failure "Invalid hash length"

  self.verify(leafBytes, rootBytes)

proc rootCid*(
    self: StorageMerkleTree, version = CIDv1, dataCodec = DatasetRootCodec
): ?!Cid =
  if (?self.root).len == 0:
    return failure "Empty root"

  let mhash = ?MultiHash.init(self.mcodec, ?self.root).mapFailure

  Cid.init(version, DatasetRootCodec, mhash).mapFailure

func getLeafCid*(
    self: StorageMerkleTree, i: Natural, version = CIDv1, dataCodec = BlockCodec
): ?!Cid =
  if i >= self.leavesCount:
    return failure "Invalid leaf index " & $i

  let
    leaf = self.leaves[i]
    mhash = ?MultiHash.init($self.mcodec, leaf).mapFailure

  Cid.init(version, dataCodec, mhash).mapFailure

proc `$`*(self: StorageMerkleTree): string =
  let root =
    if self.root.isOk:
      byteutils.toHex(self.root.get)
    else:
      "none"
  "StorageMerkleTree(" & " root: " & root & ", leavesCount: " & $self.leavesCount &
    ", levels: " & $self.levels & ", mcodec: " & $self.mcodec & " )"

proc `$`*(self: StorageMerkleProof): string =
  "StorageMerkleProof(" & " nleaves: " & $self.nleaves & ", index: " & $self.index &
    ", path: " & $self.path.mapIt(byteutils.toHex(it)) & ", mcodec: " & $self.mcodec &
    " )"

func compress*(x, y: openArray[byte], key: ByteTreeKey, codec: MultiCodec): ?!ByteHash =
  ## Compress two hashes
  ##
  let input = @x & @y & @[key.byte]
  let digest = ?MultiHash.digest(codec, input).mapFailure
  success digest.digestBytes

func initTree(mcodec: MultiCodec, leaves: openArray[ByteHash]): ?!StorageMerkleTree =
  if leaves.len == 0:
    return failure "Empty leaves"

  let
    compressor = proc(x, y: seq[byte], key: ByteTreeKey): ?!ByteHash {.noSideEffect.} =
      compress(x, y, key, mcodec)
    digestSize = ?mcodec.digestSize.mapFailure
    Zero: ByteHash = newSeq[byte](digestSize)

  if digestSize != leaves[0].len:
    return failure "Invalid hash length"

  var self = StorageMerkleTree(mcodec: mcodec)
  ?self.prepare(compressor, Zero, leaves)
  success self

func init*(
    _: type StorageMerkleTree,
    mcodec: MultiCodec = Sha256HashCodec,
    leaves: openArray[ByteHash],
): ?!StorageMerkleTree =
  let tree = ?initTree(mcodec, leaves)
  ?tree.compute()
  success tree

proc init*(
    _: type StorageMerkleTree,
    tp: Taskpool,
    mcodec: MultiCodec = Sha256HashCodec,
    leaves: seq[ByteHash],
): Future[?!StorageMerkleTree] {.async: (raises: [CancelledError]).} =
  let tree = ?initTree(mcodec, leaves)
  ?await tree.compute(tp)
  success tree

func init*(
    _: type StorageMerkleTree, leaves: openArray[MultiHash]
): ?!StorageMerkleTree =
  if leaves.len == 0:
    return failure "Empty leaves"

  let
    mcodec = leaves[0].mcodec
    leaves = leaves.mapIt(it.digestBytes)

  StorageMerkleTree.init(mcodec, leaves)

proc init*(
    _: type StorageMerkleTree, tp: Taskpool, leaves: seq[MultiHash]
): Future[?!StorageMerkleTree] {.async: (raises: [CancelledError]).} =
  if leaves.len == 0:
    return failure "Empty leaves"

  let
    mcodec = leaves[0].mcodec
    leaves = leaves.mapIt(it.digestBytes)

  await StorageMerkleTree.init(tp, mcodec, leaves)

func init*(_: type StorageMerkleTree, leaves: openArray[Cid]): ?!StorageMerkleTree =
  if leaves.len == 0:
    return failure "Empty leaves"

  let
    mcodec = (?leaves[0].mhash.mapFailure).mcodec
    leaves = leaves.mapIt((?it.mhash.mapFailure).digestBytes)

  StorageMerkleTree.init(mcodec, leaves)

proc init*(
    _: type StorageMerkleTree, tp: Taskpool, leaves: seq[Cid]
): Future[?!StorageMerkleTree] {.async: (raises: [CancelledError]).} =
  if leaves.len == 0:
    return failure("Empty leaves")

  let
    mcodec = (?leaves[0].mhash.mapFailure).mcodec
    leaves = leaves.mapIt((?it.mhash.mapFailure).digestBytes)

  await StorageMerkleTree.init(tp, mcodec, leaves)

proc fromNodes*(
    _: type StorageMerkleTree,
    mcodec: MultiCodec = Sha256HashCodec,
    nodes: openArray[ByteHash],
    nleaves: int,
): ?!StorageMerkleTree =
  if nodes.len == 0:
    return failure "Empty nodes"

  let
    digestSize = ?mcodec.digestSize.mapFailure
    Zero = newSeq[byte](digestSize)
    compressor = proc(x, y: seq[byte], key: ByteTreeKey): ?!ByteHash {.noSideEffect.} =
      compress(x, y, key, mcodec)

  if digestSize != nodes[0].len:
    return failure "Invalid hash length"

  var self = StorageMerkleTree(mcodec: mcodec)
  ?self.fromNodes(compressor, Zero, nodes, nleaves)

  let
    index = Rng.instance.rand(nleaves - 1)
    proof = ?self.getProof(index)

  if proof.verify(self.leaves[index], ?self.root).isErr: # sanity check
    return failure "Unable to verify tree built from nodes"

  success self

func init*(
    _: type StorageMerkleProof,
    mcodec: MultiCodec = Sha256HashCodec,
    index: int,
    nleaves: int,
    nodes: openArray[ByteHash],
): ?!StorageMerkleProof =
  if nodes.len == 0:
    return failure "Empty nodes"

  let
    digestSize = ?mcodec.digestSize.mapFailure
    Zero = newSeq[byte](digestSize)
    compressor = proc(x, y: seq[byte], key: ByteTreeKey): ?!seq[byte] {.noSideEffect.} =
      compress(x, y, key, mcodec)

  success StorageMerkleProof(
    compress: compressor,
    zero: Zero,
    mcodec: mcodec,
    index: index,
    nleaves: nleaves,
    path: @nodes,
  )
