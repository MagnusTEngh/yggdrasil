---
what: Why apps get storage volumes of a fixed size from OpenEBS LVM instead of plain folders on the disk
when: you set up storage on a node, change how storage limits work, or consider TopoLVM, ZFS or Longhorn
---

# Fixed-size volumes with OpenEBS LVM

Everyone's apps share one disk, and the simplest local storage [ignores size limits](https://github.com/rancher/local-path-provisioner#readme). One app could fill the disk and stop all the others. We use [OpenEBS LVM](https://github.com/openebs/lvm-localpv), where every app gets its own volume of a fixed size, so a full volume only hurts that app.

## Considered Options

- **Simple local storage with an alert:** the fewest parts, but the alert may come too late.
- **[TopoLVM](https://github.com/topolvm/topolvm):** works much the same way, but its documentation doesn't mention Talos. OpenEBS lists Talos as supported.
- **[OpenEBS ZFS](https://github.com/openebs/zfs-localpv):** also enforces sizes, but needs an extra Talos extension and usually more memory.
- **Longhorn:** already postponed until there are more always-on nodes.

## Consequences

- Space is reserved even when an app doesn't use it. Sharing unused space is possible, but then the disk can fill up for everyone again.
- Volumes can grow later. Making one smaller means restoring the app into a new volume.
- Part of the disk must be set aside when the machine is installed. Talos can [set this up itself](https://docs.siderolabs.com/talos/v1.15/configure-your-talos-cluster/storage-and-disk-management/lvm). Its examples use a separate disk, but the test cluster proves that it also works on [our single disk](../reference/machine-file.md#disk-layout).
- Volumes stay on one machine, as with any local storage. Backups hold files and not disk images, so moving to other storage is a normal restore.
