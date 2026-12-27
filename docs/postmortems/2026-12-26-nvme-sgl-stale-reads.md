# Postmortem: the Pi was fine, the kernel was returning stale NVMe reads

- **Date:** 2026-12-25 to 2026-12-26 (investigation); corruption active
  since at least mid-July 2026
- **Severity:** silent wrong data on cached reads, host-wide, for about
  five months
- **Root cause:** a bug in the 6.18 kernel NVMe driver,
  [raspberrypi/linux#7496](https://github.com/raspberrypi/linux/issues/7496)
- **Fix in place:** `nvme.sgl_threshold=0` on the kernel command line
- **Author:** Dmitry Stepanov
- **Supersedes the root cause in:**
  `2026-11-21-thanos-silent-block-corruption.md` ("the Pi 5 corrupts data
  in memory")

## Summary

Prometheus on the Raspberry Pi 5 failed 60 of 60 WAL checkpoints in five
days and the WAL grew to 7.1G. Earlier investigations had blamed an
upstream Prometheus bug, then an upstream Thanos bug, then faulty Pi
memory. None of those was the cause.

Kernel 6.18.29 mishandles DMA unmapping for NVMe reads that use
scatter-gather lists (SGLs). PCIe DMA on the Pi 5 is not cache-coherent,
so the CPU has to drop its cached copy of a buffer after the drive writes
to it. The bug makes the driver do that for the wrong region. The CPU
then reads whatever was in its cache before, in 64-byte pieces, and
nothing reports an error.

The host has exactly the setup in the upstream report: a Pi 5 with the
official 512GB SSD (`BIWIN CE430T5D100-512G`) on a 6.18 kernel. Turning
SGLs off took corrupted reads from 36% to zero on the same kernel and the
same files. No hardware needs replacing.

## Evidence

The test reads 67 closed WAL segments (6.7G) through the page cache and
compares each hash with a reference taken with direct I/O.

| Configuration | Corrupted segment reads |
|---------------|-------------------------|
| 16K-page kernel | 140 of 335 (42%) |
| 16K-page kernel, NVMe host memory buffer off | 221 of 670 (33%) |
| 4K-page kernel, right after boot | 2 of 670 (0.3%) |
| 4K-page kernel, overnight | 49 of 3216 (1.5%) |
| 4K-page kernel, `sgl_threshold=0` | **0 of 1340** |
| 16K-page kernel, `sgl_threshold=0` | **0 of 670** |

The last row is the one that matters: same kernel and files as the first
two, one parameter changed.

What the corruption looked like, from the 4K kernel run:

- 49 bad pages in 41 different 1 MiB regions of physical memory, so not a
  bad spot in RAM
- all 26 pages in the captured part of the log were damaged only within
  their first 2560 bytes, and every damaged range started and ended on a
  64-byte boundary, the CPU cache line size
- all 26 were correct when the same page was read again moments later

## Timeline (PST)

**2026-12-20 18:25** - Prometheus restarts. WAL replay hits a bad checksum
in segment 355 and deletes every newer segment. All later checkpoints
fail.

**2026-12-25 08:36** - `PrometheusWALGrowthHigh` fires.

**09:26** - 56 of 56 checkpoints failed, WAL at 6.7G, memory normal.

**09:31** - The 07:00 checkpoint failed on segment 351. The 09:00 one read
351 without error and failed on 361. A file that is bad on disk does not
heal itself.

**09:32** - The 20 failure offsets listed are all different. Direct I/O
reads all 67 segments twice with identical hashes: the disk is stable.

**09:33** - Replica b on OCI: 0 of 173 checkpoints failed. Working theory:
bad RAM or CPU on the Pi.

**19:18** - WAL and `chunks_head` moved aside, Prometheus started clean.
WAL drops from 7.1G to 1.2M.

**19:48** - `stressapptest` on 512M copies 6.7TB with 0 errors. That does
not fit a general memory fault when Prometheus fails every 7G.

**20:08** - Plain `dd` through the page cache returns wrong data in 3
passes of 3. Prometheus is no longer a suspect, and the failure now
reproduces in about 20 seconds per pass.

**20:13** - Damage starts exactly on 16K page boundaries and replaces
runs of bytes instead of flipping bits. Suspicion moves from RAM to the
kernel or the NVMe path.

**20:23** - Host memory buffer turned off at runtime. No change.

**20:32** - One-shot boot (`tryboot`) into the 4K-page kernel. Errors drop
sharply but do not reach zero.

**2026-12-26 09:55** - Overnight run: 49 bad reads. Page size changes how
often it happens, not whether it happens.

**10:13** - Physical address map: scattered pages, 64-byte granularity,
correct on re-read. This is a stale CPU cache, not memory cells.

**~12:45** - That signature leads to raspberrypi/linux#7496 and to a
[Home Assistant OS report](https://github.com/home-assistant/operating-system/issues/5005)
with the mechanism and the workaround.

**12:53** - Workaround applied at runtime: 20 clean passes.

**13:05** - Reboot into the original 16K kernel with the workaround on the
command line: 10 clean passes.

**13:06** - `PRAGMA integrity_check` returns `ok` for `grafana.db`,
`gravity.db` and `pihole-FTL.db`.

## Why earlier investigations missed it

**Direct I/O was always clean.** The driver uses SGLs only for requests
with large segments. Page cache readahead qualifies, small scattered user
buffers do not. Checks that bypassed the cache cleared the disk, and the
cached path was never tested separately.

**Only software with checksums complained.** Prometheus and Thanos verify
what they read, so they looked like the broken parts. Everything else on
the host was reading the same bad data quietly.

**Each symptom matched a real upstream issue.** The WAL error text matches
prometheus/prometheus#16074 and the block errors match several Thanos
issues. Matching text was taken as a matching cause.

**The November diagnosis was close, and wrong where it mattered.** It
concluded that the common factor was the host and not Thanos. "In memory"
then became "faulty memory", and the next steps were hardware tests,
which passed.

**A kernel cause was dismissed too early.** On 12-25 it was ruled out
because the kernel dates from May and the errors from July. That only
shows the kernel package did not change in July.

## What this explains, and what it does not

Directly reproduced: wrong data on cached reads from the NVMe drive.

Consistent with that, but not proven one by one:

- failed WAL checkpoints since July
- corrupt blocks written by the compactor: it reads its input from this
  drive
- corrupt sidecar uploads of blocks that were intact locally

Open questions:

1. **Bad bytes on disk.** On 2026-12-15 a WAL repair left corrupt bytes in
   segment 347 that read the same with and without the page cache (see
   the 2026-12-20 update in the November postmortem). A read-only bug
   does not explain that directly. One possibility is that dropping cache
   lines for the wrong region also discards unwritten data elsewhere.
   This was not tested.
2. **The Python CronJob.** NUL bytes were returned for an intact file for
   about 15 minutes. The corruption reproduced here was gone on the next
   read.
3. **Why July.** The kernel was installed on 2026-05-28 and the first
   known corruption dates from 07-15. The host had last rebooted around
   07-14, so it may have been running an older kernel until then. The
   logs from that period no longer exist.

If any corruption shows up with the workaround active, start from
question 1.

## Changes made

| Change | Where |
|--------|-------|
| `nvme.sgl_threshold=0` | `/boot/firmware/cmdline.txt` on the Pi (backup: `cmdline.txt.bak-20261226`) |
| `linux-image-rpi-2712` and `linux-image-rpi-v8` on hold | apt on the Pi |
| Clean WAL and `chunks_head`, old ones kept as `*.old-20261225` | `/var/lib/prometheus/metrics2` |

The kernel is held because the only version in the repository today is
6.18.65, and
[raspberrypi/linux#7861](https://github.com/raspberrypi/linux/issues/7861)
reports NVMe drives dropping off the bus on it. That report is for a
different SSD and is not confirmed, but a working workaround is the safer
side of that trade.

## Action items

- [x] 2026-12-27: confirm checkpoints succeed on the 16K kernel. 18 hours
  after the reboot: 5 of 5 succeeded, WAL at 299M, no `compaction failed`
  in the log. Before the workaround: 0 of 60, WAL at 7.1G.
- [ ] Upgrade the kernel once there is a release newer than 6.18.65 or
  #7861 is resolved. The upstream fix
  ([PR #7500](https://github.com/raspberrypi/linux/pull/7500)) was merged
  to `rpi-6.18.y` on 2026-07-14.
- [ ] After the upgrade, set `sgl_threshold` back to 32768 at runtime and
  run the read test. Remove the workaround only if it is clean.
- [ ] Delete `*.old-20261225` and `*.old-20260916` after that test. It
  needs the old WAL segments.
- [x] Reword alerts and READMEs that still blame Pi memory or #16074. Done in
  #15, except the unused rule copy in `alerting/`.
- [x] Decide whether `scripts/pi-hwtest.sh` is still needed. Kept as a
  general hardware check, header corrected.

## Lessons

1. **Test the path that fails, not one next to it.** Direct I/O and cached
   reads are different code paths. A clean result on one says nothing
   about the other.
2. **Get a reproducer before a theory.** Months of incident-by-incident
   analysis produced three wrong causes. A 20-second test settled it in a
   day.
3. **Look at the shape of the damage.** Bit flips, whole pages and 64-byte
   runs point to different layers. The size and alignment of the bad
   ranges were the most useful evidence here.
4. **Search for the signature, not the application error.** "Checksum
   mismatch" leads to Prometheus and Thanos issues. "Stale cached NVMe
   reads on a Pi 5" leads to the bug.
5. **Search known issues as soon as the hardware model and kernel version
   are known.** By 20:15 on 12-25 the kernel (6.18.29), the SSD model and
   the symptom (whole chunks wrong on cached reads, clean with direct I/O)
   were all known. The upstream issue names the same board, SSD and kernel
   series and was filed in July. The search happened about 16 hours
   later, after two more experiments, an overnight run and an extra
   reboot. Experiments are for confirming a match or for when there is
   none.
6. **A big improvement is not a fix.** The 4K kernel cut errors by about
   25 times. Stopping there would have hidden the cause again.

## Appendix: read test

Needs a set of large files that do not change, bigger than free memory in
total. Run as root in bash.

```bash
DIR=/var/lib/prometheus/metrics2/wal.old-20261225
files=$(ls "$DIR" | grep -E '^[0-9]+$')

# Reference: bypass the page cache
for f in $files; do
  echo "$f $(dd if="$DIR/$f" iflag=direct bs=1M status=none | sha256sum)"
done > /root/ref

# Test: read through the page cache
for pass in 1 2 3 4 5; do
  bad=$(for f in $files; do
    echo "$f $(dd if="$DIR/$f" bs=1M status=none | sha256sum)"
  done | diff /root/ref - | grep -c '^>')
  echo "pass $pass: $bad bad"
done
```
