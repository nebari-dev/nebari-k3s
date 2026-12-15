# nebari-k3s

Ansible playbook that turns a set of Linux machines into a [k3s](https://k3s.io) cluster ready to host Nebari.

It prepares each machine, installs k3s servers and agents, and labels the nodes for Nebari's node groups. It does not install Nebari itself.

## What you need

- **Control machine:** `ansible-core` and the collections in `requirements.yml`.
- **Target machines:** Ubuntu/Debian or a RHEL-family distribution, reachable over SSH by a user with passwordless `sudo`.
- **Control plane size:** one server, or an odd number (three or more) for high availability.

```bash
pip install ansible-core
ansible-galaxy collection install -r requirements.yml
```

## Quick start

1. Write an inventory. The names you give the hosts become the Kubernetes node names.

   ```ini
   [master]
   server-1 ansible_host=192.0.2.11

   [node]
   agent-1 ansible_host=192.0.2.21
   agent-2 ansible_host=192.0.2.22

   [k3s_cluster:children]
   master
   node

   # Nebari node groups (see "Node labels" below)
   [general]
   server-1

   [user]
   agent-1

   [worker]
   agent-1
   agent-2
   ```

2. Put your settings in a `group_vars/k3s_cluster.yaml` next to the inventory. Settings there take precedence over the `group_vars/all.yaml` in this repository, which holds Vagrant-oriented defaults.

   ```yaml
   ansible_user: deploy
   k3s_version: v1.36.7+k3s1
   k3s_token: "<a long alphanumeric secret>"
   flannel_iface: eth0            # the interface that carries cluster traffic
   apiserver_endpoint: 192.0.2.11 # first server's address, or the kube-vip address
   ```

3. Run the playbook.

   ```bash
   ansible-playbook -i path/to/hosts.ini playbook.yaml
   ```

## Settings

| Variable | Default | Meaning |
|---|---|---|
| `k3s_version` | `v1.30.2+k3s2` | k3s release to install on servers and agents |
| `k3s_token` | placeholder | Shared secret that servers and agents join with. Always override it |
| `flannel_iface` | `eth1` | Network interface for pod traffic |
| `apiserver_endpoint` | `192.168.10.222` | Address agents use to reach the API. The first server's address, or the kube-vip address |
| `extra_server_args` | see `group_vars/all.yaml` | Extra arguments for `k3s server` |
| `extra_agent_args` | `--flannel-iface=<flannel_iface>` | Extra arguments for `k3s agent` |
| `k3s_pin_node_identity` | `true` | Pin each node's name and IP (see below) |
| `k3s_node_name` | inventory hostname | Node name to pin |
| `k3s_node_ip` | empty | Node IP to pin. Empty means the IPv4 address on `flannel_iface` |
| `node_sysctls` | `{}` | Extra kernel settings to apply on every node (see below) |
| `install_kube_vip` | `false` | Deploy kube-vip for a floating control-plane address |
| `install_metallb` | `false` | Deploy MetalLB for `LoadBalancer` services |
| `metal_lb_ip_range` | `192.168.10.191-192.168.10.199` | Address range MetalLB hands out |
| `install_k9s` | `false` | Install the k9s terminal UI on the first server |

The default `extra_server_args` disable Traefik and k3s's built-in service load balancer. If you leave MetalLB off and still want `LoadBalancer` services, override `extra_server_args` without `--disable servicelb`.

## Node identity

k3s names a node after the machine's hostname. If the hostname changes later (for example from a short name to a fully qualified one), the next k3s start registers the machine as a new node. The original node goes `NotReady`, and its labels and volumes are stranded.

To prevent that, the playbook writes `node-name` and `node-ip` to `/etc/rancher/k3s/config.yaml` before installing k3s. The node name is the inventory hostname unless you set `k3s_node_name`.

On a cluster that already exists, the playbook refuses to pin a name that matches none of the machine's hostnames, because that would cause the re-registration it is meant to prevent. Set `k3s_node_name` per host to the name shown by `kubectl get nodes`, or set `k3s_pin_node_identity: false`.

## Kernel settings

`node_sysctls` is a map of kernel settings to apply on every node. The playbook writes them to `/etc/sysctl.d/90-nebari-k3s.conf`, loads them before installing k3s, and fails if a value does not take effect. Nothing is written while the map is empty.

```yaml
node_sysctls:
  fs.inotify.max_user_instances: 1024
```

Emptying the map removes the file on the next run. Values already loaded stay until you set them back or reboot.

### Containers that cannot signal their own processes (Ubuntu, AppArmor)

On Ubuntu hosts where `kernel.apparmor_restrict_unprivileged_unconfined` is `1`, containers can end up running under the AppArmor label `cri-containerd.apparmor.d//&unconfined`. Processes with that label are denied signals to each other, even inside one container. Workloads that rely on such signals fail in ways that do not point at the host: PostgreSQL stops accepting connections ("too many clients already"), and images that start through `gosu` hang at startup and are restarted over and over.

To confirm, look for denied signals in the kernel log on the node:

```bash
journalctl -k | grep 'apparmor="DENIED" operation="signal"'
```

Turning the restriction off lets containers run under the plain profile again:

```yaml
node_sysctls:
  kernel.apparmor_restrict_unprivileged_unconfined: 0
```

This is a trade-off, not a free fix. The setting is a hardening measure that stops an unprivileged process without an AppArmor profile from switching itself to a more permissive one, and security benchmarks such as CIS expect it to be on. Ubuntu's separate restriction on unprivileged user namespaces (`kernel.apparmor_restrict_unprivileged_userns`) is not affected.

On a cluster that is already running, containers keep the label they started with. Recreate the affected pods after the setting changes.

## Node labels

Every inventory group a host belongs to, other than `all`, `ungrouped`, `k3s_cluster`, `master` and `node`, becomes a label `node-role.nebari.io/<group>=true` on that node. A host can be in several groups. To reapply labels without reinstalling anything:

```bash
ansible-playbook -i path/to/hosts.ini playbook.yaml --tags labels
```

## High availability

With more than one host under `[master]`, the first one initializes the cluster with embedded etcd and the others join it. Set `install_kube_vip: true` and point `apiserver_endpoint` at a free address to give the control plane a floating address; `kube_vip_interface` names the interface that carries it.

## Getting the kubeconfig

After a run, the playbook leaves a `.env` file in this directory describing the first server. `make kubeconfig-sync` uses it to copy the cluster's kubeconfig and merge it into `~/.kube/config`, keeping a backup of the previous file.

## Testing

CI builds real clusters on virtual machines and checks them on every pull request. See [docs/testing.md](docs/testing.md) for what is covered and how to run it yourself.
