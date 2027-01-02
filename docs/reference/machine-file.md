---
what: Every option in a machine file, the command that makes Talos settings from it, where private values go, and how the disk is divided
when: you add, change or remove a machine, install Talos, or change the Talos settings of a node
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
| Talos settings for all machines | `nodes/shared/all.yaml` |
| Talos settings for one role | `nodes/shared/control-plane.yaml` or `nodes/shared/worker.yaml` |
| The version of Kubernetes on every machine | `nodes/shared/versions.yaml` |
| What is added to Talos on every machine | `schematic` in `nodes/shared/versions.yaml` |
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

## Disk layout

A machine that runs the control plane also holds the apps' storage, on the same disk as Talos. `nodes/shared/control-plane.yaml` divides that disk when Talos is installed:

| Part | Size | What it holds |
| --- | --- | --- |
| Talos's own small partitions | About 2 GB | Talos and its settings |
| `EPHEMERAL` | At most 20% of the disk | Downloaded images, logs and the cluster's own state |
| `r-apps` | The rest, at least 10 GiB | The apps' files, as the LVM volume group `apps` |

On a 512 GB disk that is about 100 GB for the cluster and 400 GB for apps. Inside `apps`, [OpenEBS LVM](../adr/0004-fixed-size-volumes-with-lvm.md) makes one volume of a fixed size for each folder that an app saves.

!!! warning "Choose the sizes before you install Talos"
    Talos divides the disk only once. Changing the 20% later means erasing the disk, installing again and restoring every app from its backup.

To check a machine after installing it, look for `r-apps` with the phase `ready`, and for the group `apps` with most of its space free:

```bash
talosctl --nodes <address> get volumestatus
talosctl --nodes <address> get vgs
```

A `worker` gets no storage for apps, because it may be an on-demand node, and those hold none.

## The sandbox

Apps run in [a sandbox](app-rules.md#the-sandbox), gVisor, which isn't part of Talos. Two things in `nodes/shared/` bring it to every machine:

- **`schematic`** in `versions.yaml` picks a Talos that has gVisor added. It is the ID that [Image Factory](https://docs.siderolabs.com/talos/v1.15/platform-specific-installations/boot-assets) gives to a list of additions. Upgrades keep the additions.
- **`user.max_user_namespaces`** in `all.yaml` loosens a setting, because [gVisor needs it](https://github.com/siderolabs/extensions/tree/release-1.15/container-runtime/gvisor).

!!! warning "What the loosened setting means"
    Talos normally forbids user namespaces, which let a program act as root in a small world of its own. Mistakes in Linux have let programs break out that way. Here, an app still can't make one: an app in the sandbox never reaches Linux itself, and for an app outside it, the cluster insists on `seccompProfile: RuntimeDefault`, which [blocks them](https://github.com/containerd/containerd/blob/main/contrib/seccomp/seccomp_default.go). What can are the platform parts that `infrastructure/apps/refuse-unsafe.yaml` leaves alone.

To add something else to Talos, send the whole list to Image Factory. It answers with the new ID:

```bash
curl --data-binary @- https://factory.talos.dev/schematics <<'YAML'
customization:
  systemExtensions:
    officialExtensions:
      - siderolabs/gvisor
YAML
```

Put the ID in `versions.yaml`, and change the list in `tests/nodes/test_nodes.py`. A machine that is already installed gets it with the [upgrade script](upgrade-script.md) and `--schematic <ID>`.

To check a machine, look for `gvisor` in the list that this prints:

```bash
talosctl --nodes <address> get extensions
```

## Update the node table

The `node-table` hook writes the table on every commit, and the check on pull requests fails if the table and the files differ. To update it by hand:

```bash
nix develop -c prek run -a node-table
```
