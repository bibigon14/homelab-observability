#!/usr/bin/env bash
# Overnight hardware test for the Raspberry Pi 5 (homebridge).
#
# Why: the Pi corrupts data that passes through it (Thanos blocks, sidecar
# uploads, Prometheus WAL - including a WAL repair that rewrote records it
# had just read cleanly). See
# docs/postmortems/2026-11-21-thanos-silent-block-corruption.md.
#
# Phases:
#   1. RAM      - stressapptest with zram swap OFF, as much RAM as is free
#   2. NVMe     - fio write with crc32c, drop page cache, verify from disk
#   3. zram     - stressapptest with zram ON and ~1G overcommit, so pages
#                 are compressed into zram and back
#
# Prometheus and Thanos (query/store/sidecar) are stopped for the run and
# restored on exit, whatever happens. k3s keeps running (Pi-hole DNS).
# Replica b on OCI carries live data and R2 writes meanwhile.
#
# Run detached so an ssh drop does not kill it:
#   sudo systemd-run --unit=pi-hwtest --collect bash /usr/local/sbin/pi-hwtest.sh
# Result: tail of /var/log/pi-hwtest-<date>.log (RESULT lines).

set -uo pipefail

RAM_SECS=${RAM_SECS:-14400}     # 4h
ZRAM_SECS=${ZRAM_SECS:-7200}    # 2h
FIO_LOOPS=${FIO_LOOPS:-16}
FIO_SIZE=${FIO_SIZE:-32G}
DIR=/var/lib/hwtest
LOG=/var/log/pi-hwtest-$(date +%F).log
SERVICES_STOP="thanos-query thanos-store thanos-sidecar prometheus"
SERVICES_START="prometheus thanos-sidecar thanos-store thanos-query"

exec > >(tee -a "$LOG") 2>&1
log() { echo "$(date '+%F %T') $*"; }
RESULTS=()
result() { RESULTS+=("$1"); log "RESULT $1"; }

[ "$(id -u)" -eq 0 ] || { echo "must run as root"; exit 1; }
for b in stressapptest fio vcgencmd; do
    command -v "$b" >/dev/null || { echo "missing: $b"; exit 1; }
done

SWAPS=$(systemctl list-units --type=swap --state=active --plain --no-legend | awk '{print $1}')
MON=""

restore() {
    log "restore: starting swap units: ${SWAPS:-none}"
    for u in $SWAPS; do systemctl start "$u" || log "WARN: could not start $u"; done
    log "restore: starting $SERVICES_START"
    systemctl start $SERVICES_START || log "WARN: service start failed"
    [ -n "$MON" ] && kill "$MON" 2>/dev/null
    rm -rf "$DIR"
    log "===== SUMMARY ====="
    for r in "${RESULTS[@]}"; do log "RESULT $r"; done
    log "thermal log: $LOG.thermal"
    log "restore done"
}
trap restore EXIT

avail_mb() { awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo; }

# temperature, throttling and swap use once a minute
( while :; do
    echo "$(date +%T) $(vcgencmd measure_temp) $(vcgencmd get_throttled) swap_used_mb=$(free -m | awk '/Swap/ {print $3}')"
    sleep 60
  done ) >> "$LOG.thermal" 2>&1 &
MON=$!

log "start: RAM_SECS=$RAM_SECS ZRAM_SECS=$ZRAM_SECS FIO_LOOPS=$FIO_LOOPS FIO_SIZE=$FIO_SIZE"
log "kernel: $(uname -r)  eeprom: $(rpi-eeprom-update 2>/dev/null | grep -m1 CURRENT)"
log "stopping: $SERVICES_STOP"
systemctl stop $SERVICES_STOP

# ---- phase 1: RAM, zram off ----
for u in $SWAPS; do systemctl stop "$u"; done
log "swap after stop: $(swapon --show --noheadings | wc -l) devices"
M=$(( $(avail_mb) - 600 ))
log "phase 1: stressapptest -M $M -s $RAM_SECS -W (zram off)"
OUT=$(mktemp)
stressapptest -M "$M" -s "$RAM_SECS" -W > "$OUT" 2>&1; RC=$?
grep -E "Status:|error|Error|miscompare" "$OUT" | tail -20
if [ $RC -eq 0 ] && grep -q "Status: PASS" "$OUT"; then
    result "ram_zram_off=PASS (${M}MB, ${RAM_SECS}s)"
else
    result "ram_zram_off=FAIL rc=$RC (see $LOG)"
    cp "$OUT" "$LOG.stressapptest-phase1"
fi
rm -f "$OUT"

# ---- phase 2: NVMe write path ----
mkdir -p "$DIR"
FIO_COMMON=(--name=hwtest --filename="$DIR/fio.dat" --size="$FIO_SIZE" --bs=1M
            --ioengine=psync --rw=write --verify=crc32c --verify_fatal=1
            --verify_state_save=0)
FIO_FAIL=0
for i in $(seq 1 "$FIO_LOOPS"); do
    fio "${FIO_COMMON[@]}" --do_verify=0 --output=/dev/null || { log "fio write loop $i failed"; FIO_FAIL=$((FIO_FAIL+1)); }
    sync; echo 3 > /proc/sys/vm/drop_caches
    if ! fio "${FIO_COMMON[@]}" --verify_only > "$DIR/verify.out" 2>&1; then
        log "fio VERIFY loop $i FAILED"; grep -iE "verify|crc|bad" "$DIR/verify.out" | head -10
        cp "$DIR/verify.out" "$LOG.fio-loop$i"
        FIO_FAIL=$((FIO_FAIL+1))
    fi
    rm -f "$DIR/fio.dat"
done
if [ $FIO_FAIL -eq 0 ]; then
    result "nvme_verify=PASS (${FIO_LOOPS}x ${FIO_SIZE}, read back after drop_caches)"
else
    result "nvme_verify=FAIL ($FIO_FAIL of $FIO_LOOPS loops)"
fi

# ---- phase 3: zram under pressure ----
for u in $SWAPS; do systemctl start "$u"; done
log "swap after start: $(swapon --show --noheadings | tr '\n' ' ')"
M=$(( $(avail_mb) + 1024 ))
log "phase 3: stressapptest -M $M -s $ZRAM_SECS -W (zram on, ~1G overcommit)"
OUT=$(mktemp)
# make stressapptest the OOM killer's first choice, not Pi-hole or k3s
( echo 1000 > /proc/self/oom_score_adj; exec stressapptest -M "$M" -s "$ZRAM_SECS" -W ) > "$OUT" 2>&1; RC=$?
grep -E "Status:|error|Error|miscompare" "$OUT" | tail -20
log "zram after: $(zramctl --noheadings 2>/dev/null | tr -s ' ')"
if [ $RC -eq 0 ] && grep -q "Status: PASS" "$OUT"; then
    result "ram_zram_on=PASS (${M}MB, ${ZRAM_SECS}s)"
elif [ $RC -eq 137 ]; then
    result "ram_zram_on=INCONCLUSIVE (OOM-killed, rc=137)"
else
    result "ram_zram_on=FAIL rc=$RC (see $LOG)"
    cp "$OUT" "$LOG.stressapptest-phase3"
fi
rm -f "$OUT"
