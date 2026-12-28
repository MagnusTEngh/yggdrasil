---
what: Why nightly backups go to pay-as-you-go cloud storage instead of Jottacloud
when: you change where backups are stored, or consider Jottacloud, Longhorn backups or a home machine for them
---

# Backups in a paid store

Every app instance's backup, friends' apps included, goes to one pay-as-you-go store with S3 support in the EU. Backblaze B2 is the first choice. Each app instance has its own encrypted backup and password, so the store cannot read anything and one app can be restored alone.

## Considered Options

- **Jottacloud Personal:** no extra bill, but it is [for personal use only](https://docs.jottacloud.com/en/articles/1359756-what-and-how-much-data-can-i-store-on-the-personal-subscription), and apps here are shared. It also needs a gateway in the cluster, whose login can break until a person renews it.
- **Jottacloud for the platform admin's apps, a store for friends' apps:** two ways to maintain, and it keeps the gateway.
- **Only a machine in the same home:** a fire or theft would take both copies. It remains an optional second copy.
- **Longhorn's own backups:** Longhorn [recommends three nodes](https://longhorn.io/docs/1.13.1/best-practices/), and there is one. Reconsider it when there are more always-on nodes.

## Consequences

- Storage costs [$6.95 per TB a month, with 10 GB free](https://www.backblaze.com/cloud-storage/pricing) (December 2026).
- The store's region [cannot be changed later](https://www.backblaze.com/docs/cloud-storage-data-regions), so the account must be created in the EU region.
- The cluster can hide old backups but not erase them. The store erases hidden data after 30 days, so a break-in cannot destroy the backups at once.
- Backups hold ordinary files and database dumps, not disk images. They can therefore be restored to any kind of storage later.
