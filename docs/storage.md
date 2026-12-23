# Storage (Piraeus/LINSTOR)

Piraeus provides distributed storage via LINSTOR + DRBD, backed by the Talos nodes' local disks.

## Storage classes

| Class          | Pool          | Replicas | Nodes         | Use case                        |
|----------------|---------------|----------|---------------|---------------------------------|
| `piraeus`      | `file-thin`   | 2        | nuc-103/104   | Default — replicated app data   |
| `piraeus-scratch` | `file-thin` | 1      | nuc-103/104   | Throwaway — CI workspaces, RustFS, GreptimeDB |

- **`piraeus`**: File-backed thin provisioning on the nodes' SATA SSDs. 2 replicas across nuc-103 and nuc-104 via DRBD. No LVM needed — LINSTOR creates sparse files under `/var/lib/linstor-pool/` on the OS disk. Good for databases, app state, anything that needs redundancy.
- **`piraeus-hdd`** (LVM thin pool on nuc-102's HDD) was removed; `storage-pool-hdd.yaml` and
  `storage-class-hdd.yaml` are in git history. nuc-102 is back, but
  the HDD is now its system disk (see [Hardware](hardware.md)) and the old volume group was erased, so it has no pool.
  A bulk class would be a one-replica pool on that disk, with only one copy of the data: back up anything that
  can't be downloaded again.

## Volume snapshots

`infrastructure/controllers/snapshot-controller` (kube-system) installs the VolumeSnapshot CRDs and the
snapshot-controller; LINSTOR's csi-snapshotter sidecar takes the snapshots. `VolumeSnapshotClass` `piraeus`
(default, `deletionPolicy: Delete`) works because `file-thin` is a thin pool. Snapshots stay on the same nodes as the
volume, so they are not a backup.

## Pool configuration (GitOps)

The pool is declared as a `LinstorSatelliteConfiguration` CRD in `infrastructure/configs/piraeus/`:
- `storage-pool.yaml` — `file-thin` pool, applied to nodes with label `cluster.casasulgorgo.net/storage: local`

The node labels are set by Tofu via the Talos machine config.

`satellite-heap.yaml` caps the satellite JVM on the control plane (diskless tie-breaker) at `-Xmx256m`;
the image default is `-Xmx2G`.

`satellite-memory.yaml` gives every satellite a memory request near its real use (about 350Mi) and a limit at about twice that, so the scheduler counts it: an OOM restarts the satellite while DRBD, in the kernel, keeps serving.

## DRBD tuning

`linstor-cluster.yaml` sets DRBD options for every volume. They favour availability over write latency:

- **`ko-count: 20`** drops a peer that doesn't finish one write within 20 × 6 s = 2 min (default
  7 × 6 s = 42 s). Writes wait that long during a stall instead of the peer being dropped.
- **`c-min-rate: 4096`** (KiB/s) is the resync floor when DRBD sees other I/O on the disk. With the default
  (250) a 5 GiB volume took almost 6 hours to resync, and a pod can't start on a node whose copy is still syncing.

Why, from the 2026-12-02 incident: nuc-103's SSD stalled for ~42 s while CI and several rollouts ran on it.
Three volumes disconnected, Piraeus' ha-controller evicted their pods (pocket-id, radicle, birdnet-go), and
birdnet-go's volume needed a full resync before its new pod could mount it. Flux reported the Deployment
`InProgress` for the whole resync, then it recovered without restarts.

To see what a volume really runs with (defaults included), from the satellite on its node:

```bash
kubectl -n piraeus-datastore exec <linstor-satellite pod> -- drbdsetup show --show-defaults <pvc-…>
```

The audit log shows `ha-controller` creating `eviction`s, and `talosctl dmesg` the DRBD state changes
(`Remote failed to finish a request within …`, `Began resync … (will sync N KB)`).

## Useful LINSTOR commands

```bash
# All commands run inside the linstor-controller pod
alias linstor='kubectl exec -n piraeus-datastore deploy/linstor-controller -- linstor'

linstor storage-pool list              # Pool status per node
linstor volume list                    # All volumes and their locations
linstor resource list                  # DRBD resources and sync status
```

## Object storage (RustFS)

S3 for whatever wants buckets (Nix binary cache, backups, …): `apps/rustfs`, one RustFS pod on one 30Gi
`piraeus-scratch` PVC (`data-scratch`: one LINSTOR replica, thin, expandable in place). One replica because
both file-thin nodes have DRAM-less SSDs (Crucial BX500), and DRBD's synchronous second copy capped writes,
and the first full sync, at well under 1 MB/s. So RustFS only holds data that can be rebuilt: a bucket that
must survive losing a node needs its own replicated volume (or a second RustFS on `piraeus`). It's a plain Deployment, not the upstream
chart, which isn't published to a Helm repo and assumes distributed mode.

| Endpoint | For |
|---|---|
| `http://rustfs.rustfs.svc.cluster.local:9000` | S3 clients in the cluster. Add the client's namespace to `apps/rustfs/ciliumnetworkpolicy.yaml` |
| `https://s3.local.casasulgorgo.net` | S3 from the LAN (homelab-local Gateway, wildcard TLS) |
| `https://rustfs.local.casasulgorgo.net` | Web console, LAN only |

The root credentials (Secret `rustfs/rustfs-root`) are generated by tofu (`tofu/production/rustfs.tf`) and are for the
console and admin only; read them with `kubectl -n rustfs get secret rustfs-root`.
Buckets and clients live in tofu (`tofu/modules/rustfs`, provider `caberdo/rustfs` pinned to an exact
0.x version). Each client is a user with one policy scoped to its bucket. Its keys are generated in
`tofu/production/rustfs.tf` (add the client name to `rustfs_clients`) and reach the cluster as a Secret in the
client's namespace (the `secrets` list in `tofu/production/k8s.tf`) or through `flux-substitutions`. Current buckets:

| Bucket | Clients | Lifecycle |
|---|---|---|
| `nix-cache` | `nix-cache-read`, `nix-cache-write` (tekton-ci, [Nix cache](cicd.md#nix-cache)) | expire after 30 days |
| `nvd-mirror` | `nvd-mirror-write` (the `nvd-mirror` CronJob); anonymous read for vulnix in CI scans | none: the CronJob overwrites the feeds |
| `cnpg-backups` | `cnpg-backups-<app>`, each limited to its `<app>/` prefix ([Database backups](#database-backups)) | none: the CNPG plugin enforces retention |

Don't create buckets or keys in the console. Tofu can't see them.

## Database backups

Each app's CNPG cluster backs up to the `cnpg-backups` bucket on RustFS through CNPG's Barman Cloud plugin (`infrastructure/controllers/cnpg/release-barman-cloud.yaml`): a nightly base backup (`ScheduledBackup` `nightly`, 03:00 UTC for norish and 03:15 for bookorbit) plus every WAL segment as Postgres finishes it, which restores to any point in the last 7 days. The configuration is `apps/<app>/cnpg-backup.yaml` (`ObjectStore` `rustfs`) and the `plugins` section of `apps/<app>/cnpg-cluster.yaml`.

- **What it protects against**: a bad migration, a dropped table or a deleted Cluster. Losing the whole cluster isn't covered: the backups live inside it, and an off-site copy was judged not worth the cost for these apps.
- **WAL archiving is required**: CNPG only takes object-store backups from a cluster that archives WAL. It's also what makes point-in-time restores possible, at a cost of a few compressed segments a day for databases this size.
- **Retention is the plugin's, not the bucket's**: `retentionPolicy: "7d"` deletes old backups together with the WAL they need. A bucket lifecycle rule expiring objects by age would delete WAL a kept backup still depends on, and restores would break without any error until you needed one.
- **One user per app**: `cnpg-backups-<app>` may only read, write and delete under its own prefix, so a compromised database can't touch another app's backups. Delete is allowed because the plugin enforces retention itself.
- **RustFS's single replica is acceptable here**: losing RustFS's node loses the backup history, not the databases, which sit on replicated `piraeus` volumes; the next nightly starts a new chain.
- **A failing upload fills the database**: Postgres keeps every WAL segment it couldn't archive, and the app volumes are 2Gi. The archiving alert in [Observability](observability.md) exists to catch this early.

A new app's cluster needs its name in `cnpg_backup_apps` (`tofu/production/rustfs.tf`), which creates its user and its `cnpg-backups` Secret, then its own `cnpg-backup.yaml`, the `plugins` section, an egress rule to RustFS in its network policy, and its namespace in `apps/rustfs/ciliumnetworkpolicy.yaml`.
