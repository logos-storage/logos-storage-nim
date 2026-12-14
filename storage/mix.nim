import pkg/libp2p_mix_transport
import pkg/libp2p_mix/mix_node
import pkg/libp2p/[multiaddress, peerid]
import pkg/results
import pkg/libp2p_mix_transport/address/parse
import ./downloadtransport

export libp2p_mix_transport, downloadtransport

func mixAddresses*(
    peer: PeerId, addresses: openArray[MultiAddress]
): seq[MultiAddress] =
  ## Retain only Mix addresses whose embedded identity matches the provider.
  for address in addresses:
    if MixPubInfo.fromMixAddress(address, Opt.some(peer)).isOk:
      result.add(address)

func normalizedMixAddresses*(
    peer: PeerId, addresses: openArray[MultiAddress]
): seq[MultiAddress] =
  ## Retain usable Mix addresses for `peer`, stripped to their canonical Mix form
  ## (endpoint + /mix-transport payload, ignoring trailing components).
  for address in addresses:
    let info = MixPubInfo.fromMixAddress(address, Opt.some(peer)).valueOr:
      continue
    result.add(info.toMixAddress().valueOr(address))
