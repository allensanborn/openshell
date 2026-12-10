# OpenShell Node (`openshell-node`)

`openshell-node` is a Linux host daemon that runs isolated OpenShell sandboxes
directly on worker nodes for the in-process node scheduler
(`openshell-node-scheduler`).

Instead of creating one Kubernetes Pod per sandbox, the gateway schedules
sandboxes over mTLS to `openshell-node` DaemonSet peers discovered through
Kubernetes `EndpointSlice` objects, with zero per-sandbox Kubernetes API writes
on create or delete.

![OpenShell node architecture](../../docs/images/openshell-node-architecture.svg)

## Firecracker runtime

`openshell-node` delegates sandbox isolation to a pluggable `NodeBackend`
interface (`openshell-node-backend-interface`). Firecracker (`v1.17.0`) is the
implemented runtime today, running each sandbox in its own microVM:

- **Guest boot and storage**: Each microVM boots a pinned Linux 6.18
  uncompressed kernel (`crates/openshell-node-backend-firecracker/guest/kernel/`)
  with three virtio block drives: a cached read-only OCI rootfs image, a
  per-sandbox writable ext4 overlay (`data.ext4`, preserved across stop/start
  and deleted on delete), and a framed `OSNDBT01` config drive carrying launch
  identity and supervisor routing parameters. Static musl
  `openshell-node-vm-init` runs as guest PID 1, assembles the overlay rootfs,
  configures guest networking, and execs stock `openshell-sandbox`.
- **Jailer vs direct mode**: Production deployments use Firecracker `jailer`
  mode (`node.firecracker.processMode: jailer`). Each microVM runs in its own
  chroot and cgroup v2 hierarchy under a unique host UID/GID allocated from
  `node.firecracker.jailer.idRangeStart` (`idCount` IDs), so one VMM cannot
  access another sandbox's writable disk or config drive. Local `kind`
  development uses `direct` mode to avoid nested cgroup setup.
- **Graceful stop and crash adoption**: `sandbox stop` connects from the host
  to guest PID 1 over Firecracker's host-only vsock `CONNECT` transport, sends
  `shutdown`, waits for the workload to exit and `syncfs` to flush `data.ext4`,
  and then terminates the VMM. `openshell-node` journals every launch and
  re-adopts live Firecracker processes by PID and start ticks across DaemonSet
  restarts.
- **Network fencing and attestation**: Each microVM gets a disjoint `/30`
  point-to-point TAP link and an nftables fence that drops all direct egress
  and permits only guest-initiated TCP to the allowlisted shared supervisor
  ClusterIP. Startup runs a behavioral self-test (`node.network.startupSelftest`)
  and a background loop verifies live rules. Before binding a sandbox generation
  to the shared supervisor, the scheduler verifies the node's
  `openshell.firecracker.fence.v1` evidence payload.

## Local development (`kind`)

### Prerequisites

Linux host with:

- `/dev/kvm` and `/dev/net/tun`
- Docker, `kind`, `kubectl`, `helm`, `mise`, `openssl`
- Kernel build tools (`flex`, `bison`, `bc`, `libelf-dev`, `libssl-dev`, `gcc`)
  on the first run to build and cache the pinned guest kernel

### Start, deploy, and connect

Create the `kind` cluster, build/cache the pinned guest kernel under
`.work/guest-kernel/`, and provision ephemeral node-control mTLS Secrets:

```shell
mise run node:dev:up
```

Build `openshell/gateway`, `openshell/supervisor`, and `openshell/node` from
this checkout, load them into `kind`, and install `deploy/helm/openshell-node`
(with Firecracker in `direct` mode and plaintext gateway listener):

```shell
mise run node:dev:deploy
```

Check DaemonSet and pod readiness, then port-forward the gateway (defaults to
`127.0.0.1:8080`):

```shell
mise run node:dev:smoke
mise run node:dev:proxy
```

In another terminal, register the dev gateway and launch a Firecracker sandbox:

```shell
openshell gateway add http://127.0.0.1:8080 --name node-dev --local
openshell sandbox create --gateway node-dev --name smoke-vm
openshell sandbox list --gateway node-dev
openshell sandbox delete smoke-vm --gateway node-dev
```

Optional environment overrides for `mise run node:dev:*`:

| Variable | Default | Purpose |
|---|---|---|
| `OPENSHELL_NODE_KIND_CLUSTER` | `openshell-node-dev` | `kind` cluster name |
| `OPENSHELL_NODE_NAMESPACE` | `openshell` | Kubernetes namespace |
| `OPENSHELL_NODE_RELEASE` | `openshell` | Helm release name |
| `IMAGE_TAG` | `dev` | Local Docker image tag |
| `SUPERVISOR_CLUSTER_IP` | `10.96.239.10` | Fixed supervisor Service ClusterIP |
| `GATEWAY_LOCAL_PORT` | `8080` | Local port for `node:dev:proxy` |

Tear down the cluster when done:

```shell
mise run node:dev:down
```

## Deploying to a remote Kubernetes cluster

Use the opt-in umbrella chart
[`deploy/helm/openshell-node`](../../deploy/helm/openshell-node) (see its
README for all chart values and
[`docs/how-it-works/gateways/configuration.mdx`](../../docs/how-it-works/gateways/configuration.mdx)
for gateway TOML options).

### 1. Prepare worker nodes and the guest kernel

Target Linux worker nodes need `/dev/kvm`, `/dev/net/tun`, `nftables`, cgroup
v2, and an unused UID/GID block matching `node.firecracker.jailer.idRangeStart`
and `idCount` (defaults: `200000` with `4096` IDs). Label (and optionally
taint) dedicated VM worker nodes:

```shell
kubectl label node <node-name> openshell.ai/node-runtime=firecracker
```

Build the pinned uncompressed guest kernel (`vmlinux` / `Image`, verified
against `guest/kernel/kernel.sha256`):

```shell
crates/openshell-node-backend-firecracker/guest/kernel/build-kernel.sh
```

Distribute the built kernel to `/opt/openshell-node/guest/vmlinux` on each
worker node (configured via `node.hostKernelPath`) or bake it into a derived
`openshell-node` image. Before admitting workloads, you can qualify a host with
a single capability-probe microVM:

```shell
openshell-node qualify \
  --firecracker /usr/local/bin/firecracker \
  --kernel /opt/openshell-node/guest/vmlinux \
  --init /opt/openshell-node/guest/openshell-node-vm-init \
  --sandbox /opt/openshell-node/guest/openshell-sandbox \
  --state-dir /tmp/openshell-qualify \
  --image alpine:3.20
```

### 2. Build and push images

Build and push the `gateway`, `supervisor`, and `node` images to a registry
reachable by the remote cluster (`DOCKER_PUSH=1` pushes directly via Buildx):

```shell
IMAGE_REGISTRY=ghcr.io/<org>/openshell IMAGE_TAG=<tag> DOCKER_PUSH=1 mise run docker:build:gateway
IMAGE_REGISTRY=ghcr.io/<org>/openshell IMAGE_TAG=<tag> DOCKER_PUSH=1 mise run docker:build:supervisor
IMAGE_REGISTRY=ghcr.io/<org>/openshell IMAGE_TAG=<tag> DOCKER_PUSH=1 mise run docker:build:node
```

### 3. Provision node-control mTLS Secrets

`openshell-node` and the gateway scheduler authenticate using a dedicated
node-control CA and verify peer DNS SANs (`openshell-node` and
`openshell-gateway`). Both processes watch and reload rotated PEM files
automatically.

Create the Secrets in your release namespace (replace with cert-manager or your
cluster PKI for production rotation):

```shell
NAMESPACE=openshell
mkdir -p .work/node-tls

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout .work/node-tls/ca.key -out .work/node-tls/ca.crt -days 365 \
  -subj "/CN=openshell-node-ca"

openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout .work/node-tls/server.key -out .work/node-tls/server.csr \
  -subj "/CN=openshell-node"
openssl x509 -req -in .work/node-tls/server.csr \
  -CA .work/node-tls/ca.crt -CAkey .work/node-tls/ca.key -CAcreateserial \
  -out .work/node-tls/server.crt -days 365 \
  -extfile <(printf "subjectAltName=DNS:openshell-node\nextendedKeyUsage=serverAuth\n")

openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout .work/node-tls/client.key -out .work/node-tls/client.csr \
  -subj "/CN=openshell-gateway"
openssl x509 -req -in .work/node-tls/client.csr \
  -CA .work/node-tls/ca.crt -CAkey .work/node-tls/ca.key -CAcreateserial \
  -out .work/node-tls/client.crt -days 365 \
  -extfile <(printf "subjectAltName=DNS:openshell-gateway\nextendedKeyUsage=clientAuth\n")

kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "${NAMESPACE}" create secret generic openshell-node-server-tls \
  --from-file=tls.crt=.work/node-tls/server.crt \
  --from-file=tls.key=.work/node-tls/server.key \
  --from-file=ca.crt=.work/node-tls/ca.crt
kubectl -n "${NAMESPACE}" create secret generic openshell-node-client-tls \
  --from-file=tls.crt=.work/node-tls/client.crt \
  --from-file=tls.key=.work/node-tls/client.key \
  --from-file=ca.crt=.work/node-tls/ca.crt
```

### 4. Install the Helm umbrella chart

Pick a free IPv4 address inside your cluster's Service CIDR for
`supervisor.clusterIP` and set it identically in all three places below. Save a
values file (for example `values-remote.yaml`):

```yaml
supervisor:
  clusterIP: "10.96.239.10"

node:
  image:
    registry: "ghcr.io"
    repository: "<org>/openshell/node"
    tag: "<tag>"
  hostKernelPath: "/opt/openshell-node/guest/vmlinux"
  nodeSelector:
    openshell.ai/node-runtime: "firecracker"
  firecracker:
    processMode: "jailer"

openshell:
  server:
    image:
      registry: "ghcr.io"
      repository: "<org>/openshell/gateway"
      tag: "<tag>"
  supervisor:
    replicas: 2
    image:
      registry: "ghcr.io"
      repository: "<org>/openshell/supervisor"
      tag: "<tag>"
    service:
      clusterIP: "10.96.239.10"
  gatewayConfig:
    openshell.drivers.kubernetes:
      node:
        supervisor_endpoints:
          - "10.96.239.10:7443"
```

Build chart dependencies and install:

```shell
helm dependency build deploy/helm/openshell-node
helm upgrade --install openshell deploy/helm/openshell-node \
  --namespace openshell \
  --create-namespace \
  -f values-remote.yaml \
  --wait --timeout 5m
```

### 5. Verify and diagnose

```shell
kubectl -n openshell rollout status daemonset/openshell-node
kubectl -n openshell get pods -o wide
kubectl -n openshell exec daemonset/openshell-node -- \
  openshell-node check-config --config /etc/openshell-node/node.toml
kubectl -n openshell exec daemonset/openshell-node -- \
  openshell-node fence-selftest --config /etc/openshell-node/node.toml
```

## Running tests

`openshell-node` disk tests invoke `mkfs.ext4` and `debugfs`, which are usually
in `/usr/sbin`:

```shell
PATH="/usr/sbin:/sbin:$PATH" cargo test \
  -p openshell-node-common \
  -p openshell-node-proto \
  -p openshell-node-backend-interface \
  -p openshell-node-backend-firecracker \
  -p openshell-node-vm-init \
  -p openshell-node \
  -p openshell-node-scheduler

cargo test -p openshell-server --lib -- storage_proto sandbox_placement
cargo test -p openshell-driver-kubernetes --lib -- node_discovery node_scheduler_validation
mise run helm:lint
mise run helm:test
mise run rust:deny:policy
```
