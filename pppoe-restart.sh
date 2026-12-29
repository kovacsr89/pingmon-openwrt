#!/bin/sh

set -u
umask 077

PINGMON_PID_FILE="${PINGMON_PID_FILE:-/tmp/pingmon.lock.d/pid}"
RESOLVE_PID_FILE="${RESOLVE_PID_FILE:-/tmp/pingmon_resolve.lock.d/pid}"
RESTART_LOCK_DIR="${RESTART_LOCK_DIR:-/tmp/pppoe_restart.lock.d}"

LOG_TAG="${LOG_TAG:-pppoe-restart}"
WAN_INTERFACE="${WAN_INTERFACE:-wan}"
WAN6_INTERFACE="${WAN6_INTERFACE:-wan_6}"

WAIT_SECONDS="${WAIT_SECONDS:-2}"
MAX_WAIT_SECONDS="${MAX_WAIT_SECONDS:-105}"
RECONNECT_POLL_SECONDS="${RECONNECT_POLL_SECONDS:-2}"
RECONNECT_TIMEOUT="${RECONNECT_TIMEOUT:-60}"

LOCK_ACQUIRED=0

log_warning() {
    logger -p user.warn -t "$LOG_TAG" -- "$*"
}

log_error() {
    logger -p user.err -t "$LOG_TAG" -- "$*"
}

# Szinkronban tartandó: resolve.sh, measure.sh, pppoe-restart.sh
validate_non_negative_integer() {
    case "$2" in
        ''|0[0-9]*|*[!0-9]*)
            log_error "$1 must be a non-negative integer: $2"
            return 1
            ;;
    esac
    return 0
}

# Szinkronban tartandó: resolve.sh, measure.sh, pppoe-restart.sh
validate_positive_integer() {
    case "$2" in
        ''|0|0[0-9]*|*[!0-9]*)
            log_error "$1 must be a positive integer: $2"
            return 1
            ;;
    esac
    return 0
}

cleanup() {
    if [ "$LOCK_ACQUIRED" -eq 1 ]; then
        rm -f "$RESTART_LOCK_DIR/pid"
        rmdir "$RESTART_LOCK_DIR" 2>/dev/null || true
    fi
}

handle_signal() {
    log_warning "Script interrupted by signal"
    exit 1
}

trap cleanup EXIT
trap handle_signal HUP INT TERM

require_command() {
    command -v "$1" >/dev/null 2>&1 || {
        log_error "Required command not found: $1"
        exit 1
    }
}

# A logger ellenőrzése külön történik, mert a további hibák
# syslogba írásához maga a logger parancs szükséges.
if ! command -v logger >/dev/null 2>&1; then
    printf '%s\n' "Required command not found: logger" >&2
    exit 1
fi

for command_name in awk ifdown ifup mkdir rm rmdir sleep; do
    require_command "$command_name"
done

validate_positive_integer "WAIT_SECONDS" "$WAIT_SECONDS" || exit 1
validate_positive_integer "RECONNECT_POLL_SECONDS" "$RECONNECT_POLL_SECONDS" || exit 1
validate_positive_integer "RECONNECT_TIMEOUT" "$RECONNECT_TIMEOUT" || exit 1
validate_non_negative_integer "MAX_WAIT_SECONDS" "$MAX_WAIT_SECONDS" || exit 1

wait_for_pid_file() {
    wf_pid_file=$1
    wf_proc_name=$2
    wf_elapsed=0

    while [ -f "$wf_pid_file" ]; do
        wf_pid=""
        if ! read -r wf_pid 2>/dev/null < "$wf_pid_file"; then
            [ -e "$wf_pid_file" ] || break
        fi

        case "$wf_pid" in
            ''|0|0[0-9]*|*[!0-9]*)
                log_warning "Invalid $wf_proc_name PID file; aborting wait: $wf_pid_file"
                break
                ;;
        esac

        if ! kill -0 "$wf_pid" 2>/dev/null; then
            log_warning "Stale $wf_proc_name lock (PID=$wf_pid); process is no longer running"
            break
        fi

        if [ "$MAX_WAIT_SECONDS" -gt 0 ] && [ "$wf_elapsed" -ge "$MAX_WAIT_SECONDS" ]; then
            log_error "Timed out after ${wf_elapsed}s waiting for $wf_proc_name (PID=$wf_pid) to finish; aborting restart"
            return 1
        fi

        sleep "$WAIT_SECONDS"
        wf_elapsed=$((wf_elapsed + WAIT_SECONDS))
    done

    return 0
}

# Szinkronban tartandó: resolve.sh, measure.sh, pppoe-restart.sh
# Módosításkor mindhárom szkriptben azonos működést kell biztosítani.
is_iface_active() {
    ia_iface=$1
    ia_family=$2

    [ -n "$ia_iface" ] || return 1

    if command -v ifstatus >/dev/null 2>&1; then
        ia_status_json=$(ifstatus "$ia_iface" 2>/dev/null) || return 1
    elif command -v ubus >/dev/null 2>&1; then
        ia_status_json=$(ubus call "network.interface.$ia_iface" status 2>/dev/null) || return 1
    else
        return 1
    fi

    [ -n "$ia_status_json" ] || return 1

    printf '%s\n' "$ia_status_json" | awk -v fam="$ia_family" '
        { s = s "\n" $0 }
        END {
            if (s !~ /"up"[[:space:]]*:[[:space:]]*true/) exit 1
            if (fam == "ipv4") {
                exit (s ~ /"ipv4-address"[[:space:]]*:[[:space:]]*\[[^]]*"address"[[:space:]]*:/) ? 0 : 1
            }
            if (fam == "ipv6") {
                exit (s ~ /"ipv6-(address|prefix)"[[:space:]]*:[[:space:]]*\[[^]]*"address"[[:space:]]*:/) ? 0 : 1
            }
            exit 1
        }
    '
}

# A restart lock létrehozása és a PID kiírása megelőzi a többi szkript ellenőrzését,
# így a measure.sh és a resolve.sh már biztonságosan koordinálható vele.
if ! mkdir "$RESTART_LOCK_DIR" 2>/dev/null; then
    log_warning "Another pppoe-restart instance is already running; skipping"
    exit 0
fi
LOCK_ACQUIRED=1

if ! printf '%s\n' "$$" > "$RESTART_LOCK_DIR/pid"; then
    log_error "Could not write lock PID file: $RESTART_LOCK_DIR/pid"
    exit 1
fi

wait_for_pid_file "$PINGMON_PID_FILE" "pingmon" || exit 1
wait_for_pid_file "$RESOLVE_PID_FILE" "pingmon-resolve" || exit 1

if ! ifdown "$WAN_INTERFACE"; then
    log_error "Failed to bring down PPPoE interface: $WAN_INTERFACE"
    exit 1
fi

sleep 3

if ! ifup "$WAN_INTERFACE"; then
    log_error "Failed to bring up PPPoE interface: $WAN_INTERFACE"
    exit 1
fi

reconnected=0
elapsed=0
while [ "$elapsed" -lt "$RECONNECT_TIMEOUT" ]; do
    sleep "$RECONNECT_POLL_SECONDS"
    elapsed=$((elapsed + RECONNECT_POLL_SECONDS))

    if is_iface_active "$WAN_INTERFACE" ipv4 && is_iface_active "$WAN6_INTERFACE" ipv6; then
        reconnected=1
        break
    fi
done

if [ "$reconnected" -eq 1 ]; then
    : # Normál újracsatlakozás esetén nincs syslog-bejegyzés
else
    wan4_state="down"
    wan6_state="down"
    is_iface_active "$WAN_INTERFACE" ipv4 && wan4_state="up"
    is_iface_active "$WAN6_INTERFACE" ipv6 && wan6_state="up"
    if [ "$wan4_state" = "down" ]; then
        log_error "IPv4 WAN still down after ${RECONNECT_TIMEOUT}s (IPv6=$wan6_state)"
        exit 1
    fi
    log_warning "IPv4 restored, IPv6 not yet ready after ${RECONNECT_TIMEOUT}s; IPv6 may recover later"
fi

exit 0