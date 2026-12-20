# Imaging In-Cluster Backup & Restore

`InClusterBackup` and `InClusterRestore` back up and restore an Imaging instance **inside the cluster**: the backup is stored in the cluster itself, on dedicated volumes of the namespace. They are designed for large instances, and mainly for taking a backup before an upgrade and rolling back if the upgrade fails. `InClusterBackupReport` describes the backup present in a namespace and checks it. `InClusterBackupCleanup` removes the backup once the upgrade is validated.

The scripts are in the `in-cluster-backup` folder of the chart:

```
in-cluster-backup/
  InClusterBackup.sh  / .bat         backup (stops the instance)
  InClusterRestore.sh / .bat         restore (stops the instance)
  InClusterBackupReport.sh / .bat    report on the backup present (read only, the instance keeps running)
  InClusterBackupCleanup.sh / .bat   removes the backup
  lib/                               shared code: lib.sh, lib.ps1 and the PowerShell scripts run by the .bat files
    jobs/                            scripts run inside the cluster by the Jobs
```

Each script exists in two versions, with the same options and the same behavior:
- `.sh` for Linux, macOS, Git Bash or WSL (bash and `kubectl`);
- `.bat` for Windows (`kubectl` and Windows PowerShell 5.1 or later, present on every Windows; the logic is in `lib\*.ps1`).

The examples below use the `.sh` names, run from the `in-cluster-backup` folder.

---

## 1. Principle

```
InClusterBackup.sh
  ├─ stops the instance (except console-postgres, which serves pg_dump)
  ├─ starts one Job per component, in parallel, each writing to its own backup volume:
  │    postgres    -> imaging-backup-postgres     pg_dump of every database, and the roles
  │    neo4j       -> imaging-backup-neo4j        neo4j-admin database dump of every database
  │    shared      -> imaging-backup-shared       pvc-shared-datadir (16 tar archives written in parallel)
  │    castdir-<n> -> imaging-backup-castdir-<n>  castdir-console-analysis-node-core-<n> (--castdir)
  ├─ restarts the instance with its original replicas
  └─ checks the backup while the instance runs: every file is read back from the backup volumes
     and compared with its checksum (--no-verify to skip)
```

The databases are **dumped** by default (logical backup: `pg_dump`, `neo4j-admin database dump`). With `--physical`, their data files are copied instead, the databases being stopped like the rest of the instance: the backup is larger and slower to write, but the restore of a large postgres database is much faster, since no index is rebuilt. See [Logical or physical backup of the databases](#logical-or-physical-backup-of-the-databases).

- **Only `kubectl` is used on the client side**: it creates the Jobs and polls their status. No data goes through the API server, so the duration of the backup does not depend on the network between the client and the cluster.
- **Jobs use the images of the instance**: `init-util` for the volume copies (`tar`, `sha256sum`), the Neo4j image of `viewer-neo4j-core` for the Neo4j dumps (so `neo4j-admin` always matches the store) and the image of `console-postgres` for the postgres dumps (so `pg_dump` / `pg_restore` always match the server: a `pg_dump` older than the server refuses to run). With `--physical`, every volume is copied by `init-util`.
- **Job pods are scheduled like the workloads they back up**: they copy the tolerations, node selector, node affinity, image pull secrets and service account of the workload. They run as non-root with a read-only root filesystem and the `RuntimeDefault` seccomp profile, which is compatible with the `restricted` Pod Security Standard. They use the UID and fsGroup of the workload whose data they read (on Kubernetes, by default those of the images: postgres `999`, Neo4j `7474`, analysis node `10001`; on OpenShift, see [Limitations](#8-limitations)), so that the source volumes are never re-owned and the restored files get the owner the workload expects (postgres refuses to start on a data directory it does not own).
- **One backup volume per component**: a disk volume (RWO) is zonal and can only be attached to one node. Separate volumes let each Job run in the zone of the volume it backs up, and let the Jobs run in parallel.
- **No checksum work while the instance is stopped**: the checksums of the archives and of the Neo4j dumps are computed in the same pass as their writing, and verified in the same pass as their restore. The backup is checked once it is written, after the instance has restarted. See [Integrity checks](#integrity-checks).
- **A namespace holds one backup, and only one**: each backup volume holds the backup of its component, and a new backup replaces the previous one. This fits the purpose of the scripts, which is to be able to return to the state just before an upgrade. To keep a backup, do not take a new one: see [One backup per namespace](#one-backup-per-namespace). The backup volumes are not part of the Helm release, so `helm upgrade`, `helm rollback` and `helm uninstall` do not touch them. Their PersistentVolume is set to `reclaimPolicy: Retain`.

### Content of a backup volume

```
/data/          backup files: globals.sql + db-<database>/ (postgres) | <database>.dump + server_id (Neo4j) | dirs.tar + files-NN.tar + excludes.txt (volumes, and databases with --physical)
/FILES          size and path of every file of data/ (cheap completeness check)
/SHA256SUMS     checksum of every file of data/
/MANIFEST       backup id, date, image, size, versions, databases
/COMPLETE       backup id, written last; a volume without it holds no usable backup
/VERIFIED       backup id and date of the check after the backup
```

A volume is saved as 16 tar archives written in parallel: `dirs.tar` holds the directories (modes, times, empty directories), and the other entries are dealt round-robin between `files-00.tar` ... `files-15.tar`. On a network file system (NFS, EFS, Azure Files), each file created or read costs round trips to the server: a single `tar` spends its time waiting on that latency, which parallel archives overlap. On NFS, extracting 20,000 small files took 113 s with a single archive and 25 s with 16. Hard links are stored as plain files, since a link and its target can land in different archives.

The backup itself (id, status, components, mode of the databases, images, Helm release and revision) is described in the configmap `imaging-backup-info`. Its status is `verified` (complete and checked), `complete` (not checked: `--no-verify`), `check_failed` (not usable) or `failed`. The Helm values of the release are saved in the secret `imaging-backup-helm`: they are only needed when `helm rollback` is no longer possible (revision purged from the Helm history, release uninstalled), to reinstall the version of the backup with its chart.

### Integrity checks

Every file of a backup has a SHA-256 checksum. On large instances, reading the data again takes hours (about 6 hours per terabyte at 45 MB/s, the throughput measured on 100 GiB cloud disks). The checks are therefore organized so that **none of them re-reads the data while the instance is stopped**:

| When | What | Instance |
|---|---|---|
| Backup | Archives and Neo4j dumps: checksum computed while they are written (`tee`), no second read. The postgres dump is written by `pg_dump` itself: its checksums are computed by the check below. | stopped |
| Check after the backup | Every file is read back from the backup volumes and compared with its checksum (postgres dump: checksums computed). Status `verified`, marker `VERIFIED`. Skipped with `--no-verify`. | **running** |
| Before a restore | Cheap checks of every component: `COMPLETE` marker, backup id, every file present with its size. Checksums of the postgres dump (`pg_restore` reads its own files, they cannot be verified while restored; not needed for a `--physical` backup). With `--verify`: checksums of every file. | **running** |
| Restore | Archives and Neo4j dumps: checksum verified in the same pass as their extraction / load. A mismatch makes the restore fail. | stopped |
| `InClusterBackupReport --verify` | Checksums of every file, on demand. | **running** |

The backup is thus verified once, right after it is written, when there is time. The restore stays as fast as reading the backup once. The remaining risk is a disk error that corrupts the backup between the check and the restore: it would then be detected during the restore, after part of the data has been overwritten (the restore fails and the instance stays stopped). To exclude it, run `InClusterBackupReport.sh <namespace> --verify` (or `InClusterRestore.sh <namespace> --verify-only`) before the restore, or restore with `--verify`.

### Logical or physical backup of the databases

By default, postgres and Neo4j are **dumped** (`pg_dump`, `neo4j-admin database dump`), the embedded postgres staying up during the backup. With `--physical`, their data volumes are copied like the other volumes instead, while the databases are stopped with the rest of the instance. The restore uses the mode of the backup, recorded in `imaging-backup-info` (`db_mode`). Backups made by earlier versions of the scripts are logical.

| | Logical (default) | Physical (`--physical`) |
|---|---|---|
| Backup | Writes compressed dumps, without indexes: fast | Copies every byte of the data volumes: much longer on large databases and slow disks |
| Restore | Every row is reloaded and **every index is rebuilt**: hours on large postgres databases | The data files are copied back as they were: it runs at the speed of the disks |
| Backup size | Usually 5 to 25 times smaller than the data | About the space used on the data volume, indexes included, uncompressed |
| Versions | Readable by later versions | Readable only by the **same major version** of postgres / Neo4j (the restore checks the images) |
| Granularity | Database by database: databases created after the backup are left in place | The whole data directory: databases created after the backup disappear at the restore |
| Corruption | `pg_dump` reads every row and fails on a corrupted table | A corrupted table is copied as is |

Measured on GKE standard (HDD) disks, durations of the Jobs:

| Instance | Mode | postgres backup | postgres restore | Neo4j backup | Neo4j restore |
|---|---|---|---|---|---|
| 71 GB postgres database (4.7 GB dump), 33 GB Neo4j store (4.1 GB dump) | logical | 8 min | 2 h 02 | 12 min | 8 min |
| | physical | 47 min | 35 min | 47 min | 35 min |
| small instance (0.5 GB postgres dump, 0.9 GB Neo4j dump) | logical | 47 s | 2 min 35 | 3 min | 2 min |
| | physical | 4 min 28 | 5 min 25 | 2 min 33 | 2 min 11 |

The logical mode is the default: its backup is faster and smaller, and its restore is fast enough unless postgres holds large indexes. `--physical` pays off when the restore of postgres is long, most of it rebuilding indexes (2 hours above for a 367-million-row table): it shortens the restore at the cost of a longer and larger backup.

With `--physical`, the databases must be stopped cleanly for the copy: postgres and Neo4j checkpoint their data on shutdown (grace period of 120 s for postgres, and `Neo4jTerminationGracePeriodSeconds` for Neo4j, 300 s by default; Kubernetes only waits until the database has stopped). If a database is killed before the end of its checkpoint, its transaction logs are part of the copy and it recovers at its next start, as after a crash.

---

## 2. Before an upgrade

```bash
./InClusterBackup.sh <namespace> [--castdir] [--leave-stopped]
helm upgrade ...
```

`--leave-stopped` keeps the instance stopped after a successful backup. Nothing can then change between the backup and the upgrade, and `helm upgrade` restarts the instance.

The script ends once the backup has been checked (see [Integrity checks](#integrity-checks)): wait for `BACKUP COMPLETE AND VERIFIED` before upgrading. With `--no-verify`, it ends as soon as the instance has restarted, with `BACKUP COMPLETE (not verified)`.

### One backup per namespace

There is only one backup per namespace, the one taken before the last upgrade. A new backup **overwrites** it, and it does so from the start: each Job deletes the previous backup of its volume before writing the new one, so that the whole volume is available. If the new backup fails, no usable backup is left.

To prevent the backup taken before an upgrade from being replaced by mistake (for example by a backup of the instance after the upgrade failed), the script refuses to replace a **complete** backup unless `--overwrite` is given. It shows the id and the Helm revision of the backup present, and stops before modifying anything. An incomplete backup (failed, or interrupted) is not usable and is replaced without `--overwrite`.

The usual cycle is therefore:

```bash
./InClusterBackup.sh <namespace> --overwrite     # replaces the backup of the previous upgrade
./InClusterBackupReport.sh <namespace>              # optional: describes the backup (--verify to check every file again)
helm upgrade ...
# upgrade OK: keep the backup until the next upgrade, or delete it with InClusterBackupCleanup
# upgrade KO: helm rollback, then InClusterRestore
```

The backup volumes are reused from one backup to the next. Their storage class is never changed, and their size is only changed by `--size` (see [Sizing the backup volumes](#sizing-the-backup-volumes)). A backup volume of a component that is no longer backed up (for example `castdir-<n>` after a backup without `--castdir`) keeps its old content, but it is not part of the backup and is never restored: delete it with the cleanup script to free the disk.

### Options

| Option | Default | Effect |
|---|---|---|
| `--castdir` | off | Also back up `/usr/share/CAST` of each analysis node (`castdir-*` volumes). Not done by default: the shared directory holds the analysis data. |
| `--no-postgres` | | Skips the embedded postgres. When `console-postgres` is not deployed (external postgres, `CastStorageService.enable: false`), postgres is skipped anyway: back the external instance up with its own tools. When `console-postgres` is deployed but stopped (0 replicas), it is started for the backup and stopped again at the end (logical mode). |
| `--physical` | | Copies the data files of the databases instead of dumping them. See [Logical or physical backup of the databases](#logical-or-physical-backup-of-the-databases). |
| `--logical` | on | Dumps the databases with `pg_dump` and `neo4j-admin database dump` (default). |
| `--exclude PATH` | | Path of the shared directory **not** to back up, relative to its root (for example `common-data/job-logs`). Repeatable. `lost+found` is always excluded. |
| `--castdir-exclude PATH` | | Same, for the CAST directories. |
| `--storage-class NAME` | storage class of `db-data` | Storage class of the backup volumes. Use a **disk** class (RWO). |
| `--size COMPONENT=SIZE` | size of the volume backed up | Size of the backup volume of a component, for example `--size neo4j=300Gi`. Repeatable. An existing backup volume that is smaller is expanded, if its storage class allows volume expansion (otherwise the script stops before modifying anything). A volume is never shrunk. |
| `--overwrite` | | Replaces the complete backup present in the namespace. Without it, the script refuses to replace it. See [One backup per namespace](#one-backup-per-namespace). |
| `--pg-jobs N` | `2` | Logical mode only: parallel `pg_dump` / `pg_restore` jobs (also the CPU limit of the postgres Job). |
| `--pg-compress SPEC` | `gzip:1` | Logical mode only: `pg_dump` compression (`gzip:N`, `lz4`, `zstd:N`, `none`). `lz4` and `zstd` need postgres 16 or newer (the default postgres 15 only supports `gzip:N` and `none`). |
| `--init-util-image IMAGE` | init-util of the instance | Image of the Jobs that copy the volumes. |
| `--pg-image IMAGE` | image of `console-postgres` | Logical mode only: image of the postgres Job. It must contain `pg_dump` of the server major version or newer. |
| `--skip-space-check` | | Skips the free-space check (see below). |
| `--leave-stopped` | | See above. |
| `--no-verify` | | Skips the check after the backup (every file read back while the instance runs). The backup status is then `complete` instead of `verified`. |
| `--job-timeout DURATION` | `48h` | Maximum duration of each Job (`90m`, `72h`, `3d`...; minimum `10m`). A Job still running at the deadline is stopped and the run fails. Raise it for multi-terabyte volumes on slow storage. A resumed run keeps the value of the run, unless the option is given again. |
| `--log-dir DIR` | `<temp>/imaging-cluster-backup-<namespace>-<id>` | Where the Job logs are saved. By default, in the temporary folder of the user: `$TMPDIR` or `/tmp` on Linux and macOS, `%TEMP%` on Windows (`.bat` and Git Bash). The folder is printed at the start of the run. |
| `--argocd-sync-disabled` | | Declares that **you have already disabled yourself** the automated sync of the ArgoCD Application that manages the instance. The scripts never access ArgoCD. See [ArgoCD](#7-argocd). |
| `--context NAME` | current context | kubectl context of the cluster. By default, the current context of the kubeconfig when the script starts. See [Cluster of a run](#cluster-of-a-run). |
| `--yes` | | No confirmation prompt. |
| `--resume` | | Finishes a run interrupted on the client side (see [Interrupted runs](#interrupted-runs)). Only `--log-dir` and `--job-timeout` can be given with it. |
| `--scale-up` | | Abandons an interrupted run and restarts the instance with the replicas recorded before it was stopped. |

### Sizing the backup volumes

By default, each backup volume gets the size of the volume it backs up. This is always enough: the backup of a component is never larger than its data. Before writing anything, each Job compares a conservative estimate with the free space of its backup volume, and fails immediately if it is too small:
- **volumes** (shared, castdir, and the databases with `--physical`): space used on the source file system (`df`, instant). Only when this figure does not fit in the backup volume, the Job measures the volume content with `du`. This happens when the file system is shared with other volumes (EFS, NFS export...), and the walk can take long with millions of files on a network file system. With `--skip-space-check`, nothing is measured.
- **databases** (logical mode): sum of `pg_database_size()` for postgres; size of the stores, transaction logs excluded, for Neo4j.

A logical backup is usually much smaller than the data: the dumps are compressed, and indexes are not dumped. A physical backup has about the size of the data used on the volume (it is not compressed). The size of each backup is in the Job log and in `MANIFEST`. To use smaller backup volumes, set `--size`, and add `--skip-space-check` if the estimate is too pessimistic.

The backup volumes are reused by the next backups. When the data has grown beyond the size of a backup volume, its Job fails on the free-space check, after the previous backup has been deleted. To avoid this, give a larger `--size` to the next backup: the existing volume is expanded before the instance is stopped (the storage class must have `allowVolumeExpansion: true`). Otherwise, delete the backup volumes with the cleanup script: the next backup creates them with the size of the volumes backed up.

### What is backed up

| Data | Volume | Backed up |
|---|---|---|
| PostgreSQL: the whole cluster, all the databases (whatever `DB_DATABASE` / `KEYCLOAK_DB`) and roles | `db-data`: through the `console-postgres` service, as `postgres` (`--physical`: the data files of the volume) | When `console-postgres` is deployed |
| Neo4j: all the databases, `system` included (users, roles, privileges, list of databases) | `neo4jdata-viewer-neo4j-core-0` (minus `logs` and `csvarchive`) | When `viewer-neo4j-core` is deployed |
| Analysis node shared directory | `pvc-shared-datadir` | Always (minus `--exclude`) |
| Analysis node CAST directories | `castdir-console-analysis-node-core-<n>` | With `--castdir` |

Not backed up: log volumes, ETL CSV archive, Extend Proxy data, MCP server data, Kubernetes objects other than the Helm values (Secrets, Ingress...), and external PostgreSQL instances.

---

## 3. After a failed upgrade

```bash
helm rollback <release> <revision of the backup> -n <namespace>
./InClusterRestore.sh <namespace>
```

With ArgoCD, instead of `helm rollback`, set the Application back to the revision it had at backup time and sync it (see [ArgoCD](#7-argocd)).

The revision is printed at the end of the backup, and by the restore script. **Roll back first**: the restore uses the images of the running instance, and the data must be restored with the versions it was backed up with. A Neo4j store and a database schema migrated by the upgrade cannot be read by the previous version. The restore therefore refuses to run when the images of the instance (Neo4j, postgres, analysis node, init-util) differ from the ones recorded at backup time (override with `--force`). For a `--physical` backup this check is essential: postgres and Neo4j data files can only be read by the same major version. For a logical backup, the Neo4j Job also checks the `neo4j-admin` version against the backup.

What the restore does:
1. **Verification**, while the instance keeps running and without modifying anything: one Job per component checks the `COMPLETE` marker, the backup id, that every file is present with its size, and (logical backup) the Neo4j version. The checksums of the postgres dump of a logical backup are verified; everything else only with `--verify` (they are verified during the restore). A backup whose check after creation failed (`check_failed`) is refused (override with `--force`); a backup not checked (`--no-verify`) gives a warning. Any failure stops the restore here.
2. Asks for `YES`, then stops the instance (logical backup: except `console-postgres`, which serves `pg_restore`; `--physical` backup: databases included).
3. **Restore**, one Job per component, in parallel:
   - **shared, castdir, and the databases of a `--physical` backup**: the content of the volume is deleted, except `lost+found` and the paths excluded at backup time, which are left as they are (the files are deleted by 16 parallel `rm`). Then the archives are extracted in parallel, their checksums being verified in the same pass, and the directories get back their modes and times. Backups made with an earlier version of the scripts (single `files.tar`) are restored too. For postgres, the whole data directory is replaced: databases created after the backup disappear.
   - **postgres** (logical backup): roles from `globals.sql` (existing roles are kept and their attributes and passwords reset to the backup values). Then each database is dropped and re-created from its archive (`pg_restore --clean --create -j N`), and statistics are updated (`vacuumdb --analyze-only`).
   - **neo4j** (logical backup): `neo4j-admin database load --from-stdin --overwrite-destination` for every database, `system` included, the checksum of the dump being verified in the same pass. The stores of databases that did not exist at backup time are deleted. The Neo4j server id of the backed-up instance is put back when it differs (instance created from scratch): see [Restore on an instance created from scratch](#restore-on-an-instance-created-from-scratch).
4. Restarts the instance with its replicas. **If a restore Job fails, the instance is left stopped**. Check the Job log, fix the cause, and run the restore again, or restart the instance as is with `--scale-up`.

### Options

| Option | Effect |
|---|---|
| `--components LIST` | Restores only some components, for example `--components neo4j,shared`. |
| `--verify` | Verifies the checksum of every file before stopping the instance. It reads the whole backup: the restore then takes longer, but a corrupted backup is refused before anything is modified. |
| `--verify-only` | Runs the verification only, with the checksums of every file, while the instance keeps running. |
| `--force` | Restores even if the images differ from the backup. |
| `--pg-jobs N`, `--init-util-image`, `--pg-image`, `--job-timeout`, `--log-dir`, `--context`, `--argocd-sync-disabled`, `--yes`, `--resume`, `--scale-up` | As for the backup. |

### Restore on an instance created from scratch

The Neo4j `system` database allocates every database to the **server id** of the instance (file `server_id` of the Neo4j store, created at its first start). An instance installed again from scratch gets a new one: after the load of the backed-up `system` database, the databases would stay allocated to the old server, unknown, and the viewer shows *Failed to load application data* (`SHOW DATABASES` gives `unknown` / `Server is unavailable`, and `SHOW SERVERS` lists the old server as `Unavailable` and the new one as `Free`).

The backup therefore saves `server_id` with the dumps (`neo4j_server_id` in the manifest), and the restore puts it back when it differs from the one of the instance (the previous one is kept in `server_id.before-restore`). With a `--physical` backup, the file is part of the copied volume.

A backup made by an earlier version of the scripts has no `server_id` (the restore log gives a warning). After restoring it on another instance, give the instance the old server id by hand, then restart Neo4j:

```bash
NS=castimaging-v3
# 1. Old server id: the server "Enabled" / "Unavailable"
kubectl exec -n $NS viewer-neo4j-core-0 -c viewer-neo4j -- bash -c \
  'cypher-shell -u neo4j -p "${NEO4J_AUTH#*/}" -d system "SHOW SERVERS YIELD serverId, state, health"'
OLD=dcb5ca6f-49cb-4cf3-a7ec-9ad4c3f247c8      # example
# 2. Write it in server_id (1 version byte 0x01 + the 16 bytes of the UUID), previous file kept in server_id.bak
kubectl exec -n $NS viewer-neo4j-core-0 -c viewer-neo4j -- bash -c \
  'cd /var/lib/neo4j/config/neo4j5_data && cp -p server_id server_id.bak &&
   printf "\\x01$(echo "$1" | tr -d - | sed "s/../\\\\x&/g")" > server_id && od -An -tx1 server_id' _ "$OLD"
# 3. Restart Neo4j; once started, the databases are online, hosted by the old server id
kubectl delete pod -n $NS viewer-neo4j-core-0
kubectl exec -n $NS viewer-neo4j-core-0 -c viewer-neo4j -- bash -c \
  'cypher-shell -u neo4j -p "${NEO4J_AUTH#*/}" -d system "SHOW DATABASES YIELD name, currentStatus"'
```

From Windows `cmd`, run these commands from Git Bash.

---

## 4. Monitoring and troubleshooting

- The scripts poll the Jobs every 10 seconds and print the last log line of each running Job every minute. Each kubectl request of these polling loops times out after 60 seconds and is retried at the next iteration, so a network glitch does not block the script (environment variable `REQUEST_TIMEOUT` to change it). A Job pod that stays unschedulable for 15 minutes is reported with the scheduler message, and its Job is deleted. Common causes are a backup volume in another zone than the node, missing tolerations, or not enough resources.
- The logs of every Job are saved in the log folder. While a Job runs, follow it with `kubectl logs -f job/imaging-backup-<component> -n <namespace>`.
- Jobs have no retry (`backoffLimit: 0`) and a deadline of 48 hours by default (`--job-timeout`).
- After stopping the instance, the scripts check that no pod of the instance is left (label `app=castimaging`; except `console-postgres` in logical mode) before starting any Job. A pod restarted by something else, typically ArgoCD with automated sync still enabled, makes the run stop after 15 minutes instead of taking a hot backup.

### Interrupted runs

**Lost connection to the cluster**: once a script has reached the cluster, a request that fails because the cluster cannot be reached (network cut, VPN down, API server restarting, request hung for more than `REQUEST_TIMEOUT`, 60s by default) is retried every 10 seconds (`RECONNECT_DELAY`), without limit, until the connection comes back; the script then goes on where it was. The same applies when the cluster rejects the credentials (expired session): log in again (`kubectl` / `oc login`) in another terminal and the script goes on by itself. The script shows when the connection is lost, every 5 minutes while it stays lost, and when it is restored. Any other error (object not found, permission denied...) is handled at once as before. Meanwhile, the Jobs keep running in the cluster. Time limits keep counting during an outage: a Job that cannot be scheduled for more than 15 minutes is still reported as failed once the connection is back.

The copies are done by the Jobs, inside the cluster: if the script stops on the client side (closed terminal, Ctrl+C, reboot), the Jobs keep running. Only the steps run by the script are missing: waiting for the Jobs, recording the result of the backup, and restarting the instance. From the moment the instance is about to be stopped, each run records its progress in the configmap `imaging-backup-run` (operation, id, step and settings), and its Jobs carry the id of the run in the label `imaging-backup/run-id`.

To finish an interrupted run, from any machine with access to the cluster:

```bash
./InClusterBackup.sh <namespace> --resume     # or InClusterRestore.sh, as the message says
```

The run continues from the recorded step. Jobs already started by the run are attached to, whether they are running or finished; the missing ones are created. The instance is then restarted as usual. A new backup or restore is refused while an interrupted run is recorded. To abandon an interrupted run instead, restarting the instance as it is, wait for its Jobs to finish, then use `--scale-up`.

The replicas recorded before stopping the instance are kept in the configmap `imaging-backup-state` until the instance is restarted.

### Cluster of a run

A script works on the cluster of the kubectl context given with `--context`, or else on the current context of the kubeconfig when it starts. It prints that context at the start (`Cluster: kubectl context ...`) and gives it explicitly to every kubectl and helm call until the end. Changing the current context during a run (`kubectl config use-context`, `gcloud container clusters get-credentials`, `az aks get-credentials`...) therefore has no effect on the run.

The context is recorded with the run (`kube_context` in `imaging-backup-run`), and the commands suggested by the scripts (`--resume`, `--scale-up`) include `--context <name>`: use them as printed. A run started on another cluster than the current context is resumed with `--context`.

Laptops: a client machine that goes to sleep suspends the script, but not the Jobs, which keep running in the cluster. The script goes on when the machine wakes up (or finish the run with `--resume`). For long runs, prevent the machine from sleeping, or run the script from a machine that stays up.

## 5. Report on the backup

`InClusterBackupReport` describes the backup present in a namespace and checks that it can be restored. It modifies nothing: the instance keeps running.

```bash
./InClusterBackupReport.sh <namespace>              # description, and content of the backup volumes
./InClusterBackupReport.sh <namespace> --verify     # same, and verifies the checksum of every file
./InClusterBackupReport.sh <namespace> --no-content # Kubernetes objects only: no Job is started
```

The report shows:
- **Backup**: id, status, start and end dates, components, Helm release and revision (or ArgoCD application), and whether the Helm values were saved.
- **Runs and Jobs**: interrupted run (with the command to finish it), instance stopped by a run, Jobs present in the namespace with their status.
- **Compatibility with the instance**: images at backup time compared with the ones of the instance. When they differ (the instance was upgraded since), the report gives the rollback to do before a restore.
- **Backup volumes**: status, size, storage class, disk, reclaim policy, and whether the volume is part of the backup. Volumes of components no longer backed up are flagged (their content is never restored), as are disks of former backup volumes left without a claim.
- **Content of every backup volume**, read by a small Job per volume that mounts it **read-only** (image init-util, scheduled like the workload of the component): COMPLETE marker and backup id, date, image used, check after the backup (date), every file present with its size, size and number of files, space used and free on the volume, information of the manifest (Neo4j version and databases, postgres versions and databases...), largest entries, and the checksums with `--verify`. The Jobs are deleted at the end.
- **Verdict**: `VALID` when the backup is complete and consistent (every volume holds the complete backup described by `imaging-backup-info`), `NOT USABLE` with the list of the problems otherwise.

| Option | Effect |
|---|---|
| `--verify` | Also verifies the checksum of every file. It reads the whole backup, so it takes about as long as reading the data once. Use it before a restore to exclude a backup corrupted since its check (see [Integrity checks](#integrity-checks)). |
| `--no-content` | Does not read the backup volumes: no Job is started. |
| `--init-util-image IMAGE` | Image of the Jobs (default: the init-util image of the instance, or the one recorded by the backup). |
| `--job-timeout DURATION` | Maximum duration of each Job (default `48h`), for `--verify` on very large backups. |
| `--log-dir DIR` | Keeps the logs of the Jobs in `DIR`. |
| `--context NAME` | kubectl context of the cluster (default: the current context). |

Exit code: `0` when the backup is valid, `1` otherwise, so that the report can be used in a script before an upgrade. The content is not read while a run is in progress or interrupted, because its Jobs may use the volumes.

## 6. Cleaning up

Once the upgrade is validated, `InClusterBackupCleanup` gets the namespace back to its initial situation. It deletes everything the scripts created, which is what carries the label `app.kubernetes.io/part-of=imaging-cluster-backup`:

```bash
./InClusterBackupCleanup.sh <namespace>               # Jobs, backup volumes and their disks, configmaps, secret
./InClusterBackupCleanup.sh <namespace> --jobs-only   # only the finished Jobs and their pods: the backup is kept
```

| Option | Effect |
|---|---|
| `--jobs-only` | Deletes only the finished Jobs (and their pods). The backup stays restorable. |
| `--keep-disks` | Deletes the backup volumes from the namespace but keeps their disks: their PersistentVolumes stay `Released`, with `reclaimPolicy: Retain`. |
| `--context NAME` | kubectl context of the cluster (default: the current context). |
| `--yes` | No confirmation prompt (otherwise, the full cleanup asks to type `DELETE`). |

- **Disks**: the backup sets the PersistentVolumes of the backup volumes to `reclaimPolicy: Retain`, so that deleting a claim by mistake does not delete the backup. The cleanup sets them back to `Delete` before deleting the claims, so that the storage provisioner deletes the disks as well, then waits for the volumes to disappear.
- **Disks kept with `--keep-disks`**: list them with `kubectl get pv | grep imaging-backup`. To delete one later, run `kubectl patch pv <pv> -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'`: the provisioner then deletes the volume and its disk.
- **Safety checks**: the cleanup refuses to run while a backup or restore Job runs, while an interrupted run is recorded (finish it with `--resume`, or abandon it with `--scale-up`), or while the instance is stopped by a run (configmap `imaging-backup-state`).

## 7. ArgoCD

The scripts **never access ArgoCD**: they need no permission on it and work wherever ArgoCD runs. Disabling the automated sync of the Application during a backup or restore is **the responsibility of the user**.

Why: the scripts stop the workloads of the instance while the Jobs use their volumes. With automated sync, and especially `selfHeal`, ArgoCD would scale the workloads back up within seconds, and the backup would be taken while the instance runs.

What the scripts do:
- At startup, they detect whether the instance is managed by an ArgoCD Application, from the tracking annotation (`argocd.argoproj.io/tracking-id`) or label (`app.kubernetes.io/instance`) of its workloads. Only the name of the Application is read, from the workloads of the namespace.
- If it is, they **pause** before stopping the instance, and display a message asking you to disable the automated sync of the Application yourself (and of its parent Application, with an app of apps). Type `DISABLED` once it is done to go on. Anything else cancels.
- With `--yes`, or without a terminal (CI, scheduled task), they cannot pause: they stop with an error unless `--argocd-sync-disabled` is given. This option is **your declaration that you have already disabled the automated sync yourself**. The scripts do not check it.
- At the end, they remind you to enable the automated sync again once the instance runs.
- After stopping the instance, the check that no pod of the instance is left (see [Monitoring](#4-monitoring-and-troubleshooting)) stops the run if ArgoCD restarts the workloads anyway.

Procedure with ArgoCD:
1. Disable the automated sync of the Application (ArgoCD UI: *App details > Sync policy > Disable auto-sync*, or `argocd app set <app> --sync-policy none`).
2. Run the backup, or the restore.
3. For an upgrade: change the revision of the Application and sync it. After a failed upgrade: set the revision back to the one used at backup time, sync it, then run the restore. There is no Helm release history with ArgoCD, so `helm rollback` does not apply.
4. Once the instance runs, enable the automated sync again.

The backup volumes, Jobs and configmaps created by the scripts carry no ArgoCD tracking metadata, so ArgoCD does not prune them.

## 8. Limitations

- **Same instance only**: the restore targets the namespace the backup was made from, with the same Helm release rolled back.
- **The backup stays in the cluster** and on the same storage. It protects against a failed upgrade, not against the loss of the cluster or of the storage. If that is needed, copy the backup volumes elsewhere (for example a snapshot of their disks).
- **Ownership of restored files**: the files of a volume are restored as the user of the workload that owns it: postgres (`999`), Neo4j (`7474`), analysis node (`10001`) for the shared and CAST directories, or the UID these workloads run with.
- **Permissions**: the `admin` role on the namespace is enough to back up and restore (Jobs, volume claims, configmaps, secrets, scale of the workloads, logs, events, `helm get values` / `helm rollback`). Without cluster-wide rights:
  - the backup volumes cannot be set to `reclaimPolicy: Retain` (PersistentVolumes are cluster-wide). They keep the reclaim policy of their storage class: if it is `Delete`, deleting a backup volume claim, or the namespace, destroys the backup. The backup warns about it before starting and prints at the end the `kubectl patch pv` commands a cluster administrator runs to keep them; a storage class with `reclaimPolicy: Retain` (`--storage-class`) avoids it;
  - with `--size` on an existing backup volume, if its storage class cannot be read, the expansion is attempted without checking first that the storage class allows it;
  - InClusterBackupReport cannot show the reclaim policy of the backup volumes nor list the orphan volumes, and InClusterBackupCleanup cannot delete the disks of volumes an administrator has set to `Retain`.
- **OpenShift**: by default, the OpenShift chart sets no UID nor fsGroup: the `restricted-v2` SCC assigns them to every pod from the range of the namespace, and refuses a pod asking for ids outside it. When a workload sets no ids, its Jobs set none either: they run with the service account of the workload, so the SCC assigns them the same UID and fsGroup, and the restored files get the owner the workload expects. The Jobs set no `runAsGroup` either, so their primary group stays the root group, as for the workloads. When ids are set explicitly (`podSecurityContext`, `componentSecurityContext`), the Jobs take them. OpenShift is detected by its `securitycontextconstraints` API.
