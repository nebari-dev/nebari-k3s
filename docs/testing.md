# Testing

The `Cluster run` workflow runs the playbook end to end on every pull request that touches the playbook, roles, variables or tests.

## What a run does

Each job boots KVM virtual machines on the GitHub runner, then:

1. Runs the playbook against them.
2. Verifies the cluster:
   - every node is `Ready` and named as in the inventory;
   - `node-name` and `node-ip` are pinned on every node;
   - a kernel setting given through `node_sysctls` is applied and persisted on every node;
   - node-group labels match the inventory groups;
   - a pod on every node can reach a pod on every other node, and service DNS resolves.
3. Runs the playbook a second time and verifies again.
4. Changes the OS hostname on the first server and the agents, restarts k3s, and checks that no new nodes appear.

## Scenarios

| Scenario | Machines | OS | Required |
|---|---|---|---|
| `single` | 1 server, 1 agent | Ubuntu 24.04 | yes |
| `ha` | 3 servers, 1 agent | Ubuntu 24.04 | yes |
| `single` | 1 server, 1 agent | Rocky 9 | no (experimental) |

Not covered yet: kube-vip, MetalLB, and upgrades of an existing cluster.

## Running it yourself

You need a Linux host with KVM, root access, `qemu-system-x86`, `qemu-utils` and `cloud-image-utils`.

```bash
SCENARIO=single OS=ubuntu tests/cluster/vms.sh up
ansible-playbook -i tests/cluster/inventory/hosts.ini playbook.yaml
tests/cluster/verify.sh cluster
tests/cluster/verify.sh rename
tests/cluster/vms.sh down
```

`vms.sh` creates a bridge (`192.168.56.0/24`), downloads the cloud image, and writes the inventory. `verify.sh diagnose` prints cluster state and k3s logs when something fails.

## Why virtual machines on one runner

The playbook installs k3s as a systemd service and configures kernel modules, sysctls and the host firewall. Containers standing in for machines skip most of that, so the test uses real virtual machines. GitHub's hosted Linux runners expose KVM, and one runner has enough memory for four small machines.

Putting every machine on one runner also keeps the test free of secrets, so it runs on pull requests from forks.

### One runner per node

Using a separate workflow job as each node would give every node a full runner. The obstacle is networking: hosted runners cannot accept inbound connections, and k3s needs each node to reach the others on TCP 6443 and 10250 and on UDP 8472 for the pod network.

That requires an overlay network joining the jobs, such as a WireGuard mesh from Tailscale or Cloudflare's WARP-to-WARP. Either would work in principle, with these costs:

- an account and an enrolment secret, which pull requests from forks cannot read;
- nodes that find each other at run time, so the inventory has to be assembled by a coordinating job;
- a third-party service in the path of every test run.

A plain Cloudflare Tunnel is not enough on its own: it publishes individual TCP services through Cloudflare, and does not give nodes the direct UDP path the pod network needs.

This becomes worth building when a scenario no longer fits on one runner, for example many agents or nodes that need a lot of memory.
