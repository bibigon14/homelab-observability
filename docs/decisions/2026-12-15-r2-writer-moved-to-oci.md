# ADR: Move R2 writes (sidecar upload, compactor) from the Pi to OCI

- Status: Accepted
- Date: 2026-12-15
- Deciders: Dmitry
- Relates to:
  - `2026-09-25-ha-prometheus-oci-replica.md` (replica b on OCI)
  - `../postmortems/2026-11-21-thanos-silent-block-corruption.md`
    (root cause: the Pi 5 corrupts data in memory)

## Context

Since August 2026 the Thanos compactor on the Raspberry Pi 5 halted on
checksum errors in blocks it had just written. The 2026-11-21 postmortem
established that the Pi corrupts data in memory across at least four
independent processes (thanos compact, the sidecar upload path, the
Prometheus WAL, a Python CronJob). An EEPROM update and a 30-minute
`stressapptest` did not change that: corruption returned on 2026-11-26,
2026-12-04 and 2026-12-12.

Every byte written to R2 by the Pi is suspect. The compactor is the worst
case: it rewrites every block it touches, so one bad compaction can turn
two weeks of good data into one corrupt block.

The OCI Ampere A1 VM (replica b, 11Gi RAM, 2 OCPU) already runs a full
Prometheus scraping the same targets over WireGuard and has shown no
corruption.

## Decision

Replica b on OCI becomes the only writer to the `homelab-thanos` bucket:

| Component | Before | After |
|-----------|--------|-------|
| Sidecar upload | Pi (replica a) | OCI (replica b), level-1 blocks only |
| Compactor | Pi | OCI, `MemoryMax=4G`, raw 30d / 5m 60d / 1h 90d |
| Corruption detector | Pi | OCI, alerts via the Pi bridge (`10.0.0.1:30119`) |
| Pi sidecar | upload + live query | live query only |
| Thanos Store / Query | Pi | Pi (read only, unchanged) |

- OCI uses its own R2 token `thanos-homelab-oci` (Object Read & Write,
  `homelab-thanos` only, client IP filter `163.192.1.153`).
- Exactly one compactor runs against the bucket. The Pi unit stays in the
  repo marked RETIRED and disabled on the host.
- No `--deduplication.replica-label` on the compactor; replica a history
  and replica b are separate streams, Thanos Query deduplicates at read.
- Prometheus on the Pi no longer runs with
  `--storage.tsdb.delay-compact-file.path`. With nothing updating
  `thanos.shipper.json`, that flag would stop local compaction forever.

## Consequences

Good:
- Long-term data is written by a host without known memory faults.
- 180 level-1 blocks of replica b (2026-11-30 .. 12-15) were uploaded at
  cutover, giving a clean second copy of the windows where replica a
  blocks are corrupt or missing 5m downsampling.
- The OCI host now runs node_exporter (`10.0.0.4:9101`, systemd +
  textfile collectors), so `ThanosCompactFailed`, the detector staleness
  alert and OCI disk usage are observable.

Bad / risks:
- OCI is a single always-free VM. If it is reclaimed, uploads and
  compaction stop; the Pi still serves live data and existing history.
  Mitigation: `ThanosSidecar*`, `ThanosCompactDown`,
  `ThanosCompactCrashLooping`.
- Compactor disk: a 14d replica-b group is ~4G and needs about twice that
  free. The VM has ~17G free on a 45G disk shared with k3s.
- The R2 token is IP-filtered. A changed public IP breaks uploads
  silently until the sidecar alerts fire; the IP should be reserved.
- Long-term history is now a single replica (b) going forward. Losing
  replica b's local TSDB before upload loses that window from R2.

## Rollback

1. `systemctl disable --now thanos-compact thanos-compact-remediate.timer`
   on OCI.
2. Remove `--objstore.config-file` from the OCI sidecar, restore it on the
   Pi sidecar, restore `delay-compact-file` on Pi Prometheus.
3. Re-enable the Pi compactor only if the Pi hardware question is
   resolved.

## Discovered during cutover

OCI Prometheus had not compacted a single block since 2026-11-21: it runs
with `delay-compact-file`, and its sidecar had stopped uploading (objstore
removed that day), so `thanos.shipper.json` never changed. 180 level-1
blocks were waiting. The same trap would have hit the Pi at this cutover,
which is why the flag is removed there in the same step.
