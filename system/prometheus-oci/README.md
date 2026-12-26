# prometheus-oci - HA replica on Oracle Cloud Ampere A1

Prometheus HA replica B, paired with the primary on the Raspberry Pi
homelab (replica A). Runs on the same OCI Ampere A1 VM that hosts
[`ebpf-tcp-observer`](https://github.com/bibigon14/ebpf-tcp-observer).

## Why this exists

> **Corrected 2026-12-26.** The WAL corruption on the Pi came from a
> kernel NVMe bug, not from #16074. See
> [`2026-12-26-nvme-sgl-stale-reads.md`](../../docs/postmortems/2026-12-26-nvme-sgl-stale-reads.md).
> The pair still covers restarts and host outages.

Upstream bug [prometheus/prometheus#16074](https://github.com/prometheus/prometheus/issues/16074)
corrupts a WAL segment during the 2h checkpoint cycle. Any restart
after that (needed to reclaim WAL disk) truncates every segment newer
than the corrupt one - up to two hours of head data is erased
retroactively.

Single-instance Prometheus can't hide this. A daily restart timer
turned the retroactive loss into a predictable ~65 min daily gap; that
was disabled 2026-09-16 after the postmortem, but leaving the WAL to
grow unbounded is not viable either.

Two Prometheus replicas scraping the same targets let Thanos Query merge
them at read time. Since 2026-11-21 only replica A (Pi) uploads to R2;
replica B's sidecar serves live queries over gRPC and keeps nothing in
object storage (see "Long-term storage" below).
When either replica has a gap (from a restart, WAL truncation, host
outage, or a network blip), the other covers - Grafana shows
continuous data.

See [../../docs/adr/2026-09-25-ha-prometheus-oci-replica.md](../../docs/adr/2026-09-25-ha-prometheus-oci-replica.md)
for the trade-off analysis and why OCI over WG rather than a second
Pi or full VictoriaMetrics migration.

## How it fits together

```
                             +------------------+
                             |    Grafana       |
                             +---------+--------+
                                       |
                             +---------v--------+
                             |  Thanos Query    |  --query.replica-label=replica
                             |  (on Pi)         |
                             +---------+--------+
                                       |
              +------------+-----------+------------+
              |            |                        |
       +------v-----+  +---v-----+          +-------v---------+
       |  Thanos    |  |  Thanos |          |  Thanos         |
       |  Sidecar A |  |  Store  |          |  Sidecar B      |
       |  (on Pi)   |  |  (on Pi)|          |  (on OCI, WG)   |
       +------+-----+  +----+----+          +-------+---------+
              |             |                       |
       +------v-----+       +---> R2 (long-term)    |  (live only, no upload)
       | Prometheus |                               |
       | replica A  |                               |
       | (on Pi)    |                               |
       +------+-----+                               |
              |                                     |
              +---> R2 (long-term)     +------------v---------+
                                       | Prometheus replica B |
                                       | (on OCI Ampere A1)   |
                                       +----------------------+
                                                   |
                              scrapes homelab targets over WG
                              (10.0.0.1:*) and OCI-local (10.0.0.4:*)
```

## Key config differences from Pi's replica

- `external_labels.replica: 'b'` (Pi's is `'a'`)
- Every target on the Pi is scraped over WireGuard at `10.0.0.1:*`
- A single `relabel_configs` per non-blackbox job rewrites the
  `instance` label from `10.0.0.1:PORT` to `localhost:PORT`, so
  post-dedup series identity matches the Pi replica exactly
- Alertmanager target points to `10.0.0.1:9093` (still on Pi)
- Rule files sync from Pi (identical set on both replicas so alerts
  fire consistently); Alertmanager dedups fingerprints

## Deploy

The Pi has a sync timer that pulls this repo every 5 min. OCI has no
equivalent yet - deploy is manual for now, tracked in the ADR's
follow-ups.

Manual deploy from Mac:

```bash
# scp configs
scp -i ~/.ssh/id_ed25519_oracle \
    system/prometheus-oci/prometheus.yml \
    system/prometheus-oci/prometheus.service \
    system/prometheus-oci/thanos-sidecar.service \
    ubuntu@163.192.1.153:/tmp/

# on OCI
ssh -i ~/.ssh/id_ed25519_oracle ubuntu@163.192.1.153
sudo cp /tmp/prometheus.yml /etc/prometheus/prometheus.yml
sudo cp /tmp/prometheus.service /etc/systemd/system/
sudo cp /tmp/thanos-sidecar.service /etc/systemd/system/
sudo chown prometheus:prometheus /etc/prometheus/prometheus.yml
sudo systemctl daemon-reload
sudo -u prometheus /opt/prometheus/promtool check config /etc/prometheus/prometheus.yml
sudo systemctl reload-or-restart prometheus thanos-sidecar
```

## Rule files and alerts.yml

Rule files under `/etc/prometheus/rules/` on both replicas are deployed
from this repo with one command (run on the Mac, from the repo root):

```bash
make diff-rules     # what would change on pi and oci
make deploy-rules   # promtool check, install, SIGHUP, verify reload
```

Both replicas must run identical rules. Alerts from the pair are merged
(`alert_relabel_configs` drops `replica`), so a stale rule on either host
keeps a fixed alert firing. On 2026-11-23 that is exactly what happened
with `KubePodNotReady`.

`/etc/prometheus/alerts.yml` is still unmanaged; `make diff-rules` prints
its hash on each host so drift is visible.

## Firewall

`/etc/nftables.conf` whitelists ports on wg0; everything else gets
`reject with icmp host-prohibited`. Open on wg0:

| Port | Service |
|------|---------|
| 9100 | ebpf-observer |
| 9101 | prometheus-node-exporter (host, since 2026-12-15) |
| 9102 | traffic-gen |
| 10901 | Thanos sidecar gRPC (Pi Thanos Query) |
| 19191 | Thanos sidecar HTTP |
| 19194 | Thanos compactor HTTP (since 2026-12-15) |

Add a port the same way in the file and the live ruleset:

```bash
sudo sed -i.bak "/dport 19191/{p;s/19191/NEWPORT/}" /etc/nftables.conf
sudo nft -c -f /etc/nftables.conf
sudo nft add rule ip filter INPUT position 5 iifname wg0 tcp dport NEWPORT counter accept
```

## Long-term storage

Since 2026-12-15 replica B is the **only writer** to R2 (ADR
`docs/decisions/2026-12-15-r2-writer-moved-to-oci.md`):

- `thanos-sidecar.service` uploads level-1 blocks with
  `--objstore.config-file=/etc/thanos/objstore.yml` (R2 token
  `thanos-homelab-oci`, `root:prometheus 0640`). No
  `--shipper.upload-compacted`.
- `thanos-compact.service` runs here, `MemoryMax=4G`, data dir
  `/var/lib/thanos/compact`.
- The corruption detector (`system/thanos-compact-remediate/`) runs here
  with `/etc/default/thanos-compact-remediate` setting
  `BRIDGE_URL=http://10.0.0.1:30119/webhook`.
- Prometheus runs with `--storage.tsdb.delay-compact-file.path`. If the
  sidecar stops uploading, local compaction stops too: from 2026-11-21 to
  12-15 (sidecar had no objstore) 180 level-1 blocks piled up.

History: until 2026-11-21 this sidecar uploaded with
`--shipper.upload-compacted`, which shipped locally compacted blocks days
late and made the Pi compactor rebuild history across two lineages; from
11-21 to 12-15 it did not upload at all.

## Host node_exporter

`prometheus-node-exporter` (Ubuntu package) listens on `10.0.0.4:9101`
because `:9100` belongs to ebpf-observer. Config:
`prometheus-node-exporter.default` -> `/etc/default/prometheus-node-exporter`.
Install with the config in place first, so the service never tries :9100:

```bash
sudo install -m 644 prometheus-node-exporter.default /etc/default/prometheus-node-exporter
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  -o Dpkg::Options::=--force-confold prometheus-node-exporter
```

It provides the systemd collector (`ThanosCompactFailed`) and the textfile
collector (`/var/lib/prometheus/node-exporter`, detector metrics).

## Known gaps

- Rule files are not auto-synced from repo (Pi is; OCI is not)
- No systemd override for graceful shutdown TimeoutStopSec on the
  Thanos sidecar (Prometheus has it)
- The `up{job="prometheus"}` counts an extra series for
  OCI-self-scrape (10.0.0.4:9090). Pi does not scrape OCI's Prometheus
  yet; adding it symmetrically would fully close that gap
