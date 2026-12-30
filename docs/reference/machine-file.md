---
what: Every option in a machine file, the command that makes Talos settings from it, and where private values go
when: you add, change or remove a machine, or change the Talos settings of a node
---

# Machine File

A machine file describes one machine: its hardware, wattage and labels. Save it as `nodes/<name>.yaml`. The file name becomes the machine's name in the cluster.

The machine's Talos settings, its labels and its row in the [node table](nodes.md) are all made from this file, so they always agree. The labels can't be set anywhere else.

## Example

```yaml
model: Example mini PC
cores: 4
memoryGB: 16
storageGB: 512
idleWatts: 8
maxWatts: 35
role: control-plane
availability: always-on
cost: low
installDisk: /dev/nvme0n1
```

## Options

All of them are required, and an unknown option is refused.

| Option | Meaning |
| --- | --- |
| `model` | What the machine is. Letters, numbers, spaces and `. , + ( ) / -`. |
| `cores` | Number of processor cores. |
| `memoryGB`, `storageGB` | Memory and storage in GB. |
| `idleWatts`, `maxWatts` | Power use when idle and at full load. |
| `role` | `control-plane` runs both the control plane and apps, so one machine is enough for a cluster. `worker` runs only apps. |
| `availability` | `always-on` or `on-demand`. An on-demand node must be a `worker`. |
| `cost` | What the machine costs to run compared with the others: `low`, `medium` or `high`. |
| `installDisk` | The disk Talos is installed on, such as `/dev/sda`. Names under `/dev/disk/by-id/` are refused, because they contain serial numbers. |

The machine gets the labels `yggdrasil/availability` and `yggdrasil/cost`.

## Where each setting goes

| Setting | Place |
| --- | --- |
| About one machine, safe to show | `nodes/<name>.yaml` |
| Talos settings for all machines | `nodes/shared/all.yaml`, when there are any |
| Talos settings for one role | `nodes/shared/control-plane.yaml` or `nodes/shared/worker.yaml` |
| The version of Kubernetes on every machine | `nodes/shared/versions.yaml` |
| The version of Talos on every machine | `talosctlVersion` in `flake.nix` |
| Addresses and secrets | `nodes/` in the admin repo |

The checks fail if an IP or MAC address, or any other kind of file, is in this repo's `nodes/` folder.

The folder with private values holds three files. Each may be encrypted with sops, and is then decrypted while the command runs:

| File | What it holds |
| --- | --- |
| `secrets.yaml` | The cluster's Talos secrets, made once with `talosctl gen secrets` |
| `cluster.yaml` | `endpoint`, the address of the Kubernetes API, such as `https://192.0.2.7:6443` |
| `<name>.yaml` | A [Talos patch](https://docs.siderolabs.com/talos/v1.15/configure-your-talos-cluster/system-configuration/patching) with the machine's own addresses |

`tests/cluster/admin-repo/nodes/` is an example with fake values.

## Make the Talos settings

```bash
nix develop -c scripts/nodes.py settings nodes/<name>.yaml \
  --private <folder with private values> --output <folder>
```

This writes `<name>.yaml`, which is ready for `talosctl apply-config`, and `talosconfig`, which gives `talosctl` access to the machine. Both contain secrets, so the command refuses a folder inside a Git repo. Delete them after use and make them again when needed.

`--patch <file>` adds one more Talos patch. The test cluster uses it to install Cilium.

!!! warning "Not used on a real machine yet"
    Only the test cluster has been started this way. The settings turn off Talos's own network, so a real machine also needs Cilium before it can run apps, with the values in `tests/cluster/cilium-values.yaml`.

## Update the node table

The `node-table` hook writes the table on every commit, and the check on pull requests fails if the table and the files differ. To update it by hand:

```bash
nix develop -c prek run -a node-table
```
