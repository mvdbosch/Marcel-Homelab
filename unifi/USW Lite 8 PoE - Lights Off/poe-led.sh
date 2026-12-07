#!/bin/sh
# PoE LED patch manager for the verified USW-Lite-8-PoE hardware profile.
# BusyBox ash. All hardware writes are guarded; no automatic firmware retry.
# Version 1.0.0-rc3. Install manually and validate before enabling cron.
PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH LC_ALL=C
LC_ALL=C
umask 077

BASE=$(CDPATH= cd -- "$(dirname "$0")" && pwd) || exit 1
P=/proc/poe
RUN=/tmp/poe-led
LOCK=$RUN/lock
ENABLE=$BASE/enabled
STOCK=/lib/firmware/pse_fw
DRIVER=/lib/modules/4.4.153/rtl8238b.ko
STOCK_SHA=9a46c519300de6d39e2feaa1897136a5837b0d3ae8bb529d7c3d0af0d4c9dfb3
PATCH_SHA=b1bf7378c0255ff8c74ba54c600ceb71cd7a0bed37457fc7bb7eda74ae0c084a
DRIVER_SHA=0f0b95d76349c4a74e9724244c36d1e564153f4dc51630c59c7b86cb88fce5d0
MIN_UPTIME=180
MODE=${1:-status}
LOG=$RUN/execution.log
phase=preflight
pid=''
IMAGE=''
suspended=0
monitor_paused=0

say() { printf '%s\n' "$*"; }
log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }
sha256() {
    local s
    s=$(sha256sum < "$1") || return 1
    printf '%s\n' "${s%% *}"
}
check_hash() { [ -f "$1" ] && [ "$(sha256 "$1")" = "$2" ]; }

usage() {
    cat <<'HELP'
Usage: poe-led.sh {verify|health|status|apply|restore|recover|auto|enable|disable|version}
  verify   Read-only compatibility check (no hardware writes)
  health   Read-only current PoE configuration and health checks
  status   Show this boot's patch-manager state
  apply    Apply LED-off firmware explicitly (interrupts PoE)
  restore  Restore stock firmware; requires automatic mode disabled
  recover  Manual recovery after a confirmed upload; never uploads firmware
           Disables auto mode; restores PoE and clears failed lock on success
  auto     Apply once per Linux boot if enabled and ready
  enable   Enable future auto invocations (does not configure cron)
  disable  Disable future auto invocations (does not undo a loaded patch)
  version  Show manager version
Configuration changes need a separate persistent cfgmtd save.
HELP
}

root_required() { [ "$(id -u)" = 0 ] || die 'Root required'; }
init_runtime() {
    [ ! -L "$RUN" ] || die 'Runtime directory is a symlink'
    mkdir -p "$RUN" || die 'Cannot create runtime directory'
    [ -d "$RUN" ] || die 'Invalid runtime directory'
    [ "$(stat -c %u "$RUN")" = 0 ] || die 'Runtime directory not owned by root'
    chmod 700 "$RUN" || die 'Cannot protect runtime directory'
    # /tmp is volatile on this switch. boot_id is additional protection.
    if [ -r /proc/sys/kernel/random/boot_id ]; then
        local boot
        boot=$(cat /proc/sys/kernel/random/boot_id) || die 'Cannot read boot ID'
        [ -n "$boot" ] || die 'Empty boot ID'
        if [ -f "$RUN/boot-id" ]; then
            [ "$(cat "$RUN/boot-id")" = "$boot" ] || die 'Stale runtime directory; inspect before proceeding'
        else
            printf '%s\n' "$boot" > "$RUN/boot-id" || die 'Cannot store boot ID'
        fi
    fi
}

compatibility() {
    local cmd
    for cmd in i2cget i2cset sha256sum awk grep mktemp dd ln stat pidof dmesg tr; do
        command -v "$cmd" >/dev/null 2>&1 || { say "Missing command: $cmd"; return 1; }
    done
    grep -qx 'systemid=ed55' /proc/ubnthal/system.info || { say 'Wrong system ID'; return 1; }
    grep -qx 'bomrev=00100430' /proc/ubnthal/board || { say 'Wrong BOM'; return 1; }
    check_hash "$STOCK" "$STOCK_SHA" || { say 'Unsupported stock firmware hash'; return 1; }
    check_hash "$DRIVER" "$DRIVER_SHA" || { say 'Unsupported driver hash'; return 1; }
    [ -r "$BASE/patch-firmware.sh" ] || { say 'Missing patch-firmware.sh'; return 1; }
    [ -c /dev/i2c-0 ] || { say 'Missing I2C adapter'; return 1; }
    grep -Eq '::respawn:/usr/bin/poed([[:space:]]|$)' /etc/inittab || { say 'poed init respawn rule missing'; return 1; }
    say 'Compatibility: OK (system ID, BOM, stock and driver hashes)'
}

get_poed_pid() {
    local p
    p=$(pidof poed) || return 1
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    [ "$(cat "/proc/$p/comm" 2>/dev/null)" = poed ] || return 1
    printf '%s\n' "$p"
}
poed_is_suspended() {
    [ -n "$pid" ] &&
    [ "$(cat "/proc/$pid/comm" 2>/dev/null)" = poed ] &&
    grep -q '^State:[[:space:]]*T' "/proc/$pid/status" 2>/dev/null
}
poed_is_running() {
    local p
    p=$(get_poed_pid) || return 1
    grep -q '^State:[[:space:]]*[RS]' "/proc/$p/status" 2>/dev/null
}
monitor_is() { grep -q "^$1 " "$P/poe_monitor"; }
mcu_ready() { grep -q '^2 ' "$P/poe_monitor_status"; }

# Use two tested SMBus word reads, never i2cset i/s block modes.
read_reg() {
    local lo hi
    lo=$(i2cget -f -y 0 0x20 0x88 w) || return 1
    hi=$(i2cget -f -y 0 0x20 0x8a w) || return 1
    case "$lo" in 0x[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) ;; *) return 1 ;; esac
    case "$hi" in 0x[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) ;; *) return 1 ;; esac
    printf '%02X %02X %02X %02X\n' "$((lo & 255))" "$(((lo >> 8) & 255))" "$((hi & 255))" "$(((hi >> 8) & 255))"
}
reg_budget_ok() {
    set -- $1
    [ "$#" -eq 4 ] && [ "$((0x$2 & 0xF8))" -eq 56 ] && [ "$3" = 40 ] && [ "$4" = 03 ]
}
reg_auto_on() {
    set -- $1
    [ "$#" -eq 4 ] && [ "$((0x$1 & 0x40))" -ne 0 ]
}
set_auto() {
    local value before second expected after
    case "$1" in 0) value=0x00 ;; 1) value=0x40 ;; *) return 1 ;; esac
    monitor_is 0 && poed_is_suspended || return 1
    before=$(read_reg) || return 1
    second=$(read_reg) || return 1
    [ "$before" = "$second" ] && reg_budget_ok "$before" || return 1
    set -- $before
    expected=$(printf '%02X %s %s %s' "$(((0x$1 & 0xBF) | value))" "$2" "$3" "$4")
    log "Register before: $before; expected: $expected"
    [ "$before" != "$expected" ] || return 0
    monitor_is 0 && poed_is_suspended || return 1
    # Masked byte write, proven on the actual device.
    i2cset -f -y -m 0x40 0 0x20 0x88 "$value" b || return 2
    sleep 1
    after=$(read_reg) || return 2
    log "Register after: $after"
    [ "$after" = "$expected" ] || return 2
    return 0
}

# Read named comma-separated numeric fields. Reject malformed or duplicate keys.
field() {
    printf '%s\n' "$1" | awk -F, -v key="$2" '
        {for(i=1;i<=NF;i++){split($i,a,"=");if(a[1]==key){n++;v=a[2]}}}
        END {if(n!=1 || v !~ /^[0-9]+$/)exit 1;print v}'
}
port_valid() {
    local k
    for k in pwr_en pwr_good opmode hpmode class_info voltage_value current_value power_limit_type threshold; do
        field "$1" "$k" >/dev/null || return 1
    done
    case "$(field "$1" pwr_good):$(field "$1" pwr_en)" in 0:0|0:1|1:1) ;; *) return 1 ;; esac
}
status_valid() {
    local s
    s=$(cat "$P/status") || return 1
    [ "$(field "$s" nports)" = 4 ] &&
    [ "$(field "$s" total_power_limit)" = 52000 ] &&
    [ "$(field "$s" fw_ver)" = 14 ] &&
    [ "$(field "$s" power_bank)" = 7 ] &&
    [ "$(field "$s" main_voltage)" -ge 50000 ] &&
    [ "$(field "$s" main_voltage)" -le 57000 ] &&
    printf '%s\n' "$s" | grep -q ',chip_id=0x40,manufacture=0x3a,'
}
health_core() {
    local reg p s
    mcu_ready && monitor_is 1 && poed_is_running || return 1
    [ "$(cat "$P/power_limit")" = 52000 ] || return 1
    status_valid || return 1
    reg=$(read_reg) || return 1
    reg_budget_ok "$reg" && reg_auto_on "$reg" || return 1
    for p in 1 2 3 4; do
        s=$(cat "$P/$p") || return 1
        port_valid "$s" || return 1
    done
}
health_report() {
    local p reg
    say '=== PoE controller ==='
    cat "$P/status" "$P/power_limit" "$P/poe_monitor" "$P/poe_monitor_status" || return 1
    reg=$(read_reg) || return 1
    say "Register 0x88: $reg"
    say "poed PID: $(get_poed_pid)"
    for p in 1 2 3 4; do
        say "Port $p: $(cat "$P/$p")"
    done
    health_core || { say 'HEALTH: FAILED'; return 1; }
    say 'HEALTH: basic runtime checks passed (not an electrical safety certification)'
}

snapshot_ports() {
    local p s
    for p in 1 2 3 4; do
        s=$(cat "$P/$p") || return 1
        port_valid "$s" || return 1
        printf '%s\n' "$s" > "$RUN/port-$p.before" || return 1
        log "Port $p before: $s"
        if [ "$(field "$s" pwr_good)" = 1 ]; then
            log "WARNING: active PoE port $p allowed; power will be interrupted"
        fi
    done
}
ports_restored() {
    local p before after key old new diff
    for p in 1 2 3 4; do
        before=$(cat "$RUN/port-$p.before") || return 1
        after=$(cat "$P/$p") || return 1
        port_valid "$before" && port_valid "$after" || return 1
        for key in opmode hpmode power_limit_type; do
            [ "$(field "$before" "$key")" = "$(field "$after" "$key")" ] || return 1
        done
        # Driver's reported threshold varies with measured supply voltage.
        old=$(field "$before" threshold) || return 1
        new=$(field "$after" threshold) || return 1
        diff=$((new-old)); [ "$diff" -ge 0 ] || diff=$((-diff))
        [ "$diff" -le $((old / 10 + 100)) ] || return 1
        if [ "$(field "$before" pwr_good)" = 1 ]; then
            [ "$(field "$after" pwr_good)" = 1 ] &&
            [ "$(field "$after" pwr_en)" = 1 ] &&
            [ "$(field "$after" class_info)" = "$(field "$before" class_info)" ] || return 1
        fi
    done
}

release_lock() {
    rm -f "$LOCK/owner" || return 1
    rmdir "$LOCK"
}

restore_host_before_write() {
    local rc=0
    if [ "$monitor_paused" = 1 ]; then
        printf '%s' 1 > "$P/poe_monitor" || rc=1
        monitor_is 1 || rc=1
    fi
    if [ "$suspended" = 1 ]; then
        if [ "$(cat "/proc/$pid/comm" 2>/dev/null)" = poed ]; then
            kill -CONT "$pid" || rc=1
        else
            rc=1
        fi
    fi
    return "$rc"
}
cleanup() {
    local rc=$1
    trap - 0 HUP INT TERM
    if [ "$rc" -eq 0 ]; then
        [ -z "$IMAGE" ] || rm -f "$IMAGE"
        release_lock 2>/dev/null
        return
    fi
    log "FAILED in phase: $phase"
    case "$phase" in
        preflight)
            if [ "$MODE" = auto ]; then
                printf '%s\n' 'preflight failure; inspect log' > "$RUN/blocked"
            fi
            log 'No hardware changes made'
            [ -z "$IMAGE" ] || rm -f "$IMAGE"
            release_lock 2>/dev/null
            ;;
        paused)
            if restore_host_before_write; then
                log 'Host monitoring/daemon restored before any register write'
                printf '%s\n' 'pre-write failure; no retry this boot' > "$RUN/failed"
                [ -z "$IMAGE" ] || rm -f "$IMAGE"
                release_lock 2>/dev/null
            else
                printf '%s\n' 'host recovery failed' > "$RUN/failed"
                log 'Host recovery failed; manual recovery required'
            fi
            ;;
        *)
            printf '%s\n' "uncertain state: $phase" > "$RUN/failed"
            rm -f "$RUN/current"
            log 'No further hardware writes or automatic retries'
            log 'Manual recovery required; lock retained. Disconnect PoE loads and cold-power-cycle if state is uncertain.'
            ;;
    esac
    return "$rc"
}

# Both the regular upload and manual recovery use these native driver operations.
restore_budget() {
    local reg driver_budget
    monitor_is 0 && poed_is_suspended || die 'Management not paused before budget restore'
    log 'Restoring hardware power budget to 52000 mW'
    printf '%s' 52000 > "$P/power_limit" || die 'Cannot restore hardware budget'
    sleep 2
    reg=$(read_reg) || die 'Cannot verify hardware budget'
    log "Register after budget restore: $reg"
    reg_budget_ok "$reg" && reg_auto_on "$reg" || die 'Hardware budget not restored'
    # The native budget setter updates the MCU before the driver cache is
    # refreshed. Monitoring is still paused here, so only the verified MCU
    # register is authoritative for this phase. Recheck the driver budget in
    # health_core() after poed restarts and monitoring resumes.
    if driver_budget=$(cat "$P/power_limit"); then
        log "Driver budget before restart: $driver_budget mW"
        if [ "$driver_budget" != 52000 ]; then
            log 'WARNING: Driver budget not yet synchronized; hardware budget verified'
        fi
    else
        log 'WARNING: Cannot read driver budget before restart; hardware budget verified'
    fi
    log 'Driver budget will be validated after monitoring resumes'
    monitor_is 0 && poed_is_suspended || die 'Management unexpectedly resumed before restart'

}

restart_and_wait() {
    local n ready newpid p
    monitor_is 0 && poed_is_suspended || die 'Management not paused before restart'
    phase=restart
    log "Restarting poed PID $pid via BusyBox init"
    kill -KILL "$pid" || die 'Cannot restart poed'
    ready=0
    n=0
    while [ "$n" -lt 90 ]; do
        newpid=$(get_poed_pid) || newpid=''
        if [ -n "$newpid" ] && [ "$newpid" != "$pid" ] && health_core && ports_restored; then
            # Repeat after a short settling period to catch transient state.
            sleep 2
            if [ "$(get_poed_pid)" = "$newpid" ] && health_core && ports_restored; then
                ready=1
                break
            fi
        fi
        sleep 1
        n=$((n+1))
    done
    if [ "$ready" != 1 ]; then
        log "Last poed PID: ${newpid:-none}"
        log "Last driver budget: $(cat "$P/power_limit" 2>/dev/null || printf unavailable) mW"
        log "Last MCU register: $(read_reg || printf unavailable)"
        log "Last monitoring state: $(cat "$P/poe_monitor" 2>/dev/null || printf unavailable)"
        log "Last MCU state: $(cat "$P/poe_monitor_status" 2>/dev/null || printf unavailable)"
        for p in 1 2 3 4; do
            log "Last port $p: $(cat "$P/$p" 2>/dev/null || printf unavailable)"
        done
        die 'PoE configuration/previously powered ports did not recover'
    fi
    log "New poed PID: $newpid"
    log "Driver budget after restart: $(cat "$P/power_limit") mW"
}

# Recovery never writes to load_fw or calls set_auto. A legacy rc1/rc2
# failed lock is recoverable only when its retained image and current kernel
# completion message establish a successful upload. Fail closed otherwise.
manager_active() {
    local proc other
    for proc in /proc/[0-9]*; do
        other=${proc##*/}
        [ "$other" != "$$" ] || continue
        [ -r "$proc/cmdline" ] || continue
        if tr '\000' '\n' < "$proc/cmdline" 2>/dev/null |
           grep -Eq '(^|/)(poe-led\.sh|poe-led-test\.sh)$'; then
            log "Another manager/test process may be active: PID $other"
            return 0
        fi
    done
    return 1
}

# Validate the stored pre-upload baseline, not the reset/default settings.
baseline_valid() {
    local p before
    for p in 1 2 3 4; do
        before=$(cat "$RUN/port-$p.before") || return 1
        port_valid "$before" || return 1
    done
}

recover_identity_ok() {
    local s v
    mcu_ready || return 1
    s=$(cat "$P/status") || return 1
    [ "$(field "$s" nports)" = 4 ] && [ "$(field "$s" fw_ver)" = 14 ] || return 1
    printf '%s\n' "$s" | grep -q ',chip_id=0x40,manufacture=0x3a,' || return 1
    v=$(field "$s" main_voltage) || return 1
    [ "$v" -ge 50000 ] && [ "$v" -le 57000 ]
}

recover_reg_ok() {
    # Only the normal state and observed post-upload defaults are supported.
    reg_auto_on "$1" || return 1
    set -- $1
    [ "$#" -eq 4 ] || return 1
    [ "$((0x$1 & 0xF8))" -eq 120 ] || return 1
    if [ "$((0x$2 & 0xF8))" -eq 56 ]; then
        case "$3 $4" in '40 03'|'C0 12') return 0 ;; esac
    elif [ "$((0x$2 & 0xF8))" -eq 0 ]; then
        [ "$3 $4" = '00 00' ] && return 0
    fi
    return 1
}

recover_evidence() {
    local attempt source expected last latest
    attempt=$(cat "$RUN/attempted") || return 1
    case "$attempt" in
        'apply patched'|'auto patched') TARGET=patched; expected=$PATCH_SHA ;;
        'restore stock') TARGET=stock; expected=$STOCK_SHA ;;
        *) return 1 ;;
    esac
    # rc3 records the unique path before touching hardware; older versions
    # leave it in the execution log. Never accept a generic completion line.
    last=$(awk '/Invoking native firmware loader: / {p=$NF} END {print p}' "$LOG") || return 1
    if [ -f "$RUN/upload-image" ]; then
        source=$(cat "$RUN/upload-image") || return 1
        [ "$source" = "$last" ] || return 1
    else
        source=$last
    fi
    case "$source" in "$RUN/fw-$TARGET."*) ;; *) return 1 ;; esac
    case "${source##*/}" in *[!a-zA-Z0-9._-]*) return 1 ;; esac
    [ ! -L "$source" ] && check_hash "$source" "$expected" || return 1
    dmesg > "$RUN/recover.dmesg" || return 1
    grep -Fq "Load $source complete" "$RUN/recover.dmesg" || return 1
    if grep -Fq "Load $source failed" "$RUN/recover.dmesg"; then return 1; fi
    # Do not claim a recovered image if another loader attempt occurred later.
    latest=$(awk '/rtl8238b.*fw size = |Load .* (complete|failed)$/ {line=$0} END {print line}' "$RUN/recover.dmesg") || return 1
    case "$latest" in *"Load $source complete") ;; *) return 1 ;; esac
    RECOVER_IMAGE=$source
    log "Confirmed prior $TARGET upload: $source"
}

recover_cleanup() {
    local rc=$1
    trap - 0 HUP INT TERM
    if [ "$rc" -ne 0 ]; then
        log "RECOVERY FAILED in phase: $phase"
        if [ "$RECOVER_TOUCHED" = 1 ]; then
            printf '%s\n' "uncertain state: recover-$phase" > "$RUN/failed"
            rm -f "$RUN/current"
            log 'No additional hardware writes or automatic retries; cold-power-cycle if uncertain'
        else
            log 'Recovery refused before hardware changes; original failure evidence retained'
        fi
    fi
    # Remove only our claim. Keep a failed operation's original lock on error.
    rmdir "$LOCK/recovery" 2>/dev/null || :
    if [ "$rc" -eq 0 ] || { [ "$RECOVER_OLD_LOCK" = 0 ] && [ "$RECOVER_TOUCHED" = 0 ]; }; then
        release_lock 2>/dev/null || log 'WARNING: cannot release lock; inspect runtime directory'
    fi
    return "$rc"
}

recover_main() {
    local owner failure reg again p state
    root_required
    init_runtime
    RECOVER_OLD_LOCK=0
    RECOVER_TOUCHED=0
    RECOVER_IMAGE=''
    phase=preflight
    if ! mkdir "$LOCK" 2>/dev/null; then
        [ -d "$LOCK" ] && [ ! -L "$LOCK" ] || die 'Invalid lock'
        [ -f "$RUN/failed" ] || die 'Lock without a recorded failure; do not take over an interrupted operation'
        RECOVER_OLD_LOCK=1
    fi
    if ! mkdir "$LOCK/recovery" 2>/dev/null; then
        die 'Another recovery is active or interrupted; inspect lock before proceeding'
    fi
    # Until ownership is established, do not overwrite or release the old lock.
    if [ "$RECOVER_OLD_LOCK" = 1 ] && [ -f "$LOCK/owner" ]; then
        owner=$(cat "$LOCK/owner")
        case "$owner" in ''|*[!0-9]*) rmdir "$LOCK/recovery"; die 'Invalid lock owner' ;; esac
        if [ -d "/proc/$owner" ]; then
            rmdir "$LOCK/recovery"
            die "Lock owner PID $owner still exists; do not take over"
        fi
    fi
    if manager_active; then
        rmdir "$LOCK/recovery"
        if [ "$RECOVER_OLD_LOCK" = 0 ]; then rmdir "$LOCK" 2>/dev/null || :; fi
        die 'Another manager/test is active; recovery refused'
    fi
    trap 'recover_cleanup $?' 0
    trap 'exit 1' HUP INT TERM
    printf '%s\n' "$$" > "$LOCK/owner" || die 'Cannot record recovery lock owner'
    rm -f "$ENABLE" || die 'Cannot disable automatic mode'
    say 'Automatic mode disabled. Recovery will not upload firmware.'
    exec >> "$LOG" 2>&1
    log '=== Starting manual recovery (no firmware upload) ==='
    compatibility || die 'Compatibility check failed'

    if [ ! -f "$RUN/failed" ]; then
        # No failed operation: recovery is a read-only health check.
        health_report || die 'No recorded recoverable failure; use normal recovery/cold boot'
        log 'SUCCESS: already healthy; no hardware changes'
        return 0
    fi
    failure=$(cat "$RUN/failed") || die 'Cannot read failure marker'
    log "Previous failure: $failure"
    case "$failure" in
        'uncertain state: upload'|'uncertain state: budget'|'uncertain state: restart'|'uncertain state: validation')
            recover_evidence || die 'Cannot establish a completed, verified firmware upload'
            ;;
        'pre-write failure; no retry this boot'|'host recovery failed')
            # This path must not assert that a new image was loaded.
            TARGET=''
            ;;
        *) die 'Failure phase is not eligible for recovery; cold boot recommended' ;;
    esac
    baseline_valid || die 'Missing or invalid pre-upload port baseline'
    recover_identity_ok || die 'MCU identity/readiness not verified'
    reg=$(read_reg) || die 'Cannot read current MCU register'
    log "Current MCU register: $reg"
    recover_reg_ok "$reg" || die 'Unexpected MCU register; no hardware writes allowed'
    if [ -z "$TARGET" ]; then
        reg_budget_ok "$reg" || die 'Pre-write failure with unexpected hardware budget'
    fi

    if health_core && ports_restored; then
        log 'PoE configuration already recovered; no daemon restart needed'
    else
        pid=$(get_poed_pid) || die 'Expected exactly one poed daemon'
        if ! poed_is_suspended && ! poed_is_running; then
            die 'Unknown poed process state'
        fi
        if ! monitor_is 0 && ! monitor_is 1; then die 'Unknown kernel monitor state'; fi
        RECOVER_TOUCHED=1
        phase=pause
        if ! poed_is_suspended; then
            log "Suspending poed PID $pid for recovery"
            kill -STOP "$pid" || die 'Cannot suspend poed'
            sleep 1
        fi
        poed_is_suspended || die 'poed not suspended'
        if ! monitor_is 0; then
            printf '%s' 0 > "$P/poe_monitor" || die 'Cannot pause monitoring'
        fi
        monitor_is 0 && poed_is_suspended || die 'Management not paused'
        recover_identity_ok || die 'MCU not ready while paused'
        reg=$(read_reg) || die 'Cannot read paused register'
        again=$(read_reg) || die 'Cannot verify paused register'
        [ "$reg" = "$again" ] && recover_reg_ok "$reg" || die 'Unexpected/unstable paused register'
        if ! reg_budget_ok "$reg"; then
            [ -n "$TARGET" ] || die 'No confirmed upload; cannot restore unexpected budget'
            phase=budget
            restore_budget
        else
            log 'Hardware power budget already 52000 mW; skipping budget write'
        fi
        restart_and_wait
    fi
    phase=validation
    health_report || die 'Final recovery health check failed'
    ports_restored || die 'Final recovery port configuration differs from baseline'
    if [ -n "$TARGET" ]; then
        printf '%s\n' "$TARGET" > "$RUN/current" || die 'Cannot record recovered image'
        # attempted is preserved; auto remains disabled and cannot re-upload.
        log "Recovered firmware image: $TARGET (confirmed upload; not reloaded)"
    fi
    rm -f "$RUN/failed" "$RUN/blocked" || die 'Cannot clear recovery markers'
    if [ -n "$RECOVER_IMAGE" ]; then rm -f "$RECOVER_IMAGE" || log 'WARNING: cannot remove retained image'; fi
    phase=complete
    log 'SUCCESS: PoE recovery completed without firmware upload'
    return 0
}

# Command dispatch.
[ "$#" -le 1 ] || { usage; exit 1; }
case "$MODE" in
    version) say 'poe-led 1.0.0-rc3'; exit 0 ;;
    status)
        if [ -f "$ENABLE" ]; then say 'Automatic mode: enabled'; else say 'Automatic mode: disabled'; fi
        for f in boot-id attempted current failed blocked; do
            [ ! -f "$RUN/$f" ] || say "$f: $(cat "$RUN/$f")"
        done
        [ ! -d "$LOCK" ] || say 'Lock exists (running or manual recovery required; see recover)'
        if [ ! -f "$RUN/current" ]; then say 'MCU image: not verified by this manager in this boot'; fi
        say "Log: $LOG"
        exit 0 ;;
    verify) root_required; compatibility; exit $? ;;
    health) root_required; compatibility && health_report; exit $? ;;
    enable|disable)
        root_required
        # Only alter the enable marker, not cron or flash configuration.
        if [ "$MODE" = enable ]; then
            [ ! -L "$ENABLE" ] || die 'Enable marker is a symlink'
            touch "$ENABLE" || die 'Cannot enable'
        else
            rm -f "$ENABLE" || die 'Cannot disable'
        fi
        say "Automatic mode: ${MODE}d; persist configuration separately if desired"
        exit 0 ;;
    recover) recover_main; exit $? ;;
    auto|apply|restore) ;;
    *) usage; exit 1 ;;
esac

root_required
if [ "$MODE" = auto ]; then
    [ -f "$ENABLE" ] || exit 0
    [ ! -f "$RUN/attempted" ] && [ ! -f "$RUN/failed" ] && [ ! -f "$RUN/blocked" ] || exit 0
    # Let the original UniFi services and PoE staging complete first.
    read -r uptime rest < /proc/uptime || exit 0
    [ "${uptime%%.*}" -ge "$MIN_UPTIME" ] 2>/dev/null || exit 0
    mcu_ready && monitor_is 1 && poed_is_running || exit 0
fi
init_runtime
[ ! -f "$RUN/failed" ] || die 'Previous failed operation; use recover'
mkdir "$LOCK" 2>/dev/null || { [ "$MODE" = auto ] && exit 0; die 'Lock exists: inspect status/log; use recover for a recorded failure'; }
trap 'cleanup $?' 0
trap 'exit 1' HUP INT TERM
printf '%s\n' "$$" > "$LOCK/owner" || die 'Cannot record lock owner'

# Recheck guards under lock to prevent overlapping automatic/manual execution.
[ ! -f "$RUN/failed" ] || die 'Previous failed operation; manual recovery required'
if [ "$MODE" = auto ]; then
    [ -f "$ENABLE" ] && [ ! -f "$RUN/attempted" ] && [ ! -f "$RUN/blocked" ] || exit 0
fi
if [ "$MODE" = restore ]; then
    [ ! -f "$ENABLE" ] || die 'Disable automatic mode before restoring stock'
    TARGET=stock
else
    TARGET=patched
fi
if [ -f "$RUN/current" ] && [ "$(cat "$RUN/current")" = "$TARGET" ]; then
    say "Already recorded as $TARGET in this boot; no upload"
    exit 0
fi

# Hardware operation logging is RAM-only. Auto preflight failures are blocked
# until reboot or an explicit manual attempt, so cron does not flood the log.
exec >> "$LOG" 2>&1
log "=== Starting $MODE ($TARGET) ==="
if ! compatibility; then
    printf '%s\n' 'compatibility failure' > "$RUN/blocked"
    die 'Compatibility check failed'
fi
if ! health_core; then
    printf '%s\n' 'preflight health failure' > "$RUN/blocked"
    die 'Preflight health check failed'
fi
pid=$(get_poed_pid) || die 'Expected exactly one poed daemon'
snapshot_ports || die 'Cannot snapshot port configuration'

# Unique path makes the kernel log's success message specific to this upload.
IMAGE=$(mktemp "$RUN/fw-$TARGET.XXXXXX") || die 'Cannot create unique firmware path'
# Keep a private path reservation; patcher requires nonexistent destination.
if [ "$TARGET" = patched ]; then
    rm -f "$IMAGE" || die 'Cannot prepare image path'
    /bin/sh "$BASE/patch-firmware.sh" "$STOCK" "$IMAGE" || die 'Local patch failed'
    check_hash "$IMAGE" "$PATCH_SHA" || die 'Patched image hash mismatch'
else
    cp "$STOCK" "$IMAGE" || die 'Cannot copy stock image'
    check_hash "$IMAGE" "$STOCK_SHA" || die 'Stock copy hash mismatch'
fi

# Mark attempt BEFORE any hardware changes. No automatic retry this boot.
printf '%s %s\n' "$MODE" "$TARGET" > "$RUN/attempted" || die 'Cannot mark attempt'
rm -f "$RUN/blocked" || die 'Cannot clear blocked marker'
printf '%s\n' "$IMAGE" > "$RUN/upload-image" || die 'Cannot record attempted image path'
phase=paused
suspended=1
kill -STOP "$pid" || die 'Cannot suspend poed'
sleep 1
poed_is_suspended || die 'poed did not stop'
monitor_paused=1
printf '%s' 0 > "$P/poe_monitor" || die 'Cannot stop monitoring'
monitor_is 0 && poed_is_suspended || die 'Management not paused'

phase=register-write
set_auto 0
rc=$?
case "$rc" in
    0) phase=register-cleared ;;
    1) phase=paused; die 'Register pre-write validation failed' ;;
    *) die 'Register state uncertain' ;;
esac
monitor_is 0 && poed_is_suspended || die 'Management unexpectedly resumed'

phase=upload
log "Invoking native firmware loader: $IMAGE"
# No newline: the old BusyBox printf may otherwise issue another procfs write.
printf '%s' "$IMAGE" > "$P/load_fw"
rc=$?
dmesg > "$RUN/upload.dmesg" || die 'Cannot verify loader log'
if [ "$rc" -ne 0 ]; then
    log "WARNING: loader command returned $rc; checking unique kernel completion message"
fi
grep -Fq "Load $IMAGE complete" "$RUN/upload.dmesg" || die 'No confirmed firmware upload'
if grep -Fq "Load $IMAGE failed" "$RUN/upload.dmesg"; then die 'Loader reported failure'; fi
log 'Firmware upload confirmed by kernel log'
reg=$(read_reg) || die 'Cannot read post-upload register'
log "Register after upload: $reg"
reg_auto_on "$reg" || die 'Loader did not restore automatic control bit'
monitor_is 0 && poed_is_suspended || die 'Management unexpectedly resumed after upload'
# Status 2 may be cached; we still must restore hardware power budget.
mcu_ready || die 'Unexpected MCU monitor state after upload'

phase=budget
restore_budget
restart_and_wait
phase=validation
health_report || die 'Final health check failed'
ports_restored || die 'Final port configuration differs from baseline'
printf '%s\n' "$TARGET" > "$RUN/current" || die 'Cannot record success'
phase=complete
log "SUCCESS: $TARGET firmware applied and PoE configuration restored"
exit 0
