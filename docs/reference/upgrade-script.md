---
what: The script that upgrades Talos or Kubernetes, its options, what it refuses and what each error means
when: you upgrade Talos or Kubernetes, change the upgrade script, or an upgrade failed
---

# Upgrade Script

`scripts/upgrade.py` upgrades Talos or Kubernetes on a cluster with one machine. The platform admin runs it on their own computer, because [nothing in the cluster may control the machine](https://github.com/MagnusTEngh/yggdrasil/issues/26). The steps around it, such as warning people, are in the admin repo.

```bash
nix develop -c scripts/upgrade.py talos <version> --node <address> --save-to <folder>
nix develop -c scripts/upgrade.py kubernetes <version> --node <address> --save-to <folder>
```

`TALOSCONFIG` must point to the `talosconfig` that [`scripts/nodes.py`](machine-file.md#make-the-talos-settings) makes.

| Option | Meaning |
| --- | --- |
| `<version>` | The full version to upgrade to, such as `1.15.0`. |
| `--node` | The machine's address. |
| `--save-to` | Folder for the copy of the cluster's state. It can't be in a Git repo, because the copy contains every secret in the cluster. |
| `--schematic` | Only for Talos. The [Image Factory schematic](https://docs.siderolabs.com/talos/v1.15/learn-more/image-factory) to use, if it should change. Otherwise the machine keeps its own. |

## What it does

1. It refuses an older version, and one that skips a minor version. Talos only tests upgrades [between neighbouring minor versions](https://docs.siderolabs.com/talos/v1.15/configure-your-talos-cluster/lifecycle-management/upgrading-talos#supported-upgrade-paths).
2. It saves a copy of the cluster's state (etcd) to a new file in the folder. If that fails, it stops and nothing is upgraded.
3. It upgrades. For Talos, everything is offline while the machine restarts. For Kubernetes, the machine doesn't restart.
4. It checks that the machine runs the new version and that the cluster is healthy.

The copy of the state doesn't contain the apps' files or databases.

## Errors

| What you see | What it means |
| --- | --- |
| `skips a version` | Upgrade to the version it names first. |
| `nothing was upgraded` | The state could not be saved. The reason follows. |
| `the upgrade failed. The machine runs Talos <old version>` | The new version was not installed, or someone picked the old one in the start menu. |
| `but talosctl reported the error above` | The new version runs, but a step failed. A Kubernetes upgrade can be [started again](https://docs.siderolabs.com/kubernetes-guides/advanced-guides/upgrading-kubernetes) and continues where it stopped. |
| `the cluster is not healthy` | The new version runs, but something did not start within 10 minutes. The lines above name it. |
| `the machine does not answer` | The machine stayed silent. The new Talos version probably can't start, see below. |

## When the new Talos can't start

Talos doesn't always return to the old version by itself. A version that failed early in its start restarted again and again, or stopped without a message on the network. The old version stays on the disk:

1. Connect a screen and keyboard, and restart the machine. The start menu shows for five seconds.
2. Choose `Talos (v<old version>)` with the arrow keys and press Enter. **Don't choose a line with `Reset`**, because it erases the machine.
3. When the machine runs again, make the choice last. Otherwise the next restart starts the broken version:

    ```bash
    nix develop -c talosctl --nodes <address> --endpoints <address> rollback
    ```

The machine restarts once more, into the old version. `tests/cluster/upgrade.sh` tries exactly this.
