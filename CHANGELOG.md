# Changelog

This file holds the notes for each release. The release workflow publishes the section for the tag it releases, and refuses a tag without one. Releases before 0.3.0 are described on their [GitHub release pages](https://github.com/jmojo-dev/sdm-proxy-cluster-kit/releases).

## 0.3.0

### Load balancer health check

`install` can turn on the worker's HTTP health check by setting `SDM_ORCHESTRATOR_PROBES`. The worker then answers `GET /liveness` with 200. A new install asks whether to turn it on, on port 9090, when you say the worker sits behind a load balancer. Every other run keeps the current setting without asking. Set `SDM_ORCHESTRATOR_PROBES=:9090` to turn it on for an existing worker or an unattended install, or `none` to turn it off.

- The install checks the port before it changes anything. The port must be 1024 to 65535, not the listen port, and free of other programs.
- After the worker starts, the install checks that `/liveness` answers 200 and warns if it doesn't.
- The final summary includes the health check port, and so do the firewall commands it prints when an active host firewall doesn't open that port.

The health check answers as soon as the worker process starts, before the worker has authenticated. A load balancer uses it to stop sending new connections to a worker that is shutting down for an update. It doesn't show that the worker is ready to serve. See [Load balancer health check](https://github.com/jmojo-dev/sdm-proxy-cluster-kit/blob/v0.3.0/README.md#load-balancer-health-check).

### Bridged proxy clusters

The kit installs standard proxy workers only. `install` now stops, before it collects any input, if `SDM_BRIDGE` is set in your shell, in a `/etc/sysconfig/sdm*` file, in a StrongDM unit or in a running worker. Installing over a bridge or a bridged proxy worker would drop or mishandle that setting and change the worker's role in the cluster. The error lists where the setting was found, and nothing on the host is changed.

`check` now names the worker's role: standard proxy worker, bridge worker or bridged proxy worker. For a bridge, it reads the startup line and the tunnel count in the bridge's `bridge monitor` log line. For a bridged proxy worker, it tests a direct TCP connection to the bridges, because the worker dials them directly and doesn't use `HTTPS_PROXY` for those connections. It also counts failed tunnel connections in the last hour.

When a bridge accepts a client but the TLS handshake stalls, `check` now says the bridge probably has no tunnels. A bridge holds each client for up to 30 seconds while it waits for one, so the old message, that something other than a worker was answering, was wrong for a bridge.

### Network path to a resource

`check` has a new section that tests the network path from the worker to resources you name, as `host:port` at a prompt or in `KIT_TARGETS`. It resolves the name, opens a TCP connection to each resolved address, up to eight, and reports the connect time. When a test fails, it names the likely cause: a name that doesn't resolve, refused, no answer within 5 seconds, no route, or only some addresses working. On port 22 it also reads the SSH server's greeting.

This is a network connectivity check only. It doesn't log in, use credentials or connect through StrongDM, so a pass means the network path is open and nothing more. `KIT_RDP_HOST` in the Delinea section now runs the same test.

### JSON report

`check --json` adds three fields to `report`. Each is always present.

| Field | Value |
| --- | --- |
| `worker_role` | `standard`, `bridge` or `bridged_proxy`; null when there is no worker to read |
| `health_check` | `{"address", "liveness"}`, where `liveness` is `ok`, `failed` or `not_checked`; null when `SDM_ORCHESTRATOR_PROBES` is unset |
| `resource_connectivity` | One entry per resource tested; `[]` when none |

The fields outside `report`, the exit codes and `meta.contract` (`"1"`) are unchanged.

### Fixes

- Some curl versions report a TLS handshake that stalls as "Connection timed out", the same words they use when TCP never connects. Amazon Linux 2023's curl 8.21 is one. On those hosts, `check` reported a load balancer that accepted the connection and then stalled as a firewall dropping traffic. It now tests TCP directly to tell the two apart.

### License

The kit now has a [license](https://github.com/jmojo-dev/sdm-proxy-cluster-kit/blob/v0.3.0/LICENSE). You may run unmodified releases by the documented installation methods and read the source. You may not modify, reuse or redistribute it without written permission. Support covers only unmodified releases run as documented.

### Upgrading

Run `install` again on each worker. It keeps your settings, and it restarts the worker only when a setting changes, such as turning on the health check with `SDM_ORCHESTRATOR_PROBES=:9090`. A restart drops the worker's active sessions.
