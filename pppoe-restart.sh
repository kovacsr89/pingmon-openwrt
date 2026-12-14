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

log_info() {
    logger -p daemon.info -t "$LOG_TAG" -- "$*"
}

log_warning() {
    logger -p daemon.warning -t "$LOG_TAG" -- "$*"
}

log_error() {
    logger -p daemon.err -t "$LOG_TAG" -- "$*"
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

if ! command -v logger >/dev/null 2>&1; then
    printf '%s\n' "Required command not found: logger" >&2
    exit 1
fi

for command_name in awk cat ifdown ifup mkdir rm rmdir sleep; do
    require_command "$command_name"
done

for num_var in WAIT_SECONDS MAX_WAIT_SECONDS RECONNECT_POLL_SECONDS RECONNECT_TIMEOUT; do
    eval "val=\$$num_var"
    case "$val" in
        ''|0|*[!0-9]*)
            log_error "$num_var must be a positive integer: $val"
            exit 1
            ;;
    esac
done

wait_for_pid_file() {
    pid_file=$1
    proc_name=$2
    elapsed=0

    while [ -f "$pid_file" ]; do
        if [ "$elapsed" -ge "$MAX_WAIT_SECONDS" ]; then
            log_warning "Timeout (${MAX_WAIT_SECONDS}s) waiting for $proc_name to finish; aborting wait"
            break
        fi

        pid=$(cat "$pid_file" 2>/dev/null)
        case "$pid" in
            ''|0|*[!0-9]*)
                log_warning "Invalid $proc_name PID file; aborting wait"
                break
                ;;
        esac

        if ! kill -0 "$pid" 2>/dev/null; then
            log_warning "Stale $proc_name lock (PID=$pid); process is no longer running"
            break
        fi

        sleep "$WAIT_SECONDS"
        elapsed=$((elapsed + WAIT_SECONDS))
    done
}

is_iface_active() {
    iface=$1
    family=$2

    [ -z "$iface" ] && return 0

    if command -v ifstatus >/dev/null 2>&1; then
        status_json=$(ifstatus "$iface" 2>/dev/null) || return 1
    elif command -v ubus >/dev/null 2>&1; then
        status_json=$(ubus call "network.interface.$iface" status 2>/dev/null) || return 1
    else
        return 0
    fi

    [ -n "$status_json" ] || return 1

    printf '%s\n' "$status_json" | awk -v fam="$family" '
        { s = s "\n" $0 }
        END {
            if (s !~ /"up"[[:space:]]*:[[:space:]]*true/) exit 1
            if (fam == "ipv4") {
                exit (s ~ /"ipv4-address"[[:space:]]*:[[:space:]]*\[[^]]*"address"[[:space:]]*:/) ? 0 : 1
            }
            if (fam == "ipv6") {
                exit (s ~ /"ipv6-(address|prefix)"[[:space:]]*:[[:space:]]*\[[^]]*"address"[[:space:]]*:/) ? 0 : 1
            }
            exit 0
        }
    '
}

if ! mkdir "$RESTART_LOCK_DIR" 2>/dev/null; then
    log_warning "Another pppoe-restart instance is already running; skipping"
    exit 0
fi
LOCK_ACQUIRED=1

if ! printf '%s\n' "$$" > "$RESTART_LOCK_DIR/pid"; then
    log_error "Could not write lock PID file: $RESTART_LOCK_DIR/pid"
    exit 1
fi

wait_for_pid_file "$PINGMON_PID_FILE" "pingmon"
wait_for_pid_file "$RESOLVE_PID_FILE" "pingmon-resolve"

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
    : # Normal reconnect: no syslog noise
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