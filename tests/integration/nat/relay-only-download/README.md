# NAT relay-only download scenario

## Scenario

Two nodes are each behind their **own** NAT, and router2 drops all traffic to and
from router1, so DCUtR can never open a direct connection. Both are
`NotReachable` and take a relay reservation on A. D downloads a 1 MiB file from
B, and the whole transfer goes through the relay.

**Why this test exists.** nim-libp2p relays limit every relayed connection by
default: 128 KiB of data in total and 120 s (`Relay.new()` defaults). The limit
counts all bytes sent over the connection's whole life, not per message. With
those defaults, block exchange between two nodes that can only reach each other
through a relay moved 0 bytes: the first response went over the limit, the relay
reset the connection, the downloader found the seeder again through discovery,
dialed its `/p2p-circuit` address and failed the same way, forever. Our relay
servers therefore run with no limits (`Relay.new(limitDuration = 0, limitData = 0)`).
If this is reverted this test with the 1MiB file will fail.

## Topology

```
node B ── lan1 ── router1 (NAT) ──┐
                                  ├── wan ── bootstrap A (relay + autonat)
node D ── lan2 ── router2 (NAT) ──┘
                  drops router1
```

- **bootstrap A** — public node on the wan, autonat + relay server.
- **router1** — `lan -> wan` masquerade, *no* inbound forward.
- **router2** — same as router1, and drops everything to and from router1's wan IP.
- **node B** — behind router1, NotReachable, uploads the file.
- **node D** — behind router2, NotReachable, downloads from B through the relay.

## Run

```bash
make testNatIntegration \
  STORAGE_INTEGRATION_TEST_INCLUDES=tests/integration/nat/relay-only-download/testrelayonlydownload.nim
```

Rootless, but needs the host netfilter modules — if a router fails on iptables:
`sudo modprobe iptable_nat nf_conntrack`.

## Expected result

Both nodes are `NotReachable`. D downloads the 1 MiB file from B within 3 minutes
and gets the same content back. D's connection to B is still relayed
(`connections[].direct == false` for B's peerId).

Per-run container logs (router1, router2, bootstrap, node, peer) are written before
teardown to `tests/integration/logs/<timestamp>__NAT_relay-only_download/<test>/<service>.log`.
