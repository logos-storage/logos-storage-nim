# NAT port-opened scenario

## Scenario

A node behind a NAT is `NotReachable`. The user opens the port on the router and asks the node to test its reachability again. The node must become `Reachable`.

## Topology

```
node B ──── lan ──── router (NAT) ──── wan ──── bootstrap A
```

- **bootstrap A** — public node on the wan, runs the relay + autonat server.
- **router** — starts as in [not-reachable](../not-reachable/README.md), without any inbound forward. During the test, `open-port.sh` forwards B's TCP listen port (8070).
- **node B** — `nat=auto`, on the lan, default route through the router. It runs AutoNAT every 60s.

## Run

Every NAT scenario:

```bash
make testNatIntegration
```

Just this one — same `STORAGE_INTEGRATION_TEST_INCLUDES` filter as testIntegration, with the test file path:

```bash
make testNatIntegration \
  STORAGE_INTEGRATION_TEST_INCLUDES=tests/integration/nat/port-opened/testportopened.nim
```

Builds the shared image and brings the compose topology up and down.

Rootless, but needs the host netfilter modules — if the router fails on iptables: `sudo modprobe iptable_nat nf_conntrack`.

## Expected result

B is first `NotReachable` and announces a circuit (relay) address. After the port is opened and `POST /nat/recheck` is called, B becomes `Reachable`.

Per-run container logs (router, bootstrap, node) are written before teardown to `tests/integration/logs/<timestamp>__NAT_port_opened/<test>/<service>.log`.
