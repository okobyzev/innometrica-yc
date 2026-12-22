# Migration Plan: VM + Docker to Kubernetes

**Scope:** shared MySQL; a PHP Symfony app (php-fpm + nginx); a Spring Boot service; GitLab with runners that use Docker-in-Docker (DinD). There is also a small **staging** environment for **Spring Boot + nginx only**. There is no staging copy of PHP/Symfony or GitLab.
**Total capacity (hard limits, confirmed):** 16 vCPUs and 30 GB RAM on 4 Yandex Cloud VMs, shared by prod, staging, CI and GitLab. Terraform refuses a plan that exceeds either (`vcpu_budget`, `ram_budget_gb`).
**Approach:** keep it small and boring. Use one lightweight distribution and as few operators as possible. Keep GitLab outside the cluster.

---

## 1. Key decisions

| Area | Decision | Why |
|---|---|---|
| Distribution | **k3s `v1.35.10+k3s1`** (Kubernetes 1.35, the same minor version Yandex Managed Kubernetes currently offers, so a later move stays open; **one server in each zone**, embedded etcd, `--cluster-init` on `k3s-prod` only, the other two join it, plus hourly `--etcd-s3` snapshots) | Uses about 0.5 core and 1 GB less overhead than kubeadm. Three etcd members means a majority of 2, so the API survives losing any one zone. Ships with Traefik, local-path storage, a NetworkPolicy controller and a certificate-rotating control plane. One binary to upgrade. |
| Layout | **4 VMs on Yandex Cloud (`standard-v3`), all 16 vCPUs and all 30 GB** (table below): `k3s-prod` (6 vCPU at 100%/12 GB, zone a: k3s server, production, MySQL primary, platform services), `k3s-nonprod` (6 at 100%/12, zone e: k3s server, tainted `dedicated=nonprod`, **CI builds + staging + the MySQL standby**), `gitlab` (2 vCPU at 20%/4 GB, zone e: GitLab tuned for 3 users + registry; **private address only**), `k3s-d` (2 vCPU at 50%/2 GB, zone d: k3s server and OpenVPN on the same host) | Production is the only workload on its node. Builds, staging and the standby share the non-prod node under hard quotas, and the standby has the highest priority there, so a build can starve neither production nor the standby. A k3s server in every zone keeps etcd quorum if one zone is down. OpenVPN is a host service on `k3s-d`, so it does not depend on the API. |
| Staging | **`staging` namespace on `k3s-nonprod`**: 1 Spring Boot replica + 1 nginx replica, capped by a ResourceQuota (**0.5 core / 1.25 GiB requests, 1.5 GiB limits**). Its database is a **separate schema and user (`spring_staging`) on the shared prod MySQL**. It uses the same images as prod, promoted through Git. | It reserves about 1.25 GiB instead of running a second MySQL (+1 GiB). Database access is limited by grants and a per-user connection cap. |
| GitLab | **Omnibus package on its own VM, outside the cluster.** The cluster runs only the GitLab Runner. | The cloud-native GitLab Helm chart needs roughly 8+ GB just for itself (Gitaly, Sidekiq, Webservice, Postgres, Redis, MinIO), and it would share failure modes with the apps it deploys. |
| MySQL | **Primary on `k3s-prod` + a standby on `k3s-nonprod`, using lossless semi-synchronous replication** (`AFTER_SYNC`, no fallback to async). Official `mysql:8.4` image, local-path storage, plus off-host backups and binary logs. | **Confirmed RPO = 0, RTO 1 h.** A commit is acknowledged only after the standby on another VM has it, so losing the prod node loses no committed data. Failover is a scripted manual promotion, which is fine for a 1 h RTO. The operators (Percona, InnoDB Cluster) need 3 instances, which we don't need. |
| Ingress | **Traefik (bundled with k3s)** + **cert-manager** (Let's Encrypt) | ingress-nginx was retired (end of maintenance March 2026), so we avoid it. Traefik is already there. |
| Admin access | **OpenVPN** on `k3s-d` (or the existing edge router or firewall, if it can run OpenVPN). **GitLab has no public address.** The k8s API (6443), SSH, GitLab and the registry are reachable **only over the VPN** or the private network. The only public endpoints are the app ingress (80/443 on `k3s-prod`) and OpenVPN (1194/udp on `k3s-d`). `k3s-nonprod`, staging, CI and GitLab have no public address; they are reached through the VPN. | OpenVPN is a host service, not a pod, so it stays up when k3s on that VM does not. It also must not put a public address on GitLab. |
| Certificates | **Two certificate authorities, each for what it does well.** (1) **Let's Encrypt** for every TLS endpoint that Docker, containerd, browsers or CI must trust. Public app hosts use HTTP-01. Internal hosts (GitLab, the **registry**, staging, Grafana) use a wildcard via **DNS-01, delegated by one hand-made CNAME** to a small API-capable zone, because the `innometrica.pro` DNS is managed by hand with no API. (2) **easy-rsa** as a small private CA used **only by OpenVPN** (server and client certificates, plus a CRL for revocation). No Vault. | DNS-01 issues publicly trusted certificates for VPN-only hostnames, so we don't have to install a private CA on every node, CI image and laptop. Only OpenVPN has to trust the easy-rsa CA, and it ships with OpenVPN, so nothing extra has to be run or unsealed. |
| PHP | **nginx as a sidecar in the php-fpm pod.** Two images are built from one commit. | `fastcgi_pass 127.0.0.1:9000` works without shared volumes or extra services, and static assets are baked into the nginx image. |
| Image builds | **BuildKit rootless** (or Buildah) instead of DinD | No privileged pods. Keep DinD only on the tainted CI node as a transition fallback. |
| Registry | **GitLab built-in container registry** on the GitLab VM | Already integrated with CI tokens. The cluster pulls with a deploy token. |
| Secrets | **SOPS + age** encrypted in Git (decrypted by Flux), *or* Sealed Secrets | No secrets server to run at this size. |
| Infrastructure | **Terraform** (or OpenTofu) with the `yandex-cloud/yandex` provider for the initial layout: VMs, networks, security groups, static public IPs, Object Storage buckets and keys, cloud-init that installs k3s, and the Flux bootstrap. **Confirmed.** The code is in [`infra/`](infra/) (section 10). | The whole layout can be rebuilt from code. Replacing a dead prod VM is `terraform apply -replace=…`, which helps meet the 1 h RTO. |
| Deploys | **GitOps with Flux** (light, about 200 MB) for app updates and staging → prod promotion (**confirmed**). Flux pulls Helm charts and Kustomize overlays from GitLab. GitLab CI only builds and pushes images. | Clear audit trail and rollback through `git revert`. CI gets no cluster-admin access. |
| Observability | **VictoriaMetrics single-node + vmagent + Grafana + Loki (single binary, chunks stored in S3) + Alloy**. **Logs from every VM and pod are kept and searchable for 14 days** (the requirement is at least 7). | About 1.5 GB total, compared with 3–4 GB for kube-prometheus-stack. Because the logs live in S3, they survive losing the prod node. |
| Backups | **Logical/physical MySQL backups to off-host S3** + **Velero** (Kopia file-system backup) for manifests and PVCs | MySQL needs consistent dumps. Velero covers everything else. |

**Recovery targets (confirmed): RTO 1 hour, RPO 0 for a single node outage.** On Yandex Cloud, the most common failure, a dead physical host, is handled by the platform: the VM restarts on another host in the same zone with the same disks (network SSDs, replicated within the zone) and the same IPs, usually within minutes. MySQL then recovers from its own redo log and nothing else is needed. The rest of this paragraph covers what remains: the VM or its zone does not come back. That part is *not* automatic HA. If `k3s-prod` is gone, the API stays up: etcd on `k3s-nonprod` and `k3s-d` is still a majority of 2. Production pods and the public IP are down until the runbook in section 3 has run: promote the MySQL standby and let Flux reschedule what must run on prod. An etcd snapshot restore is only for losing two servers at once. RPO 0 comes from semi-sync replication, not from backups. Backups and binlogs remain for logical errors (a bad migration, a mistaken `DELETE`), which replication would copy too. MySQL stays a manual promotion; Group Replication would need a third database instance, which is not worth it at a 1 h RTO.

### Alternative layouts considered

| Layout | Pros | Cons |
|---|---|---|
| 1 big k3s node (14c/30G) + GitLab in-cluster | Simplest; no VM split | CI, staging and GitLab compete with production for memory. One kernel and one disk for everything. A noisy build can push MySQL out of memory. |
| **3 VMs + VPN VM, CI + staging + standby on non-prod (recommended, 14 of 16 vCPU / 30 GB)** | CI, staging and the standby are isolated from prod by a VM boundary. GitLab is independent of the cluster. One large build slot (up to 2.5 cores / 5.75 GiB) fits Java image builds. | Production is still a single node. Builds run one at a time. GitLab has 0.4 guaranteed cores. |
| 4 VMs + VPN VM with a dedicated CI node (8c/16G) | Builds fully separate from the standby; 3 parallel builds | Needs 26 vCPUs / 61 GB, over both hard limits. |
| 3 VMs, staging on the prod node (prod 6c/15.5G with a staging quota; CI node 4c/6.5G) | Staging runs on exactly the same node as prod. | A staging JVM leak competes with prod on the same kernel. Only about 4.5 GiB left for CI, so `concurrent=1`. |
| 3 k3s servers with embedded etcd (HA control plane) + Longhorn | Survives losing one node | Longhorn + etcd + 3 MySQL replicas use about 5c/10G before any app runs. GitLab would need to go elsewhere. |

**Confirmed:** the capacity comes as **several virtual servers whose sizes can vary widely**, so the VM sizes above are a starting point, not a constraint. Resize a VM rather than redesign. Growth for the Java service is handled by adding a second prod worker (section 5). `k3s-prod` and the `gitlab` VM sit in **different zones**, so one hardware failure can never take out both production and the ability to deploy.

**Yandex Cloud sizing rules** (`standard-v3`): at 100% vCPU performance a VM has an even number of vCPUs and a whole number of GB per vCPU (1–16). Reduced performance levels (20% or 50%) allow only 2 or 4 vCPUs, with 0.5–4 GB per vCPU in 0.5 GB steps. **Budget (confirmed hard limits: 16 vCPUs, 30 GB).** The layout uses all 16 vCPUs and all 30 GB. The two workload nodes are 6 vCPUs at 100%, so a full load has real cores. GitLab (2 vCPUs at 20%) and `k3s-d` (2 vCPUs at 50%) stay small because they are idle almost all of the time. Guaranteed total is 12.4 cores. Every size, IP and zone is in the `vms` variable in Terraform. Resizing is a stop, resize and start (about 2 minutes of downtime per VM).

| VM | Zone | Private IP | Size | Public IP | Role |
|---|---|---|---|---|---|
| `k3s-prod` | `ru-central1-a` | 10.10.1.10 | 6 vCPU at 100% / 12 GB, 20 GB HDD boot + 16 GB SSD data disk | static (apps) | k3s server, production, MySQL primary, platform services |
| `k3s-nonprod` | `ru-central1-e` | 10.10.2.10 | 6 vCPU at 100% / 12 GB, 80 GB HDD boot (images, build cache) + 16 GB SSD data disk | none (NAT, VPN only) | k3s server: CI builds, staging, MySQL standby, etcd voter |
| `gitlab` | `ru-central1-e` | 10.10.2.20 | 4 vCPU at 20% / 4 GB + 3 GB swap, 30 GB HDD boot + 80 GB HDD data disk | none (NAT) | GitLab Omnibus + registry |
| `k3s-d` | `ru-central1-d` | 10.10.3.10 | 4 vCPU at 50% / 2 GB, 15 GB HDD boot + 8 GB SSD data disk | static (1194/udp) | k3s server (etcd voter, no pods) and OpenVPN, dnsmasq |

---

## 2. Resource budget

Memory requests equal memory limits for stateful and JVM workloads (Guaranteed for memory). CPU limits are left off for latency-sensitive apps where it is safe, so they can use idle cores. The CI and staging namespaces have strict limits.

### How the 16 vCPUs / 30 GB are split

| Bucket | Where | CPU | RAM | Share of 30 GB |
|---|---|---|---|---|
| Production apps + MySQL + platform (ingress, monitoring, backups, Flux) | `k3s-prod` | 4 at 50% (2 guaranteed) | 12 GB | 40% |
| **MySQL standby (RPO 0)** | `k3s-nonprod`, namespace `data` | 0.5 req | 1.5 GiB | 5% |
| **Staging (Spring Boot + nginx)** | `k3s-nonprod`, namespace `staging` | 0.5 req (1.5 burst) | **1.25 GiB req / 1.5 GiB limit** | 5% |
| **CI jobs and image builds** (1 at a time) | `k3s-nonprod`, namespace `ci` | 2.6 req (4.5 limit) | 4.25 GiB req / 5.75 GiB limit | 20% |
| Node overhead + free headroom on `k3s-nonprod` (room for prod pods during recovery) | | ~2 | ~2.4 GiB | 10% |
| GitLab Omnibus + registry | `gitlab` VM (private only) | 4 vCPU at 20% (0.8 guaranteed) | 4 GB + 3 GB swap | 13% |
| etcd voter + OpenVPN | `k3s-d` (public 1194/udp) | 4 vCPU at 50% (2 guaranteed) | 2 GB | 7% |

Staging's database is one extra schema on the prod MySQL. The whole dataset is about 200 MiB, so staging's copy fits in the same buffer pool with room to spare.

### `k3s-prod` — 4 vCPU at 50% / 12 GB

| Component | Replicas | CPU req / limit | Mem req / limit | Notes |
|---|---|---|---|---|
| OS + k3s server + kubelet (reserved) | – | 0.5 / – | 1.5 Gi / – | `--kube-reserved`, `--system-reserved` |
| Traefik | 1 | 100m / 1 | 128 / 256 Mi | |
| cert-manager (3 pods) | 1 | 50m / – | 160 / 256 Mi | |
| CoreDNS, metrics-server, local-path | – | 150m / – | 200 / 400 Mi | bundled with k3s |
| **MySQL 8.4** | 1 | 500m / 2 | 2 / 2 Gi | `innodb_buffer_pool_size=1G`. The data is about 200 MiB, so it stays fully in memory with 5× growth room. |
| **php-fpm** (being retired) | 2 | 250m / – | 512 Mi / 768 Mi | `pm.max_children` sized so that children × ~60 MB fits in the limit. About 1.2 GiB of requests (with the nginx sidecars) goes back to Java when PHP is retired |
| nginx sidecar | 2 | 50m / 500m | 64 / 128 Mi | |
| **Spring Boot** | 2 (HPA up to 4) | 500m / – | 1 / 1 Gi | `-XX:MaxRAMPercentage=75` → about 768 MB heap. Sized for today's 100 rps peak; see section 5 for 1000 rps |
| VictoriaMetrics + vmagent | 1 | 200m / 1 | 512 / 768 Mi | 15-day retention |
| Grafana | 1 | 50m / 500m | 128 / 256 Mi | |
| Loki (single binary) + Alloy (DaemonSet) | 1 + 2 | 200m / 1 | 512 / 768 Mi | **14-day retention**; chunks and index in S3 (`logs` bucket), small local cache only. Raise to 1 Gi at 1000 rps |
| Flux controllers | 4 | 100m / – | 200 / 400 Mi | |
| Velero + node agent | 1 + 1 | 100m / 1 | 256 / 512 Mi | |
| **Total requests** | | **≈ 3.35 cores** | **≈ 8.8 GiB** | **≈ 0.65 cores / 2.4 GiB headroom** (12 GB = 11.2 GiB). One extra Spring replica fits; a fourth does not, so the HPA maximum on this node is 3. 2 GiB of the memory headroom is held for that replica, which leaves little for rolling-update surges (use `maxSurge: 1`). Within the 30 GB limit, Java growth first takes the ~1.2 GiB that retiring PHP frees; beyond that the budget has to grow |

### `k3s-nonprod` — 4 vCPU at 50% / 12 GB (taint `dedicated=nonprod:NoSchedule`, label `tier=nonprod`)

| Component | Namespace | CPU req / limit | Mem req / limit | Notes |
|---|---|---|---|---|
| OS + k3s agent + Alloy (reserved) | – | 0.3 / – | 0.8 Gi | |
| **MySQL standby** (semi-sync replica) | `data` | 500m / 2 | 1.5 / 1.5 Gi | `prod-critical` priority, Guaranteed QoS; `innodb_buffer_pool_size=768M`; never evicted for CI |
| **Spring Boot (staging)** | `staging` | 250m / 1 | 768 / 768 Mi | `MaxRAMPercentage=75` → ~576 MB heap; same image as prod |
| **nginx (staging)** | `staging` | 25m / 250m | 32 / 64 Mi | Mirrors prod's proxy rules for the Java service |
| *Staging quota (hard cap)* | `staging` | *500m req / 1.5 limit* | *1.25 Gi req / 1.5 Gi limit* | About 400 Mi spare for a rolling update surge or a one-off Job |
| GitLab Runner manager | `ci` | 50m / 200m | 64 / 128 Mi | `concurrent = 1` |
| Build container | `ci` | 1.5 / 2.5 | 2.5 / 3.5 Gi | Maven/Gradle with `-Xmx2g`, tests |
| BuildKit service | `ci` | 1 / 1.5 | 1.5 / 2 Gi | Multi-stage builds, layer cache |
| Helper | `ci` | 50m / 200m | 64 / 128 Mi | |
| *CI quota (hard cap)* | `ci` | *2.6 req / 4.5 limit* | *4.25 Gi req / 5.75 Gi limit* | One job at a time. The CPU limit leaves 1.5 cores the build can never take, so the standby always has CPU to acknowledge commits |
| **Node total** | | **≈ 3.9 cores req** of 6 | **≈ 7.8 GiB req** of 11.2 GiB | Memory limits add up to about 9.6 GiB, so nothing is overcommitted. During a prod-node recovery, CI and staging are scaled to 0, which frees about 7.5 GiB for the essential prod pods (Spring, php-fpm, Traefik: about 4 GiB). The 80 GB boot disk holds container images and the BuildKit cache; kubelet image GC starts at 80% |

Staging gets its own LimitRange so that pods without explicit resources still get sane defaults:

```yaml
apiVersion: v1
kind: ResourceQuota
metadata: { name: staging-quota, namespace: staging }
spec:
  hard:
    requests.cpu: 500m
    requests.memory: 1280Mi
    limits.cpu: "1500m"
    limits.memory: 1536Mi
    pods: "4"
    persistentvolumeclaims: "0"
    services.loadbalancers: "0"
---
apiVersion: v1
kind: LimitRange
metadata: { name: staging-defaults, namespace: staging }
spec:
  limits:
    - type: Container
      default:        { cpu: 250m, memory: 128Mi }
      defaultRequest: { cpu: 25m,  memory: 64Mi }
      max:            { cpu: "1",  memory: 1Gi }
```

### `gitlab` VM — 4 vCPU at 20% / 4 GB + 3 GB swap, 80 GB HDD data disk (private address only)

**Confirmed load:** 3 active users, about 10k changed lines a month, several builds a day. That is far below the 8 GB reference size, which is for up to about 1000 users. GitLab's documented "memory-constrained" settings are required at 4 GB, and they fit:

```ruby
# /etc/gitlab/gitlab.rb (memory-constrained, 3 users)
puma['worker_processes'] = 0            # Puma single mode: saves ~1 GB
sidekiq['concurrency'] = 5
prometheus_monitoring['enable'] = false # monitored from the cluster instead
gitlab_kas['enable'] = false            # deploys go through Flux, not the GitLab agent
gitlab_rails['env'] = { 'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000' }
gitaly['env']       = { 'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000', 'GITALY_COMMAND_SPAWN_MAX_PARALLEL' => '2' }
registry['enable'] = true
```

Expect about **3–3.5 GB in steady state**, which leaves about 0.5 GB for registry pushes and Sidekiq bursts. The 3 GB swap file covers peaks during upgrades and background migrations. The gigabyte this VM gave up is the RAM of the third etcd voter. CPU is the tight part: 4 vCPUs at the 20% level give 0.8 guaranteed cores, bursting to 4. That's enough for 3 users, but the UI, upgrades and backups run slower than at 50%. For an upgrade, raise `core_fraction` to 100 (one restart); this changes neither the vCPU nor the RAM count, so it stays within both hard limits. The 80 GB HDD data disk holds repositories, the registry and local backup staging; registry cleanup policies keep it from filling up. The boot disk is HDD, like every other boot disk.

**Version (confirmed: the current GitLab release):**
- **Move:** read the exact version on the old server (`gitlab-rake gitlab:env:info`, or `/opt/gitlab/version-manifest.txt`). Install **that exact package** on the new VM (`apt install gitlab-ce=<x.y.z>-ce.0`, or `-ee`, matching the edition), restore `gitlab-backup` plus `gitlab-secrets.json` and `gitlab.rb`, and verify (`gitlab-rake gitlab:check SANITIZE=true`). Only then upgrade. A backup restores only onto the same version and edition.
- **Staying current:** apply the monthly patch and security releases in a regular slot (VPN users are told). Follow GitLab's upgrade path tool for any required upgrade stops, and take a backup to S3 first. On the 4 GB VM, upgrades are the moment swap is used, which is expected; alert if swap is used outside them.
- **GitLab Runner** (Helm chart in the cluster) follows GitLab's major.minor version. Flux tracks the chart version, and Renovate (run as a scheduled CI job) can open the merge requests.

*For comparison:* with only 3 users, Forgejo/Gitea + Woodpecker CI would need about 0.5 GB. We are staying with GitLab, as required, but this is the lever if resources ever get tight.

### `k3s-d` — 4 vCPU at 50% / 2 GB (public 1194/udp)

The third etcd member, in the zone that has neither production nor GitLab. OpenVPN, dnsmasq and node-exporter run on the host, not as pods. The node is tainted `dedicated=quorum:NoSchedule`, so nothing is scheduled there. etcd sits on an 8 GB SSD. 4 vCPUs at 50% give 2 guaranteed cores and can use all 4 when the host is busy. OpenVPN does not depend on k3s: it is a systemd service, and it keeps routing VPN clients into the VPC (a static route `10.8.0.0/24 → k3s-d`) even if the API on this VM is down. A majority of the other two servers is enough for the API when this VM is down; what is lost then is remote admin access, until break-glass SSH or the serial console.

---

## 3. MySQL

**Choice: a StatefulSet with 1 replica, our own small manifest (no Bitnami chart).** The Bitnami catalog moved its images to a paid or "legacy" model in 2025, so we should not depend on it.

| Option | Verdict |
|---|---|
| Keep MySQL on a VM | Valid and lowest risk if the team is not comfortable running stateful workloads on k8s. Costs about 1c/1G for an extra OS. **This is the fallback if the phase 4 cutover goes badly.** |
| Plain StatefulSets: primary + semi-sync standby (chosen) | Simple and transparent, gives RPO 0, fits the budget. We own backups, upgrades and the failover runbook. |
| Longhorn (synchronous 2-way volume replication) | Also gives RPO 0, at the storage layer. It adds about 1 GB and CPU per node, slower fsync for MySQL, and another system to operate. Semi-sync is lighter and understood by every MySQL DBA. |
| Percona Operator for MySQL / Oracle MySQL Operator | Adds replication and automated backups, but needs 3 database pods and a router or proxy. Too heavy for one prod node. Revisit if we move to 3 nodes. |

**Storage:** k3s `local-path` on a dedicated 16 GB SSD mounted at `/var/lib/rancher/k3s/storage` (use ext4 or xfs, not the OS disk). The dataset is expected to reach about 10 GB in the first year; 16 GB keeps that under the 80% full alert. The standby has the same 16 GB disk. Embedded etcd lives on the SSD of every server (`/var/lib/rancher/k3s/storage/etcd-db` bind-mounted over `server/db`), so the commit log is not on the HDD boot disk. `k3s-d` has its own 8 GB SSD for that. GitLab's own database stays on its HDD. The prod boot disk is a 20 GB HDD and holds only the OS, k3s and the current images. Longhorn makes no sense with one prod node: it would replicate to itself. local-path binds the PVC to that node, which is intended.

**Table engine (confirmed): InnoDB only.** Every application table in `symfony_app`, `spring_app` and `spring_staging` is InnoDB. MyISAM is not crash-safe: a commit would not be durable on the standby, so RPO 0 and `mysqldump --single-transaction` both depend on InnoDB. Phase 0 converts anything else before the rehearsal. The server refuses new MyISAM tables (`disabled_storage_engines=MyISAM`). System schemas are out of scope. Check, and expect a single row `InnoDB`:

```sql
SELECT engine, COUNT(*) FROM information_schema.tables
WHERE table_schema IN ('symfony_app', 'spring_app', 'spring_staging')
GROUP BY engine;
```

### RPO 0: lossless semi-synchronous standby

The primary (`mysql-0` on `k3s-prod`) waits for the standby (`mysql-standby-0` on `k3s-nonprod`, a different VM and ideally a different physical host) to **receive and write each transaction to its relay log** before the commit returns to the app. If the prod node dies, every acknowledged commit is already on the standby.

```ini
# primary (my.cnf, conf.d/replication.cnf)
plugin-load-add = semisync_source.so
rpl_semi_sync_source_enabled = ON
rpl_semi_sync_source_wait_point = AFTER_SYNC        # "lossless": no phantom reads after failover
rpl_semi_sync_source_wait_for_replica_count = 1
rpl_semi_sync_source_timeout = 4294967295           # never silently fall back to async (strict RPO 0)
sync_binlog = 1
innodb_flush_log_at_trx_commit = 1

# standby
plugin-load-add = semisync_replica.so
rpl_semi_sync_replica_enabled = ON
super_read_only = ON
sync_relay_log = 1
```

- **Cost:** one network round trip per commit between the two VMs (about 0.2–1 ms in one datacenter). That is negligible even at 1000 rps.
- **The trade-off of strict RPO 0:** if the standby is down, **writes block** instead of being acknowledged without a copy. This is intended. The alert `rpl_semi_sync_source_status = OFF` or "waiting sessions > 0" pages straight away. The documented emergency switch is to set `rpl_semi_sync_source_enabled=0`, which means accepting RPO > 0 until the standby is back, and needs a person to decide.
- **Monitoring:** mysqld-exporter on both; alerts on replication stopped, `Seconds_Behind_Source > 30`, and semi-sync status OFF.
- **Backups run on the standby** (dumps and binlog streaming), so they never load the primary.

### Prod node lost: recovery runbook (target ≤ 1 h, rehearsed every quarter)

0. **Wait up to 10 minutes first:** after a host failure, Yandex Cloud restarts the VM elsewhere in the zone on its own (you get a failure email). If `k3s-prod` comes back, check replication and stop here; no data was lost and nothing has to be promoted.
1. **Fence (5 min):** confirm `k3s-prod` is really gone, then **stop it** (`yc compute instance stop k3s-prod`, or the console), so it can't come back as a second writable primary.
2. **Promote the standby (5 min):** `STOP REPLICA; RESET REPLICA ALL; SET GLOBAL super_read_only = OFF; SET GLOBAL rpl_semi_sync_source_enabled = OFF;` (no replica exists yet). Data loss: none.
3. **Rebuild the control plane (20–30 min):**
   - **Zone still up:** `tofu apply -replace='yandex_compute_instance.vm["k3s-prod"]'`. The replacement VM gets the same private IP and the same static public IP, because both are in Terraform, and the data disk is re-attached. **Wipe the old MySQL data directory on it before the database pods start** (the promoted standby is now the only primary). cloud-init starts an empty k3s, so `systemctl stop k3s`, then run `k3s server --cluster-reset --cluster-reset-restore-path=<latest S3 snapshot> --etcd-s3 ...` and start it again; `k3s-nonprod` reconnects.
   - **Whole zone `ru-central1-a` down** (beyond the confirmed single-node requirement, so not held to the 1 h target): the data is safe, because the standby in zone `e` has every commit. etcd still has a majority on `k3s-nonprod` and `k3s-d`, so the API stays up and no snapshot restore is required. Static IPs are zonal and `k3s-nonprod` has no public address, so the public apps stay down until zone `a` returns. Admins reach the standby, GitLab and staging through the VPN. Apply the `failover` overlay so the MySQL Service selects the standby. When zone `a` returns, rebuild `k3s-prod` there from Terraform; it keeps its public IP and rejoins etcd.
4. **Point the apps at the promoted database:** the Flux overlay `failover` switches the `mysql` Service selector to the standby pod. Apps and platform pods reschedule onto the new node. Flux and the registry pulls bring everything back.
5. **Verify** with smoke tests and dashboards, then **restore redundancy:** create a new standby on the new prod node, seeded from the promoted primary with a dump (200 MiB, minutes), and turn semi-sync on again. Swap the roles back in a quiet hour if you want the primary on the prod node again.

Until a second prod node exists, CI and staging are scaled to 0 during an incident to make room on `k3s-nonprod` for the prod pods.

**Users and schemas:** one schema and one user per service, with least privilege:

```sql
CREATE DATABASE symfony_app;  CREATE USER 'symfony'@'%' IDENTIFIED BY '...';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, ALTER, INDEX, DROP, REFERENCES ON symfony_app.* TO 'symfony'@'%';
CREATE DATABASE spring_app;   CREATE USER 'spring'@'%'  IDENTIFIED BY '...';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, ALTER, INDEX, DROP, REFERENCES ON spring_app.*  TO 'spring'@'%';
-- staging Java: own schema, no access to prod schemas, hard caps so it cannot crowd out prod
CREATE DATABASE spring_staging;
CREATE USER 'spring_staging'@'%' IDENTIFIED BY '...'
  WITH MAX_USER_CONNECTIONS 15 MAX_QUERIES_PER_HOUR 200000;
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, ALTER, INDEX, DROP, REFERENCES ON spring_staging.* TO 'spring_staging'@'%';
CREATE USER 'backup'@'%' IDENTIFIED BY '...';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, RELOAD, PROCESS, LOCK TABLES, REPLICATION CLIENT, BACKUP_ADMIN ON *.* TO 'backup'@'%';
```

**Confirmed:** each app has its own schema, so the per-schema users above match today's layout. If the Java service needs to read PHP data while it takes over PHP features, grant `spring` a temporary `SELECT` on `symfony_app.*` and revoke it when PHP is retired. Avoid cross-schema writes.

**Staging schema on the shared instance.** This was chosen over a second MySQL to save about 1.5 GiB. The risks and how we limit them:
- **Load:** staging can use the prod buffer pool and I/O. We limit this with `MAX_USER_CONNECTIONS` and a Hikari pool of 5 in staging, and by keeping staging load tests off this instance. A slow-query alert on the `spring_staging` user shows when staging hurts prod.
- **Blast radius of migrations:** a broken Flyway or Liquibase migration in staging can only touch `spring_staging` because of the grants. However, a long `ALTER` still holds metadata locks and uses I/O on the shared server. Run heavy migrations outside peak hours.
- **Credentials:** the staging Secret holds only the `spring_staging` credentials. NetworkPolicy allows `staging` to reach MySQL, so the grants are the real boundary. Never reuse prod passwords.
- **MySQL version upgrades** affect staging and prod at the same time, so staging cannot be used to rehearse a MySQL upgrade. Rehearse those in a throwaway pod restored from backup.
- **Data:** refresh `spring_staging` from the nightly `spring_app` dump through an anonymizing step: a CronJob runs `mysqldump spring_app | sed/SQL masking | mysql spring_staging`, or uses seed fixtures if prod data must never leave prod (open question).
- **Load tests (needed to validate the 1000 rps target):** never run them against the shared instance. The data is only about 200 MiB, so a **temporary MySQL pod** in `staging` restores from last night's dump in under a minute. Point staging Spring at it for the test, then delete it.
- **When to switch to a permanent dedicated staging MySQL** (a 1 GiB StatefulSet on `k3s-nonprod`): if staging needs a different MySQL version or config, or compliance forbids prod and test data sharing a server.

**Backups (3-2-1), using the S3 buckets that are available:**
1. A `mysqldump --single-transaction` CronJob, compressed and uploaded to S3. The data is about 200 MiB, so a dump takes seconds and comes to about 30–50 MB compressed, which makes **hourly dumps** cheap. Keep 48 hourly, 14 daily and 8 weekly copies through bucket lifecycle rules. Switch to `mydumper` only if the data grows past about 10 GB.
2. Binary logs streamed continuously to S3 (a sidecar running `mysqlbinlog --read-from-remote-server --raw --stop-never`, with files uploaded every 5 min) for **point-in-time recovery from logical errors**. RPO 0 for node loss comes from the semi-sync standby, not from this.
3. **A restore test once a month** into a scratch namespace, automated as a CronJob that restores and checks row counts.

Key `my.cnf` settings: `default_storage_engine=InnoDB`, `disabled_storage_engines=MyISAM`, `gtid_mode=ON`, `enforce_gtid_consistency=ON`, `binlog_expire_logs_seconds=604800`, `innodb_buffer_pool_size=1G`, `max_connections=300`. The php-fpm children plus the Hikari pools must stay under `max_connections`.

```yaml
# mysql StatefulSet (excerpt)
apiVersion: apps/v1
kind: StatefulSet
metadata: { name: mysql, namespace: data }
spec:
  serviceName: mysql
  replicas: 1
  selector: { matchLabels: { app: mysql } }
  template:
    metadata: { labels: { app: mysql } }
    spec:
      priorityClassName: prod-critical
      terminationGracePeriodSeconds: 120
      containers:
        - name: mysql
          image: mysql:8.4
          envFrom: [{ secretRef: { name: mysql-root } }]
          resources:
            requests: { cpu: 500m, memory: 2Gi }
            limits:   { cpu: "2",  memory: 2Gi }
          readinessProbe: { exec: { command: ["mysqladmin", "ping", "-h", "127.0.0.1"] }, periodSeconds: 10 }
          volumeMounts:
            - { name: data, mountPath: /var/lib/mysql }
            - { name: config, mountPath: /etc/mysql/conf.d }
      volumes: [{ name: config, configMap: { name: mysql-config } }]
  volumeClaimTemplates:
    - metadata: { name: data }
      spec: { accessModes: [ReadWriteOnce], storageClassName: local-path, resources: { requests: { storage: 50Gi } } }
```

---

## 4. PHP Symfony (php-fpm + nginx)

**Pattern: one Deployment, two containers (php-fpm + nginx) per pod.**
- Separate Deployments would need a Service hop for every request, and nginx would need the static files over a shared RWX volume. Neither is worth it.
- **Static assets:** CI builds `app-php:<sha>` (code + vendor + warmed cache) and `app-nginx:<sha>` (`FROM nginx`, with `COPY --from=php-build /app/public /app/public`). Both get the same tag and the same commit, so they never drift apart. nginx serves `/app/public` and passes `*.php` to `127.0.0.1:9000`.
- **The separate nginx front proxy goes away.** Traefik takes over its job (TLS, host routing, proxying to Spring Boot). The sidecar nginx only translates HTTP to FastCGI. Move any custom rules from the old nginx config (rewrites, upload size, headers) into the sidecar config or Traefik Middlewares.
- **Sessions:** pods are stateless, so sessions must move off the local disk. Use Symfony's `PdoSessionHandler` against MySQL (no new component). Add a small Redis (64–128 MB) only if session load is high.
- **Files on disk (confirmed: logs and some generated files, no uploads):**
  - **Logs:** point Monolog at `php://stderr` with a JSON formatter instead of `var/log/*.log`. Alloy collects them into Loki. No log volume, and nothing fills the container disk.
  - **Generated files that can be recreated** (cache, temporary exports): write them to an `emptyDir` mounted at `var/tmp`, with a `sizeLimit` (for example 512 Mi). They disappear when the pod restarts.
  - **PDF reports (confirmed as the generated files):** treat them as data that must be kept. Write each PDF to **S3** and only show "report ready" to the user after `PutObject` succeeds. That keeps RPO 0 for reports too, since S3 confirms the write as durable. Bucket `reports`, keys `reports/<yyyy>/<mm>/<id>.pdf`. **Retention (confirmed: several months):** a lifecycle rule deletes objects after **180 days** (adjust to the exact period), and old versions after 30 days. Versioning protects against accidental overwrites and deletes. The bucket belongs to neither app: when PHP is retired, the Java service (or a small download endpoint) keeps serving existing reports until they expire. General pattern: write them to **S3** (S3 storage is available) through Flysystem's `league/flysystem-aws-s3-v3` adapter, and serve them by redirecting to a presigned URL. With 2 replicas, local disk doesn't work: a file written by one pod is invisible to the other. A RWX volume would need NFS or Longhorn, which we are avoiding.
  - Root filesystem `readOnlyRootFilesystem: true`, with only `var/tmp` (and `var/cache` if it isn't fully warmed at build time) writable. This shows straight away whether anything else writes to disk.
- **Config and secrets:** `APP_ENV=prod` and non-secret settings go in a ConfigMap. `APP_SECRET`, `DATABASE_URL` and mailer DSNs go in a Secret. Inject them as real environment variables. Do **not** bake `.env.local.php` with secrets into the image. Warm the cache at build time (`bin/console cache:warmup` with a placeholder env). Set `opcache.validate_timestamps=0`.
- **Migrations:** `doctrine:migrations:migrate --no-interaction` runs as a Helm pre-upgrade hook Job (or a Flux Kustomization dependency) before the new pods start. Migrations must stay backward-compatible for one release because rolling updates run old and new code side by side.
- **Probes:** readiness is an nginx `/healthz` that calls a lightweight Symfony route. Liveness is a php-fpm `ping.path` through `cgi-fcgi`, or just a TCP check on 9000.
- Set `pm = static`, with `pm.max_children` = memory limit ÷ average worker RSS (measure it on the current VM).
- **Scaling (confirmed: PHP traffic will not grow):** a **fixed 2 replicas**, with no HPA, for availability during rolling updates and node maintenance. Size them once from today's peak and leave them alone. All growth headroom on the prod nodes is reserved for the Java service. A `PodDisruptionBudget` with `minAvailable: 1` keeps one PHP pod up during node drains.
- **Lifecycle (confirmed: the PHP app is winding down and will be replaced by the Java service as Java traffic grows):**
  - **Minimum migration effort.** Do only what running in Kubernetes requires: containerize, logs to stderr, PDFs to S3 (needed for RPO 0 anyway), and sessions in MySQL (needed for 2 replicas). No refactoring, no new features in the PHP deployment, no PHP-specific monitoring beyond the basics.
  - **Gradual replacement through routing:** when the Java service takes over a feature, add a more specific path rule in the Ingress (for example `app.innometrica.pro/reports` → Spring) ahead of the catch-all `/` → Symfony. That is a GitOps merge request, rolled back by reverting it. Users keep the same URLs.
  - **Retirement** (phase 7): once no PHP routes remain, archive a final dump of `symfony_app` and the PDF bucket's index to S3. Then delete the Deployment, the `symfony` MySQL user and the schema, and give the freed resources to the Java HPA.

```nginx
# nginx sidecar: default.conf
server {
  listen 8080;
  root /app/public;
  client_max_body_size 20m;
  location / { try_files $uri /index.php$is_args$args; }
  location ~ ^/index\.php(/|$) {
    fastcgi_pass 127.0.0.1:9000;
    include fastcgi_params;
    fastcgi_param SCRIPT_FILENAME /app/public/index.php;  # path inside the php-fpm container
    internal;
  }
  location ~ \.php$ { return 404; }
}
```

---

## 5. Spring Boot

- **JVM memory:** set memory request = limit = 1 Gi and `JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=75 -XX:+ExitOnOutOfMemoryError"`. The JVM detects cgroup v2 limits from JDK 17 on, so heap is about 768 MB, leaving about 256 MB for metaspace, threads and direct buffers. Check real usage with `/actuator/metrics/jvm.memory.used` and the container RSS before tightening.
- **CPU:** no CPU limit (CFS throttling slows startup and GC). If a limit is required, set `-XX:ActiveProcessorCount=2` so GC and pool thread counts stay sane.
- **Probes:** Spring Boot Actuator enables the probe groups automatically on Kubernetes.

```yaml
startupProbe:   { httpGet: { path: /actuator/health/liveness,  port: 8080 }, periodSeconds: 5, failureThreshold: 36 }  # up to 3 min to start
livenessProbe:  { httpGet: { path: /actuator/health/liveness,  port: 8080 }, periodSeconds: 10 }
readinessProbe: { httpGet: { path: /actuator/health/readiness, port: 8080 }, periodSeconds: 5 }
lifecycle: { preStop: { exec: { command: ["sleep", "5"] } } }
```

- Set `server.shutdown=graceful` and `spring.lifecycle.timeout-per-shutdown-phase=20s`.
- Do not put the database in the liveness group. A database outage should not restart every pod.
- Hikari `maximum-pool-size=10` per replica.
- Expose `/actuator/prometheus` on a separate management port (8081) that the Ingress does not route to.

### Scaling from 100 rps (today's peak) to 1000 rps (target)

- **Measure first.** CPU per request decides everything. On the current VM, divide the Java process CPU seconds by the number of requests over a busy hour. As a rule of thumb, a typical Spring CRUD endpoint uses **2–10 ms of CPU per request**:

| CPU per request | 100 rps | 1000 rps (at 60% target utilization) |
|---|---|---|
| 2 ms | 0.2 cores | ~3.5 cores |
| 5 ms | 0.5 cores | ~8.5 cores |
| 10 ms | 1 core | ~17 cores |

- **Today (100 rps):** 2 replicas × 500m request is plenty. A **HorizontalPodAutoscaler** (CPU at 60%, min 2, max 3) covers one extra replica inside the current `k3s-prod` headroom. A fourth replica needs the second prod worker.
- **Toward 1000 rps:** add a **second prod worker VM** (`k3s-prod-2`, sized from the measurement, for example 4–8 cores / 8 GB, with label `tier=prod`) and raise the HPA maximum. Pod anti-affinity spreads the Spring replicas across both prod nodes, which also gives the stateless tier some HA. Because the VMs are flexible, this is a resize, not a redesign. **At 5 ms or more per request, the 1000 rps target needs more than `k3s-prod`'s 4 vCPUs, and so more than the 14 vCPUs this layout uses (the cap is 16).**
- **Pod shape at high load:** use fewer, larger pods (for example 2 cores request / 2 GiB) rather than many 0.5-core pods. Each JVM has fixed overhead (JIT, GC threads, metaspace).
- **Concurrency:** on Java 21+, `spring.threads.virtual.enabled=true` keeps blocking I/O (JDBC, HTTP clients) from tying up platform threads.
- **Database at 1000 rps:** the 200 MiB dataset stays fully in the buffer pool, so reads are cheap. The limits are connections and writes. Keep `replicas × Hikari pool` (for example 6 × 10 = 60) plus php-fpm children under `max_connections=300`. Cache hot reads (Caffeine in-process, or Redis if they must be shared). Watch the write rate and the `Threads_running` MySQL metric. MySQL CPU may need to grow from 2 to 4 cores.
- **Ingress:** Traefik handles 1000 rps with about 0.5 core; raise its CPU request to 500m. With no load balancer, the public entry point stays on `k3s-prod` even after `k3s-prod-2` is added. Traefik there forwards to Spring pods on both nodes. If the entry point itself must ever survive a node loss without the 1 h runbook, add a floating IP (keepalived/kube-vip) or a provider load balancer at that point.
- **Logging volume:** 1000 rps means about 86 million access-log lines a day (roughly 25 GB raw, about 2.5 GB compressed in S3; about 35 GB for 14 days). Storing that in S3 is cheap. The cost is Loki CPU and memory at ingestion. Keep **all** application logs and all 4xx/5xx and slow access logs. If Loki runs short at full load, sample successful Java access logs (for example 10%) instead of buying more RAM. Metrics already give exact request counts and latency.
- **Prove it before relying on it:** run a k6 load test against staging, using the temporary MySQL described in section 3, at 1.5× the target, before the traffic arrives.

### Staging (Spring Boot + nginx only)

- **Same chart, a smaller overlay:** a Kustomize overlay `overlays/staging` sets `replicas: 1`, memory 768 Mi (request = limit, heap about 576 MB), CPU request 250m and limit 1, Hikari pool 5, `SPRING_PROFILES_ACTIVE=staging`, and `DATABASE_URL` pointing at `spring_staging` on `mysql.data.svc`. Pods get `priorityClassName: staging`, a toleration for `dedicated=nonprod` and `nodeSelector: tier=nonprod`.
- **nginx:** one small Deployment (32/64 Mi) in front of Spring. It uses **the same nginx config as prod's Java route** (headers, body size, rewrites), so staging tests that config too. If prod ends up routing Spring Boot straight from Traefik with no nginx, drop the staging nginx as well and save the 64 Mi (see the open questions).
- **Promotion:** CI builds once. Flux deploys `main` to staging automatically. Prod gets the **same image digest** when a tag is promoted (a merge request to the prod overlay). Staging never builds its own images.
- **Access:** `staging-api.int.innometrica.pro` resolves only on internal DNS. It goes through the same Traefik with the wildcard certificate, and a Traefik `ipAllowList` Middleware limits it to the VPN and private subnets.
- **Off-hours (optional):** a CronJob can scale staging to 0 at night.

---

## 6. Ingress, TLS, config and secrets

- **Traefik** (bundled with k3s) with a HelmChartConfig override for redirecting HTTP to HTTPS and JSON access logs for Loki. **No load balancer (confirmed):** the public IP lands directly on `k3s-prod`. k3s ServiceLB (klipper) binds 80/443 there, and the Traefik Service uses `externalTrafficPolicy: Local`, so apps see the real client IP with no proxy-protocol setup. **ServiceLB and Traefik run only on `k3s-prod`**: only that node carries the label `svccontroller.k3s.cattle.io/enablelb=true`, and Traefik's nodeSelector matches it. Non-prod has no public address, so the entry point is not moved there.
- **Public IPs:** on Yandex Cloud, static IPs are self-service (`yandex_vpc_address`, with deletion protection), so **Terraform creates two**: one for `k3s-prod` (apps) and one for `k3s-d` (OpenVPN). `k3s-nonprod` and `gitlab` use the NAT gateway and are reached only through the VPN. Attaching an address to a replacement VM is part of `tofu apply`, with no ticket. A static IP is **zonal**: it can only be attached to a VM in its own zone. The `web` security group allows 80/443 from the internet on `k3s-prod` only, and the `vpn` group allows 1194/udp. Yandex Cloud's one-to-one NAT preserves the client source IP, so `externalTrafficPolicy: Local` and the `ipAllowList` Middlewares work as intended.
- **One VPC** (`innometrica`) with three zonal subnets, one route table and one NAT gateway. A second network is not required: prod, non-prod, GitLab and the VPN share it, and the security groups separate public 80/443 from VPN-only access.
- **Zone `ru-central1-a` down:** the prod public IP cannot move to zone `e`, and non-prod is not given a public address to stand in for it. Public apps wait until the zone returns. Admins keep working through the VPN.
- **cert-manager** with a `ClusterIssuer` for Let's Encrypt. Public app hosts (`app`, `api`) use **HTTP-01**, which needs no DNS API, only the A record pointing at `k3s-prod`. **This replaces today's manually triggered Let's Encrypt renewals.** cert-manager renews automatically about 30 days before expiry. Manual renewal gets riskier from here: Let's Encrypt stopped sending expiry reminder emails in 2025 and is moving toward shorter certificate lifetimes, so a forgotten manual run means an outage. The Grafana alert "certificate expires in under 14 days" remains as a safety net. VPN-only hosts (staging, Grafana) use the wildcard `*.int.innometrica.pro` from a DNS-01 issuer with `cnameStrategy: Follow`, through the delegated challenge zone (see section 9). Use a staging issuer first. The challenge-zone API token is stored as a SOPS Secret.
- **Routing:** `app.innometrica.pro` → php pod nginx `:8080`. `api.innometrica.pro` (or `app.innometrica.pro/api`) → Spring Boot `:8080`. `staging-api.int.innometrica.pro` (internal DNS only) → staging nginx → staging Spring, restricted by an `ipAllowList` Middleware. Use standard `Ingress` objects, so we can switch to Gateway API later without rewriting the apps.
- **Secrets:** SOPS-encrypted `Secret` manifests in the deploy repo. The age private key exists only in the cluster (a Flux decryption secret) and offline in the team password manager. Rotate database passwords by updating the Secret and running a rolling restart. Turn on k3s `--secrets-encryption` for encryption at rest.
- **ConfigMaps:** one per app. Add a checksum annotation (Helm) or a Kustomize `configMapGenerator` hash so that config changes trigger a rollout.

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: symfony
  namespace: apps
  annotations: { cert-manager.io/cluster-issuer: letsencrypt-prod }
spec:
  tls: [{ hosts: [app.innometrica.pro], secretName: app-tls }]
  rules:
    - host: app.innometrica.pro
      http:
        paths:
          - { path: /api, pathType: Prefix, backend: { service: { name: spring, port: { number: 8080 } } } }
          - { path: /,    pathType: Prefix, backend: { service: { name: symfony, port: { number: 8080 } } } }
```

---

## 7. GitLab Runner and CI builds

**Executor:** Kubernetes executor, installed with the `gitlab/gitlab-runner` Helm chart into namespace `ci`. Job pods get a toleration for the `dedicated=nonprod` taint and a `nodeSelector` for `tier=nonprod`, so **CI never lands on `k3s-prod`**. CI shares that node with staging and the MySQL standby and is held to its quota.

**Why we are leaving DinD:** DinD needs `privileged: true`. A privileged container is effectively root on the node: it can mount host disks, load kernel modules and escape the container. Anyone who can edit a `.gitlab-ci.yml` would effectively have root on that node, and from there access to its kubelet credentials.

| Builder | Privileged? | Notes |
|---|---|---|
| DinD | Yes | Most compatible (`docker build`, `docker compose` in tests). Allowed only on the tainted CI node, during the transition. |
| **BuildKit rootless** (`moby/buildkit:rootless`, `buildctl-daemonless.sh`) | No (needs `seccomp`/`apparmor` Unconfined, or user namespaces) | **Recommended.** Same Dockerfile semantics as `docker build`, with good layer caching through `--export-cache type=registry`. |
| Buildah (`--isolation chroot`) | No | Good alternative, Red Hat lineage. |
| Kaniko | No | Google archived the project in 2025. Only Chainguard's fork is maintained, so avoid it for new work. |

Jobs that need `docker compose` or Testcontainers (for example Spring integration tests against MySQL) can use **GitLab CI `services:`** (`mysql:8.4` as a sidecar) instead of DinD. Keep a single `dind` runner tag for anything left over, and remove it once migration is done.

```yaml
# gitlab-runner Helm values (excerpt)
gitlabUrl: https://gitlab.int.innometrica.pro
concurrent: 1
rbac: { create: true }
nodeSelector: { tier: nonprod }
tolerations: [{ key: dedicated, value: nonprod, effect: NoSchedule }]
runners:
  config: |
    [[runners]]
      [runners.kubernetes]
        namespace = "ci"
        privileged = false          # a separate runner with tag "dind" sets true during transition
        cpu_request = "1500m"
        cpu_limit = "2500m"
        memory_request = "2560Mi"
        memory_limit = "3584Mi"
        service_cpu_request = "1"
        service_cpu_limit = "1500m"
        service_memory_request = "1536Mi"
        service_memory_limit = "2Gi"
        helper_memory_limit = "128Mi"
        priority_class_name = "ci-low"
        [runners.kubernetes.node_selector]
          tier = "nonprod"
        [runners.kubernetes.node_tolerations]
          "dedicated=nonprod" = "NoSchedule"
```

```yaml
# .gitlab-ci.yml build job with rootless BuildKit
build:
  image: { name: moby/buildkit:rootless, entrypoint: [""] }
  variables: { BUILDKITD_FLAGS: --oci-worker-no-process-sandbox }
  script:
    - mkdir -p ~/.docker && echo "{\"auths\":{\"$CI_REGISTRY\":{\"auth\":\"$(printf '%s:%s' "$CI_REGISTRY_USER" "$CI_REGISTRY_PASSWORD" | base64 -w0)\"}}}" > ~/.docker/config.json
    - buildctl-daemonless.sh build --frontend dockerfile.v0 --local context=. --local dockerfile=.
        --output type=image,name=$CI_REGISTRY_IMAGE/php:$CI_COMMIT_SHA,push=true
        --export-cache type=registry,ref=$CI_REGISTRY_IMAGE/cache:php --import-cache type=registry,ref=$CI_REGISTRY_IMAGE/cache:php
```

**Throughput (confirmed: typical build about 5 minutes, several builds a day):** with `concurrent = 1`, the runner finishes about 12 builds an hour, far more than several a day. A pipeline that builds the Java, PHP and nginx images runs those jobs one after another; BuildKit's registry cache keeps rebuilds of unchanged images to seconds. If jobs often wait in the queue for more than 5 minutes (GitLab shows this as the "queued duration" metric), the next step is a larger vCPU/RAM budget for `k3s-nonprod`, or a dedicated CI node, with `concurrent` and the `ci` quota raised together; plan about 4 GiB per extra job slot.

**Registry:** use the GitLab Omnibus registry (`registry_external_url`). Turn on cleanup policies (keep the last 10 tags plus semver tags), or the GitLab VM disk will fill up. Production and staging pull with a read-only **deploy token**, stored as an `imagePullSecret` in `apps` and `staging`.

**Isolating CI from production and staging (defense in depth):**
1. **A separate non-prod node with a taint** (main control). Only CI, staging and the MySQL standby tolerate it.
2. **PriorityClasses:** `prod-critical` (1000000, MySQL and ingress), `prod` (100000, apps), `staging` (10000), `ci-low` (1000, `preemptionPolicy: Never`). Under memory pressure on the non-prod node, the kubelet evicts CI first, then staging, never the standby.
3. **ResourceQuota + LimitRange** in `ci`: `requests.cpu: 2600m`, `limits.cpu: 4500m`, `requests.memory: 4352Mi`, `limits.memory: 5888Mi`, `pods: 4`. The staging quota is in section 2. A runaway build is OOM-killed inside its quota instead of touching the standby.
4. A **NetworkPolicy** in `ci` that denies traffic to `apps`, `staging` and `data`, and allows egress to the internet and GitLab only.
5. The runner ServiceAccount gets RBAC only in `ci`. Deploys go through Flux, so CI never holds production credentials.

---

## 8. Namespaces, network policies, observability, backups

**Namespaces:** `apps` (prod Symfony and Spring, on `k3s-prod`), `staging` (Spring and nginx, on `k3s-nonprod`), `data` (MySQL, backup CronJobs), `ci` (runner and jobs, on `k3s-nonprod`), `monitoring`, `cert-manager`, `flux-system`, `velero`, and `kube-system` (Traefik, CoreDNS).

**NetworkPolicies** (enforced by the kube-router controller built into k3s):
- In every namespace: default-deny ingress.
- `apps`: allow traffic in from Traefik (`kube-system`) and vmagent. Allow out to `data/mysql:3306`, DNS, SMTP and external APIs.
- `staging`: allow traffic in from Traefik and vmagent. Allow out to `data/mysql:3306` and DNS. Deny traffic to `apps` and `ci`. Point external APIs at sandbox endpoints where they exist.
- `data`: allow in on 3306 from `apps` and `staging` only, plus the backup Jobs. MySQL grants keep staging inside `spring_staging`.
- `ci`: see section 7.

**Observability:**
- **Metrics:** VictoriaMetrics single-node + vmagent (it reads ServiceMonitor CRDs through the VM operator, or plain scrape configs to avoid the operator), node-exporter, kube-state-metrics, mysqld-exporter, php-fpm exporter sidecar and Spring `/actuator/prometheus`. Also scrape the GitLab VM's built-in exporters remotely.
- **Logs (requirement: collected and viewable for at least a week):**
  - **Sources:** an Alloy DaemonSet collects every pod's stdout/stderr (Symfony via Monolog to stderr, Spring, nginx, Traefik, MySQL error and slow logs). An **Alloy systemd service on the `gitlab` and `vpn` VMs** ships journald, GitLab logs (`/var/log/gitlab`) and OpenVPN connect/disconnect events. Kubernetes events go in too (Alloy `loki.source.kubernetes_events`).
  - **Storage:** Loki single binary with chunks and TSDB index in **S3** (`logs` bucket). The compactor deletes data after **14 days** (`retention_period: 336h`), double the minimum, so there is a buffer. The bucket's lifecycle rule (30 days) is a safety net, not the retention mechanism.
  - **Viewing:** Grafana Explore over the VPN, with saved queries per app. Alerts on log patterns (for example a burst of `level=error` or PHP fatals) go through Grafana alerting.
  - **No log is ever written only to a container's local disk.** Pod logs on the node are rotated by kubelet (10 MB × 5), but Loki holds the copy that counts.
- **Dashboards and alerts:** Grafana with alerting rules for node memory above 85%, PVC above 80% full, MySQL down, pod crash loops, certificate expiry under 14 days, and a missing or old backup (over 2 h for the hourly MySQL dump, over 26 h for the others).
- Uptime from the outside: a free external check (for example UptimeRobot or Healthchecks.io), because in-cluster monitoring dies with the node.

**Backups:**
- **S3 layout (Yandex Object Storage, `storage.yandexcloud.net`): 6 buckets, plus the Terraform state bucket.** A bucket is the unit that carries a retention lock, lifecycle rules and an access grant. So there is one per **writer**, wherever two writers need different retention or must not be able to touch each other's data:

  | Bucket | Written by | What is in it | Kept | Lock | Writer's role |
  |---|---|---|---|---|---|
  | `innometrica-mysql` | backup CronJob on the MySQL standby | `hourly/`, `daily/`, `weekly/` dumps (~30–50 MB each) and the continuous `binlog/` stream | 2 d / 14 d / 8 weeks / 8 d | 14 d | uploader (cannot delete) |
  | `innometrica-etcd` | k3s server on `k3s-prod` (`--etcd-s3`) | hourly snapshots of the cluster state, for the 1 h control-plane rebuild | 7 d | 14 d | editor (k3s prunes its own snapshots) |
  | `innometrica-gitlab` | the `gitlab` VM | `backups/` (nightly `gitlab-backup`, `gitlab-secrets.json`, `gitlab.rb`) | 30 d | 14 d | uploader |
  | `innometrica-velero` | Velero in the cluster | daily backups of every namespace's manifests and PVC files (except MySQL data) | 14 d (Velero prunes) | – | editor |
  | `innometrica-logs` | Loki | log chunks and index | 14 d (Loki compactor); 30 d safety net | – | editor |
  | `innometrica-reports` | Symfony, later Spring | the PDF reports users download | 180 d | optional (open question 8) | editor |
  | `innometrica-tfstate` | `s3-tfstate` (created by `00-state`) | Terraform state (`00-base`, `10-bootstrap`) | old versions 90 d | – | admin (versioning) |

  **Why not fewer:** each line needs a different combination of who writes, whether it can delete, and how long data is locked. `logs` and `velero` must be able to delete, so they can't share a lock with the backups. The cluster must never hold a key that can touch GitLab's backups. `etcd` is written with a key that sits on the k3s host, while `mysql` uses a key in a Kubernetes Secret, so a leak of one doesn't expose the other. `reports` is user data, not a backup. The OpenVPN CA is not in any bucket. It stays on the admin machine. Buckets cost nothing by themselves; only storage and requests are billed. The list lives in the `buckets` variable in Terraform, so merging or adding one is a one-line change.
- Each writer is its own **service account with its own static access key and a role on its bucket only**. Writers that never delete get `storage.uploader`, which can upload but not delete. **Versioning on every bucket; Object Lock in COMPLIANCE mode** on the three backup buckets, so ransomware or a bad script cannot wipe the backups. All buckets use **SSE-KMS** with one KMS key. Object Storage keeps data in the `ru-central1` region, spread across its zones, so it survives the loss of any VM or zone, but not a provider-wide incident. A weekly copy to a second provider is optional (open question 1).
- **Velero** + Kopia node agent → S3 (`velero` bucket). Daily backup of all namespaces (manifests + PVCs, *excluding* the MySQL data PVC, which is covered by the dumps and binlogs). Keep 14 days.
- **Git as the source of truth:** the Flux repo is the cluster definition. A rebuild means: install k3s, bootstrap Flux, restore the SOPS key, restore MySQL.
- **GitLab:** `gitlab-backup create` nightly, uploaded straight to S3 by Omnibus (`gitlab_rails['backup_upload_connection']`). Copy `/etc/gitlab/gitlab-secrets.json` + `gitlab.rb` off-host as well (age-encrypted, to `backups/` in the `gitlab` bucket). These are separate from the backup tarball and are **required** to restore.
- **k3s state:** embedded etcd snapshots every hour straight to S3 (`--etcd-snapshot-schedule-cron='0 * * * *' --etcd-s3 ...`), used by the 1 h RTO rebuild runbook.
- Write a **runbook** for "prod node lost" and practice it once before go-live.

---

## 9. VPN access and certificates (GitLab, registry, OpenVPN)

### Network exposure

| Endpoint | Reachable from | Certificate |
|---|---|---|
| App ingress (`app.innometrica.pro`, `api.innometrica.pro`) | Internet | Let's Encrypt (cert-manager, HTTP-01 or DNS-01) |
| `staging-api`, Grafana | VPN only | Let's Encrypt (cert-manager, **DNS-01**) |
| GitLab UI/SSH, **registry** | VPN + cluster nodes (private network). **No public address.** | Let's Encrypt (**DNS-01**, on the GitLab VM) |
| k8s API `:6443` | VPN + cluster nodes + GitLab VM | k3s's own CA (managed by k3s) |
| OpenVPN `:1194/udp` on the `vpn` VM | Internet | **easy-rsa** (private CA, trusted only by OpenVPN) |

### GitLab without a public address

- **Let's Encrypt still works:** DNS-01 needs only a public domain (with the challenge delegated to an API-capable zone, below) plus **outbound** HTTPS from the GitLab VM to Let's Encrypt and that zone's API. No inbound connection is ever made.
- **Outbound access the GitLab VM needs** (through the VPC's NAT gateway, created by Terraform): Let's Encrypt (`acme-v02.api.letsencrypt.org`), the DNS provider API, OS and GitLab package repositories, SMTP for notifications, and any webhook targets. Nothing inbound from the internet.
- **What stops working:** inbound webhooks from outside (for example GitHub pushing to GitLab), contributors without VPN access, and GitLab Pages or a public registry. Pull mirroring *from* GitHub still works because GitLab makes that connection itself.
- **Runners and Flux** reach GitLab over the private network, and k3s nodes pull images from `registry.int.innometrica.pro` directly. None of this goes through the VPN.
- **Name resolution:** `*.int.innometrica.pro` resolves to private IPs through an internal resolver (dnsmasq/Unbound on the `vpn` VM, or the router), pushed to VPN clients and configured on the k3s nodes. CoreDNS forwards `int.innometrica.pro` to it, so CI jobs resolve the registry too.

### Domain usage (`innometrica.pro`)

| Name | Public DNS | Internal DNS | Certificate |
|---|---|---|---|
| `app.innometrica.pro`, `api.innometrica.pro` | A → public IP of `k3s-prod` | – | Let's Encrypt (cert-manager) |
| `gitlab.int.innometrica.pro`, `registry.int.innometrica.pro`, `staging-api.int.innometrica.pro`, `grafana.int.innometrica.pro`, `k3s.int.innometrica.pro` | **No A records**; only temporary `_acme-challenge` TXT records during issuance | A → private IPs | Let's Encrypt wildcard `*.int.innometrica.pro` (DNS-01) |
| OpenVPN endpoint | **Not under this domain** (confirmed): clients connect to the public IP (or another name) | – | easy-rsa (own CA) |

- **The VPN does not need the domain.** Clients use `remote <public-ip> 1194` in their `.ovpn` file. They trust the server through the easy-rsa CA, `remote-cert-tls server` and `verify-x509-name vpn-server name`, so no DNS name or public certificate is involved. If the public IP changes, re-issue the `.ovpn` profiles or use another DNS name you control.
- **Internal names under the public domain are safe:** they resolve only on the internal resolver. Using a wildcard keeps them out of Certificate Transparency logs, so the outside world sees only `*.int.innometrica.pro`.
### DNS is managed by hand (no API): delegate only the ACME challenge

The `innometrica.pro` zone stays managed by hand. We add **one CNAME record by hand, once**, so that Let's Encrypt looks up the challenge TXT record in a small zone that *does* have an API:

```text
; added once, by hand, in the innometrica.pro zone
_acme-challenge.int.innometrica.pro.  CNAME  _acme-challenge.innometrica-acme.dedyn.io.
; plus the public app records (rarely change)
app.innometrica.pro.  A  <k3s-prod public IP>
api.innometrica.pro.  A  <k3s-prod public IP>
```

- **Challenge zone:** a free [deSEC](https://desec.io) `dedyn.io` name (here `innometrica-acme.dedyn.io`), or any cheap separate domain at an API-capable provider (Hetzner DNS, Cloudflare, OVH, Route 53). It holds **only** the temporary TXT records, never real hosts.
- **Clients:** `lego --dns desec` on the GitLab VM (lego follows the CNAME automatically) and cert-manager in the cluster (`solvers[].dns01.webhook` for deSEC or a built-in provider, with `cnameStrategy: Follow`). One CNAME covers both `int.innometrica.pro` and `*.int.innometrica.pro`.
- **Security bonus:** the API token can only change the throwaway challenge zone. A leaked token allows issuing certificates for `*.int.innometrica.pro` only, and cannot change any real `innometrica.pro` record.
- **Alternative: self-hosted [acme-dns](https://github.com/joohoi/acme-dns)** on the `vpn` VM, plus a hand-made NS record (`acme.innometrica.pro NS vpn`) and the CNAME. This avoids a third-party account, but exposes port 53 on the edge VM. It is supported natively by cert-manager and lego.
- **Not recommended:** manual DNS-01 (`certbot --manual`, pasting TXT records every renewal). Let's Encrypt certificate lifetimes are shrinking from 90 toward 45 days, so this becomes manual work every few weeks, and a forgotten renewal breaks image pulls cluster-wide.

### Why the registry should not use a private CA

Every client of the registry must trust the CA that issued its certificate. With a private CA, that means installing the root in: k3s containerd on every node (`/etc/rancher/k3s/registries.yaml` → `tls.ca_file`), every CI image that pushes or pulls (BuildKit's `buildkitd.toml` `[registry."…"] ca=`), GitLab itself (`/etc/gitlab/trusted-certs/`, or it can't talk to its own registry), and every developer's Docker (`/etc/docker/certs.d/<host>/ca.crt`) and browser. Missing just one causes `x509: certificate signed by unknown authority` failures that are tedious to debug.

**Let's Encrypt with the DNS-01 challenge** avoids all of that. It works for hosts that are reachable only over the VPN, because Let's Encrypt checks a DNS TXT record instead of connecting to the host. Because `innometrica.pro` is managed by hand, the challenge is delegated with one CNAME (see above).

GitLab setup:
- In `gitlab.rb`: `external_url 'https://gitlab.int.innometrica.pro'`, `registry_external_url 'https://registry.int.innometrica.pro'`, and `letsencrypt['enable'] = false`. Omnibus's built-in Let's Encrypt support uses HTTP-01, which cannot work behind a VPN.
- Issue the wildcard `*.int.innometrica.pro` with `lego --dns desec --domains '*.int.innometrica.pro' --domains int.innometrica.pro` through the delegated challenge zone. A deploy hook copies it to `/etc/gitlab/ssl/<host>.crt|.key` and runs `gitlab-ctl hup nginx registry`. Use a systemd timer for renewal and alert when expiry is under 14 days.
- Use a **wildcard `*.int.innometrica.pro`** if internal hostnames should stay out of the public Certificate Transparency logs.
- DNS: the OpenVPN server pushes an internal resolver (`dhcp-option DNS`) that answers `*.int.innometrica.pro` with private IPs. Public A records pointing at private IPs are a simpler alternative, but they reveal the IP plan.

### OpenVPN certificates with easy-rsa

A small private CA used **only by OpenVPN** is enough here, and nothing else needs to trust it. That is why it can be private while GitLab and the registry use Let's Encrypt.

- **easy-rsa 3 on the admin machine**, in `~/innometrica-openvpn-ca`, outside the git repo. The scripts are [`openvpn/`](openvpn/). The CA private key never goes to a VM or to Object Storage. Only `ca.crt`, the server certificate and key, the tls-crypt-v2 server key and `crl.pem` are copied to `k3s-d`. A compromised VPN box cannot issue client certificates. The CA passphrase stays in the password manager, and a copy of the CA directory stays on an offline disk.
- **Validity:** CA 10 years, server certificate 2 years, **client certificates 1 year**. Issue **one certificate per person and device** (CN `alice-laptop`), so one lost laptop can be revoked without affecting anything else.
- **Offboarding checklist:** `easyrsa revoke <cn>` → `easyrsa gen-crl` → copy `crl.pem` to OpenVPN (it is re-read on each new connection), *and* block the user in GitLab. kubectl access ends at the same moment because it logs in through GitLab (below).
- **Optional second factor:** client certificates don't expire quickly and aren't tied to SSO, so a copied `.ovpn` file is enough to connect. Add TOTP via `auth-user-pass` + `openvpn-plugin-auth-pam.so` with `pam_google_authenticator`, so a stolen laptop alone can't connect.

```text
cd openvpn
./01-create-ca.sh                  # once, on this machine; asks for the CA passphrase
./02-issue-server.sh               # once, on this machine
./03-issue-client.sh oleg-laptop   # one profile per device, written under ~/innometrica-openvpn-ca/profiles/
./05-push-server.sh                # copies the five server files to k3s-d and starts OpenVPN
./04-revoke-client.sh oleg-laptop  # on this machine
./06-push-crl.sh                   # copies the new CRL; OpenVPN picks it up on the next connection
```

```text
# /etc/openvpn/server.conf (excerpt)
dev tun
proto udp
port 1194
ca         /etc/openvpn/pki/ca.crt
cert       /etc/openvpn/pki/server.crt
key        /etc/openvpn/pki/server.key
crl-verify /etc/openvpn/pki/crl.pem
tls-crypt-v2 /etc/openvpn/pki/tls-crypt-v2-server.key
remote-cert-tls client
tls-version-min 1.2
data-ciphers AES-256-GCM:CHACHA20-POLY1305
server 10.8.0.0 255.255.255.0
push "route 10.10.0.0 255.255.0.0"       # the VPC only (split tunnel): 10.10.1-3.0/24, one subnet per zone
push "dhcp-option DNS 10.10.3.10"         # dnsmasq on the vpn VM, answers *.int.innometrica.pro
```

The files in [`openvpn/`](openvpn/) are the ones installed on `k3s-d`: `server.conf`, `client.ovpn`, and `openvpn.nft`. The firewall is a separate `inet openvpn` table. Clients may reach the VPC (`10.10.0.0/16`) and, on the VPN host itself, only DNS and SSH. They are not NATed and cannot use the host as an internet gateway. k3s rules are left in place.

**Operational gotchas:**
- **An expired CRL locks everyone out.** If `crl.pem` is past its `nextUpdate`, OpenVPN rejects **every** client. Generate it with `EASYRSA_CRL_DAYS=365`, regenerate it on every revocation, and alert when it is within 30 days of expiry (a node-exporter textfile metric works).
- **Certificate expiry:** keep a list of client certificate expiry dates (`openssl x509 -enddate`) and alert 30 days ahead on the server certificate and the CA.
- **Break-glass:** keep one admin VPN certificate *and* SSH access from a fixed IP allowlist, sealed in the password manager. A broken OpenVPN must not block the very access needed to fix it.
- **If you want SSO-bound VPN later:** OpenVPN can check GitLab logins through an auth plugin (OIDC or LDAP). WireGuard (optionally with Headscale) is lighter than OpenVPN, if the VPN technology is still open.

### Kubernetes API access over the VPN

- k3s server flags: `--node-ip=<private IP>`, `--tls-san=k3s.int.innometrica.pro`. The `internal` security group allows `6443/tcp`, `10250` (kubelet) and SSH only from the VPC (`10.10.0.0/16`) and the VPN client subnet (`10.8.0.0/24`). Nothing but 80/443 is reachable from the internet.
- **kubectl authentication through GitLab OIDC**: `--kube-apiserver-arg=oidc-issuer-url=https://gitlab.int.innometrica.pro`, `oidc-client-id=k3s`, `oidc-username-claim=nickname`, `oidc-groups-claim=groups_direct`, with `kubelogin` on admins' laptops. These flags are added in phase 2, once GitLab exists, as a drop-in `/etc/rancher/k3s/config.yaml.d/oidc.yaml` followed by `systemctl restart k3s`; the Terraform-rendered `config.yaml` stays untouched. RBAC maps GitLab groups: `infra` → `cluster-admin`, `developers` → `view` in `apps` and `edit` in `staging`. One identity (GitLab) covers the VPN certificate, kubectl and GitLab itself. The k3s admin kubeconfig stays on the server for break-glass only.
- The GitLab Runner and Flux run inside the cluster and reach GitLab over the private network, not the VPN.

## 10. Infrastructure as code (Terraform) and GitOps (Flux)

**The boundary:** Terraform builds everything up to "the cluster exists and Flux is bootstrapped". Flux owns everything *inside* the cluster. Terraform never manages Kubernetes objects after the bootstrap, so the two tools never fight over the same resources.

| Layer | Tool | Contents |
|---|---|---|
| VPC, 3 zonal subnets, NAT gateway, route table, security groups, static public IPs, VMs, separate data disks with daily snapshots | Terraform, `yandex-cloud/yandex` provider | `k3s-prod`, `k3s-nonprod`, `gitlab`, `k3s-d`, with zones and private IPs from the `vms` variable |
| Object Storage buckets, lifecycle rules, Object Lock, SSE-KMS, one service account and static key per writer | Terraform, `yandex-cloud/yandex` provider | `mysql`, `etcd`, `gitlab`, `velero`, `logs`, `reports` (section 8) |
| OS bootstrap | cloud-init, **first boot only** | `ops` user and SSH keys, data disk mount, internal DNS, the k3s install (`cluster-init` on `k3s-prod`, the other two servers join it), swap on the GitLab VM, dnsmasq and OpenVPN config on `k3s-d`. Terraform ignores later edits of this user-data, so a running VM does not install k3s by itself |
| GitLab Omnibus and OpenVPN certificates | cloud-init plus the scripts in [`openvpn/`](openvpn/) | `gitlab.rb` and the lego timer on the GitLab VM. The CA is built on the admin machine. `05-push-server.sh` copies the server files to `k3s-d`. Not Terraform, because these are configuration files, not infrastructure |
| Flux bootstrap | Terraform `fluxcd/flux` provider (`flux_bootstrap_git`), **after GitLab is up** | Installs Flux and points it at the `fleet` repo in GitLab |
| Everything in the cluster | **Flux** | Traefik config, cert-manager, monitoring, Velero, MySQL, apps, quotas, NetworkPolicies, SOPS secrets |
| DNS (`innometrica.pro`) | **By hand** (no API) | A records for `app`/`api`, the one `_acme-challenge` CNAME. Documented in the repo as the expected state |

**Terraform layout and state:** the code is in [`docs/infra/`](infra/), next to this plan. It passes `tofu validate`, and an offline plan against a mocked provider (`tofu test` in `00-base`) creates all resources without cloud credentials.
- Stacks applied in order:
  1. `infra/00-state` (once, local state): the versioned `innometrica-tfstate` bucket and the `s3-tfstate` account with a static key. The operator account already exists and is not created here.
  2. `infra/00-base`: network, security groups, static IPs, VMs with cloud-init, disks and snapshots, KMS key, buckets and writer keys.
  3. **Confirm k3s**, over the VPN. `10-bootstrap` does not install it. On each server, `systemctl is-active k3s` must be `active`. If the unit is missing, cloud-init already wrote `/etc/rancher/k3s/config.yaml` and will not try again. Run [`k3s/01-install-prod.sh`](k3s/01-install-prod.sh), then `02-install-nonprod.sh`, then `03-install-k3s-d.sh`. Those scripts install `v1.35.10+k3s1` from that config. They do not rebuild the VM. Copy `/etc/rancher/k3s/k3s.yaml` from `k3s-prod` to `~/.kube/innometrica-prod.yaml` and set the server to `https://10.10.1.10:6443`. `kubectl get nodes` must show three `Ready` servers before the next stack.
  4. `infra/10-bootstrap`: Flux, once that kubeconfig exists, GitLab is up, and the `fleet` repo exists.
- State in **Object Storage** with native locking (`use_lockfile = true`, Terraform 1.10+ / OpenTofu 1.10+). Object Storage supports the conditional writes (`If-None-Match`) this lock relies on. If locking ever misbehaves, Yandex's documented alternative is a serverless YDB table as the DynamoDB lock. The state can't live in GitLab, because GitLab is created by this same code.
- **Provider source:** `registry.terraform.io/yandex-cloud/yandex` is spelled out because the OpenTofu registry's copy of the provider stops at 0.127. Every `registry.terraform.io` provider, including this one, is installed from Yandex's mirror. The CLI config is [`infra/terraform.rc`](infra/terraform.rc); select it with `export TF_CLI_CONFIG_FILE="$PWD/terraform.rc"` from `infra/` (or copy the same block into `~/.terraformrc`).
- **Credentials:** `YC_TOKEN` is the IAM token of the existing operator account. The provider reads it from the environment. `00-state` creates `s3-tfstate` and its static key; that key, not the token, signs the S3 state backend (`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`). No second operator account and no `yc iam key create`.
- **First apply:** `cd 00-state && terraform init && terraform apply -var cloud_id=… -var folder_id=…`. Export `state_access_key` and `state_secret_key` as `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`. Then `cd ../00-base && cp terraform.tfvars.example terraform.tfvars`, `terraform init -backend-config=backend.hcl`, `terraform plan`, `terraform apply`.
- **All addresses and settings are variables** (`00-base/variables.tf`, overridden in `terraform.tfvars`): zones and subnet CIDRs (`subnets`), the VPC and VPN ranges (`vpc_cidr`, `vpn`), every VM's role, zone, private IP, size, disks, public IP and firewall groups (`vms`), k3s version, pod and service CIDRs and kubelet reservations (`k3s`), internal DNS names (`internal_hosts`), public hostnames (`public_hosts`), buckets with retention and roles (`buckets`), lock period, snapshot schedule, and the S3 endpoint. The `.tf` files only derive from them, and the backend location is in `backend.hcl`. The only values computed rather than set are the static public IPs (Yandex assigns them) and the VPC resolver address (always the subnet's `.2`). `tofu output manual_dns_records` lists the records to add by hand.
- **Rebuilds are explicit:** changes to the Ubuntu image or the cloud-init templates are ignored on running VMs (`ignore_changes` on `user-data`). Editing the k3s installer in Git does not install k3s on a VM that already booted. A node is rebuilt only with `tofu apply -replace=…`, and its data disk survives that. Replace `k3s-prod` before the other two servers, because only it runs `cluster-init`.
- The state contains secrets (the k3s token, the per-bucket keys), so the state bucket is writable only by `s3-tfstate` and the admins. OpenTofu can also encrypt state client-side. Cloud-init user-data holds the same secrets, so k3s nodes drop pod traffic to the metadata service (`169.254.169.254`), and only admins get `compute.viewer`.
- `terraform plan` runs in GitLab CI on merge requests for review. `apply` is run by an admin over the VPN, not by CI, so CI never holds infrastructure credentials.
- Terraform has used the BSL license since 2023, which is fine for internal use. **OpenTofu** is a drop-in open-source fork; either works.

**GitOps repository (`fleet`) and promotion:**

```text
fleet/
  clusters/prod/            # Flux entry point: platform + apps Kustomizations
  clusters/prod/failover/   # recovery only: mysql Service -> standby. No public IP moves.
  platform/                 # traefik config, cert-manager, monitoring, velero, mysql
  apps/
    symfony/   base/  overlays/rehearsal/  overlays/prod/
    spring/    base/  overlays/staging/  overlays/rehearsal/  overlays/prod/
```

- **Staging (automatic):** CI pushes an image tagged `main-<timestamp>-<sha>`. A Flux `ImagePolicy` + `ImageUpdateAutomation` commits the new tag to `overlays/staging` within a minute or two. Add that automation only after the first image is in the registry (phase 2). The bootstrap installs the controllers earlier and does not commit tags before that.
- **Rehearsal:** `overlays/rehearsal` is the phase 3 copy of prod on a temporary internal hostname. It is not `overlays/prod` and it does not own `app` or `api`. Remove it before the cutover applies `overlays/prod`.
- **Prod (deliberate):** promotion is a **merge request** that copies the tested tag or digest from `overlays/staging` to `overlays/prod` (a small CI job can open it). Merging means deploying; reverting the MR means rolling back.
- Database migrations run as part of the release (a pre-deploy Job), and they must be backward-compatible (section 4).
- Flux sends notifications (success or failure per Kustomization) to the team chat or email, and alerts if a reconcile has been failing for more than 10 minutes.

## 11. Phased migration

Each phase ends at a **rollback point**. **Confirmed: the downtime budget is days**, so production moves in **one planned maintenance window**: apps and database together, with no replication from the old MySQL and no dual-running. Production keeps running on the old VMs until that window, and nothing is deleted until phase 6.

Flux, quotas, MySQL and cert-manager wait until phase 2. They need a running cluster, GitLab, and the `fleet` repo. `infra/10-bootstrap` only installs Flux; it does not install k3s, and it fails if `~/.kube/innometrica-prod.yaml` is missing. Phase 1 builds the machines and does not finish until k3s is confirmed.

| Phase | Work | Exit criteria | Rollback |
|---|---|---|---|
| **0. Prepare** | Inventory: cron jobs, workers, files written to disk, nginx rules, env vars, and the current TTL of the `app`/`api` A records. Make the apps 12-factor (env config, stdout logs, health endpoints, sessions out of local files). Containerize the apps if they are not already. Convert every application table to **InnoDB** (`ALTER TABLE … ENGINE=InnoDB`) and confirm with the engine query in section 3. | Both apps run from images against a copy of the database in a local setup. Every application table is InnoDB. The cron list and the current TTL are written down. | N/A |
| **1. Machines** | With `YC_TOKEN` set, `terraform apply` in `infra/00-state` (state bucket and `s3-tfstate`), then `infra/00-base`: VMs, network, security groups, static IPs, buckets, and first-boot cloud-init. Use the Yandex serial console until the VPN works. Build the OpenVPN CA on the admin machine with `openvpn/01-create-ca.sh` and `02-issue-server.sh`. The CA key stays in `~/innometrica-openvpn-ca`. Then `openvpn/05-push-server.sh` copies the server certificate, the CRL and the tls-crypt-v2 key to `k3s-d` and starts OpenVPN (1194/udp). dnsmasq is already configured. Then confirm k3s. Cloud-init is the only installer, and it runs once: on each server, `systemctl is-active k3s`. If that is not `active`, run `k3s/01-install-prod.sh`, then `k3s/02-install-nonprod.sh`, then `k3s/03-install-k3s-d.sh`. Copy the admin kubeconfig to the laptop. Add the hand-made `_acme-challenge` CNAME. Do not install GitLab, Flux, quotas or MySQL, and do not create another terraform account. | VPN login works. `kubectl get nodes` shows three `Ready` servers, and `etcdctl endpoint status` shows a leader. `k3s-nonprod` and `k3s-d` have their taints. `~/.kube/innometrica-prod.yaml` exists. The CA key is in `~/innometrica-openvpn-ca` on the admin machine, and it is not on a VM. | Delete the VMs. Nothing depends on them yet. |
| **2. GitLab, Flux, empty data plane** | Install GitLab, or restore a backup onto the same version. A restore may replace `/etc/gitlab/gitlab.rb`; it must not be a full-disk restore. Afterwards reinstall the DNS-01 lego timer as its own systemd unit if the restore removed it. Enable the registry. Issue the internal certificates (GitLab, registry) via DNS-01. Create the `fleet` repo. Only then `tofu apply` in `infra/10-bootstrap`, which installs Flux into the cluster from phase 1 and does not install k3s. Flux then installs SOPS, the `staging` and `ci` quotas, Traefik config, cert-manager (staging issuer), monitoring, Velero, and an empty MySQL primary plus standby. Connect the standby and turn semi-sync on before any write. Register the k8s runner and move pipelines to BuildKit. Turn on image automation only after the first image is in the registry. | Pipelines are green and images are in the registry. Dashboards show data. A Velero backup and restore test passes. Semi-sync status is ON with zero waiting sessions. A test app answers on an internal name. | Keep the old GitLab and runners. Leave the new VMs in place. |
| **3. Staging, rehearsal, certificates** | With the standby connected, load last night's prod dump into the primary only. Create `spring_staging`. Deploy staging through Flux. Deploy Symfony and Spring from `overlays/rehearsal` (internal hostname only) and run the cutover checklist against that copy, timing each step. As soon as the window date is known, lower the `app`/`api` TTL to 300 s and wait out the TTL recorded in phase 0. A few days before the window, add `location /.well-known/acme-challenge/ { proxy_pass http://<k3s-prod public IP>; }` on the **old** nginx, ahead of the certbot webroot, and stop using certbot. Switch cert-manager to the production issuer and issue the real `app`/`api` certificates while DNS still points at the old server. | Staging has been green for a week. The rehearsal is timed. Smoke tests pass on the rehearsal hostname. The production certificates are issued. The public TTL is already 300 s and every previously cached longer TTL has expired. | Delete the rehearsal and staging namespaces. Remove the ACME proxy. Production is untouched. |
| **4. Cutover window** | The checklist below, in one window. | Apps serve from the cluster. The first hourly backup is in S3. Error rate and latency stay normal for 48 h. | The checklist's rollback. Old VMs stay intact. |
| **5. Harden** | Confirm the production issuer is the one renewing certificates. Remove the `dind` runner. Tune requests from 2 weeks of real metrics. Practice restoring a lost node (section 3). | Runbooks written. Alerts tested. A restore rehearsal has been done. | – |
| **6. Decommission** | After about 2 weeks of stability: final backup of the old VMs, archive to S3, then shut them down. | The archive is in S3 and has been restored once into a scratch VM. | Restore from the archive (slow; only for a disaster). |
| **7. Retire PHP** (later, ongoing) | Move features to Java route by route (Ingress path rules through GitOps). When the last route has moved: archive the final `symfony_app` dump, remove the PHP Deployment, user and schema, and raise the Spring HPA maximum. The `reports` bucket stays, and existing PDFs are served by Java until they expire. | No traffic to Symfony for 2 weeks (Traefik metrics). | Re-add the route or Deployment from Git. Restore the schema from the archived dump. |

### Cutover window checklist

The dataset is about 200 MiB, so moving the data takes minutes. Most of the window is spent verifying.

0. **Gate.** All of these are true, or the window does not start: the engine query returns only InnoDB; the standby is connected and semi-sync is ON; `overlays/rehearsal` is removed from the Flux entry point; the real `app`/`api` certificates are in the cluster and not near expiry; the public TTL has been 300 s for at least as long as the phase 0 TTL.
1. **Announce** the window.
2. **Stop writers on the old side.** Maintenance mode on both old apps. Stop every cron and worker from the phase 0 list. Only then `super_read_only = ON` on the old MySQL. Confirm `Threads_connected` has no application users left.
3. **Move the data.** `mysqldump --single-transaction --routines --triggers --events --set-gtid-purged=OFF` from the old MySQL, piped into the in-cluster **primary only**, replacing the rehearsal copy. The standby receives the import through replication. If semi-sync is not ON, the import blocks until it is. Compare row counts and checksums per table.
4. **Point the apps at it.** Flux applies `overlays/prod`. Run pending Doctrine or Flyway migrations. Smoke-test through the cluster's own address (the public DNS still points at the old server).
5. **Switch traffic.** Change the `app`/`api` A records by hand to the `k3s-prod` public IP. Port 80 stays open on `k3s-prod` for later HTTP-01 renewals. Traefik redirects every other path to HTTPS. If the ACME proxy from phase 3 was not possible, the fallback is to copy the current certbot files (`fullchain.pem`, `privkey.pem`) into a `kubernetes.io/tls` Secret and let cert-manager take over at renewal. That fallback is decided in phase 3, not during this step.
6. **Verify.** Smoke tests, dashboards, then a manual backup to S3.
7. **Rollback** (during the window, or within the first days, while the old VMs still exist). Maintenance mode on the cluster apps. `super_read_only = ON` on the new primary. Dump it back into the old MySQL and compare checksums. Turn `super_read_only` off on the old MySQL, start the old apps, crons and workers, and point DNS back. Leave the new primary read-only and the cluster apps in maintenance until 300 s after that DNS change. Do not accept writes on the cluster again unless the whole checklist is repeated. The reverse dump contains every write made since step 2 only because the cluster was put in maintenance and the new primary was set read-only before that dump. Keep the old VMs until phase 6.

## 12. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| Losing the prod node (hardware, disk, kernel) | Outage up to 1 h, **no data loss** | Semi-sync standby on another VM; scripted promotion and k3s rebuild runbook (section 3), rehearsed every quarter; hourly etcd snapshots in S3. |
| MySQL standby or `k3s-nonprod` down | **Writes block** (strict RPO 0), and both apps fail on writes | Standby has `prod-critical` priority and Guaranteed QoS; immediate alert. Runbook choice: restore the standby, or knowingly switch to async (`rpl_semi_sync_source_enabled=0`) and accept RPO > 0 until it is back (needs user sign-off). |
| Split brain after failover (old primary comes back) | Two writable databases | Fence first: power off the dead VM through the provider before promoting. Old primary is rebuilt as a fresh replica, never just restarted. |
| A JVM or PHP memory leak causes the node to run out of memory | Pods killed; MySQL could be hit | Memory limits on everything; MySQL is Guaranteed QoS + `prod-critical`; kubelet eviction thresholds; alerts. |
| local-path disk fills up | MySQL stops | Dedicated disk/LV, PVC usage alerts at 80%, binlog expiry. |
| CI privileged escape (while DinD remains) | Root on the CI node | Separate tainted node, NetworkPolicy, no production credentials in CI, a deadline to remove DinD. |
| Staging load or migrations on the shared MySQL | Prod slows down | Grants limited to `spring_staging`, `MAX_USER_CONNECTIONS`, a small Hikari pool, no load tests on the shared instance, alerts on slow queries by user. Move to a dedicated staging MySQL if it becomes a problem. |
| A build competes with the MySQL standby on the non-prod node | Slower commits on prod (semi-sync waits for the standby) | Standby is Guaranteed QoS with `prod-critical` priority. The CI quota caps builds at 4.5 of 6 cores and 5.75 GiB, and CI is evicted first. Alert on semi-sync wait time. |
| GitLab VM undersized (4 GB, 0.8 guaranteed cores) | Slow UI, OOM or slow upgrades | Memory-constrained settings, 3 GB swap, alerts on memory and swap use; `core_fraction = 100` during upgrades. Registry cleanup policies and a disk alert at 80% keep the data disk from filling. |
| Expired OpenVPN CRL or server certificate | All VPN logins rejected, so no admin access | 365-day CRL regenerated on every revocation, expiry alerts 30 days ahead, break-glass SSH allowlist. |
| Lost or copied VPN client certificate (long-lived, not tied to SSO) | Unauthorized network access | One certificate per device, revocation in the offboarding checklist, optional TOTP second factor, k8s and GitLab still require their own login. |
| `vpn` VM down or compromised | No remote admin access / an attacker on the edge | Keep it minimal (OpenVPN only, automatic security updates, no CA key on it). Break-glass SSH from an allowlisted IP, or the Yandex Cloud serial console (enabled on every VM). Rebuild it with `tofu apply -replace` and copy the PKI files back. |
| Whole Yandex Cloud zone down (`ru-central1-a`) | Production down for longer than 1 h; **no data loss** | The standby, GitLab and the backups are in other zones. Manual rebuild of the k3s server in another zone and DNS to the fallback IP (section 3). It is outside the single-node target. |
| GitLab VM down | No CI or deploys of new images; prod apps keep serving, VPN unaffected | Nightly GitLab backup; the OpenVPN CA is on the admin machine, not on this VM. Practice the restore. |
| Challenge-zone token leaked | Attacker can issue certificates for `*.int.innometrica.pro` (not change real DNS) | The token only covers the throwaway challenge zone. Store it root-only on the GitLab VM and as a SOPS Secret. Rotate it if exposed. |
| Hand-made CNAME deleted during manual DNS edits | Certificate renewals fail silently, then internal TLS breaks | Comment the record in the zone file ("required for TLS renewals"). Alert when any certificate is within 14 days of expiry. |
| Schema migrations not backward-compatible | Errors during rolling deploy | Expand/contract migration discipline; the migration Job runs before pods roll out. |
| Hidden state on the old VMs (cron, local files, hand-edited config) | Feature breaks after cutover | Phase 0 inventory; move crons to `CronJob`s; full rehearsal against a prod copy in phase 3. |
| Team has no Kubernetes experience | Slow incident response | Keep the stack small (no service mesh, minimal operators), write runbooks, run a practice failure before go-live. |

---

## 13. Open questions for the user

**Already answered:** the capacity is several virtual servers with flexible sizes; S3 buckets are available for backups; MySQL is about 200 MiB; Java traffic is 100 rps at peak today with a target of 1000 rps; a typical CI build takes about 5 minutes; Symfony writes logs and some generated files, with no uploads; GitLab has no public address; GitLab has 3 active users, about 10k changed lines a month and several builds a day; the domain is `innometrica.pro`, and the VPN is not under it; the DNS is managed by hand with no API; PHP/Symfony traffic will not grow, only Java traffic will; the downtime budget for the migration is days; for a single node outage, RTO 1 h is acceptable and RPO 0 is required; the generated files are PDF reports; logs must be collected and viewable for at least a week; GitOps (Flux) and Terraform are accepted; each app uses its own schema; the PHP app is winding down and will be replaced by Java; GitLab runs the current release; PDF reports are kept for several months; public endpoints use Let's Encrypt certificates (certbot HTTP-01, triggered manually today); there is no load balancer; the provider pins static IPs on request; the cloud is **Yandex Cloud** (static IPs, Object Lock, KMS and NAT gateway are self-service there); the hard limits are **16 vCPUs and 30 GB** in total, with room for image builds; **MySQL stays self-run** (Yandex Managed MySQL costs too much at this size); **every application table is InnoDB**; **Kubernetes 1.35**, the version Yandex currently offers (k3s `v1.35.10+k3s1`).

1. **Yandex Cloud specifics:** which cloud and folder, and do their quotas allow 16 vCPUs (4 in zone `a`, 8 in zone `e`, 4 in zone `d`), 30 GB, 2 static IPs and 7 buckets? Is one build at a time (about 5 minutes each) acceptable within the 16-vCPU / 30 GB limits? Object Storage is in the same region as the VMs: is that enough, or do you want a weekly copy of the backups at a second provider?
2. **RPO 0 details:** if the MySQL standby is down, should writes **block** (strict RPO 0, the current design) or continue without a copy until it is back (RPO > 0 for that time)? Does RPO 0 also apply to GitLab (repositories and issues), or only to production data? For GitLab today that means nightly backups (RPO up to 24 h), and developers' clones cover the code.
3. **Data:** MySQL growth and write rate (writes per second at the 100 rps peak)? Are there triggers or events? Roughly when will the PHP app be retired? Does the Java service need to read PHP data in the meantime?
4. **Traffic:** what is the Java service's CPU per request today (or its current VM size and CPU use at 100 rps)? That decides whether 1000 rps fits in prod's 4 vCPUs or needs a bigger second prod node. When is 1000 rps expected? Are there background workers (Symfony Messenger, Spring schedulers) that must run as a single instance?
5. **Cutover window:** the downtime budget is days (confirmed). Which day or weekend suits you, and who needs to be told?
6. **GitLab:** it runs the current release (confirmed). CE or EE edition? Total size of repositories and registry (for disk and backup sizing)? Is the existing instance being moved (backup and restore at the same version), or is this a fresh install?
7. **CI:** which jobs truly need `docker`/`docker compose` (Testcontainers)? Could they use `services:` or BuildKit instead?
8. **PDF reports:** kept for several months (confirmed). The plan uses 180 days; what is the exact period? Must the original file be preserved unchanged (if so, use Object Lock on the `reports` bucket), or can a report be regenerated? Roughly how many reports a month, and how large is each (for S3 sizing)?
9. **Staging split (please confirm):** we propose 0.5 core / 1.25 GiB of requests (1.5 GiB limit) for staging: 1 Spring replica + 1 nginx, on the non-prod node with CI. This assumes:
   - staging needs only 1 replica and about 576 MB of heap, so the prod JVM is no bigger than about 1 GiB;
   - **staging uses a `spring_staging` schema and user on the shared prod MySQL** (not a separate instance). Is that acceptable for compliance and data separation? (Load tests for the 1000 rps target use a temporary MySQL restored from backup, not the shared instance.)
   - staging data comes from **anonymized prod copies**. Or must it use fixtures only?
   - the staging nginx mirrors a real prod nginx in front of Spring. Does prod Spring actually sit behind nginx today, or can Traefik route to it directly (then staging nginx can be dropped)?
   - staging can run on the same node as CI and may be slow during heavy builds. Is that acceptable, or must staging sit on the prod node (see the alternative layouts)?
   - staging can be private (IP allowlist or basic auth) and may scale to 0 at night.
10. **Compliance and security:** any requirements for audit logs or encryption at rest?
11. **Old server's IP and DNS:** DNS is managed by hand, certificates come from certbot HTTP-01 triggered manually (replaced by cert-manager), and there is no load balancer (all confirmed). Static IPs are self-service on Yandex Cloud and owned by Terraform. Is the current app server already on Yandex Cloud? If so, its existing static IP can be imported into Terraform (`tofu import`) and moved to `k3s-prod` at cutover, which avoids the DNS change entirely, but only if it is in the same zone.
12. **Team and tooling:** GitOps with Flux and Terraform for the initial layout are confirmed, and the cloud is Yandex Cloud. Terraform or OpenTofu? (The code works with both.) Who operates the cluster day to day and approves prod promotion MRs?
13. **VPN and certificates:**
    - Domain: `innometrica.pro` (confirmed); the VPN endpoint is not under it (confirmed). DNS is managed by hand with no API (confirmed). **OK to add one CNAME by hand and use a free deSEC `dedyn.io` name (or a separate cheap domain at an API-capable provider) as the challenge zone?** Or would you rather self-host acme-dns on the `vpn` VM? Is `int.innometrica.pro` acceptable as the internal sub-zone name?
    - GitLab has no public address (confirmed). Does anything outside still need to *push* to it (external webhooks, contributors without VPN)? (Outbound access is covered by the VPC NAT gateway.)
    - OpenVPN runs on a small `vpn` VM with its own static IP. Which fixed IPs should be allowed break-glass SSH to it (`breakglass_ssh_cidrs`)?
    - How many people and devices need VPN and kubectl access? Do you want a TOTP second factor on the VPN?
    - Who runs `openvpn/03-issue-client.sh` and `04-revoke-client.sh`, and where is the CA passphrase kept? The CA directory is `~/innometrica-openvpn-ca` on the admin machine.
    - Is OpenVPN fixed (existing clients or policy), or is WireGuard an option?
