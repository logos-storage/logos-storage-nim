import std/options
import chronos
import chronicles
import results
import ffi
import ../declare_lib
import ../../storage/node

from ../../storage/nat import recheckReachability
from ../../storage/storage import StorageServer, node

logScope:
  topics = "libstorage nat"

proc storage_recheck_reachability(
    self: Storage
): Future[Result[string, string]] {.ffi.} =
  ## Starts a reachability test and returns immediately. storage_debug has the result.
  if self.autonatService.isNone:
    return err("Failed to recheck the reachability: the node has no AutoNAT client")

  recheckReachability(self.node.switch)

  return ok("")
