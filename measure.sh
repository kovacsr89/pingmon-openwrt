#!/bin/sh

# A kliens 120 másodperces logikai blokkokat állít elő. Az fping szándékosan
# kb. 8 másodperces valós időközökkel mér, az eredmények mégis 10 másodperces
# RRD-slotokra kerülnek. Így kb. 20-30 másodperc tartalék marad PPPoE-re,
# DNS-feloldásra és feltöltésre. A -p 8000 érték tehát szándékos.

set -u
umask 077

RESOLVER_SCRIPT="${RESOLVER_SCRIPT:-/etc/pingmon/resolve.sh}"

RESOLVED_MAP_IPV4="${RESOLVED_MAP_IPV4:-/tmp/pingmon_resolved_ipv4.map}"
HISTORY_FILE_IPV4="${HISTORY_FILE_IPV4:-/tmp/pingmon_history_ipv4.log}"
LAST_SENT_FILE_IPV4="${LAST_SENT_FILE_IPV4:-/tmp/pingmon_last_sent_ipv4}"
VPS_URL_IPV4="${VPS_URL_IPV4:-http://172.19.1.2:8080/ingest/ipv4}"
LOG_TAG_IPV4="${LOG_TAG_IPV4:-pingmon-ipv4}"

RESOLVED_MAP_IPV6="${RESOLVED_MAP_IPV6:-/tmp/pingmon_resolved_ipv6.map}"
HISTORY_FILE_IPV6="${HISTORY_FILE_IPV6:-/tmp/pingmon_history_ipv6.log}"
LAST_SENT_FILE_IPV6="${LAST_SENT_FILE_IPV6:-/tmp/pingmon_last_sent_ipv6}"
VPS_URL_IPV6="${VPS_URL_IPV6:-http://172.19.1.2:8080/ingest/ipv6}"
LOG_TAG_IPV6="${LOG_TAG_IPV6:-pingmon-ipv6}"

WAN_INTERFACE="${WAN_INTERFACE:-wan}"
WAN6_INTERFACE="${WAN6_INTERFACE:-wan_6}"
PPPOE_RESTART_LOCK_DIR="${PPPOE_RESTART_LOCK_DIR:-/tmp/pppoe_restart.lock.d}"
WAN_WAIT_SECONDS="${WAN_WAIT_SECONDS:-2}"
WAN_MAX_WAIT_SECONDS="${WAN_MAX_WAIT_SECONDS:-15}"

LOCK_DIR="${LOCK_DIR:-/tmp/pingmon.lock.d}"
MAX_LINES="${MAX_LINES:-8640}"
BATCH_LINES="${BATCH_LINES:-60}"
LOG_TAG="${LOG_TAG:-pingmon}"

TMP_DIR="${TMPDIR:-/tmp}/pingmon_measure.$$"
LOCK_ACQUIRED=0
PID_IPV4=""
PID_IPV6=""

log_error() {
    logger -p user.err -t "$LOG_TAG" -- "$*"
}

log_warning() {
    logger -p user.warn -t "$LOG_TAG" -- "$*"
}

log_family_error() {
    lf_tag=$1
    shift
    logger -p user.err -t "$lf_tag" -- "$*"
}

log_family_warning() {
    lf_tag=$1
    shift
    logger -p user.warn -t "$lf_tag" -- "$*"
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
    rm -rf "$TMP_DIR"

    if [ "$LOCK_ACQUIRED" -eq 1 ]; then
        rm -f "$LOCK_DIR/pid"
        rmdir "$LOCK_DIR" 2>/dev/null || true
    fi
}

handle_signal() {
    log_warning "Script interrupted by signal"
    [ -n "$PID_IPV4" ] && kill "$PID_IPV4" 2>/dev/null || true
    [ -n "$PID_IPV6" ] && kill "$PID_IPV6" 2>/dev/null || true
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

for command_name in awk cut sort tail head curl fping wc mv cat cp date mkdir rm rmdir sleep; do
    require_command "$command_name"
done

validate_positive_integer "MAX_LINES" "$MAX_LINES" || exit 1
validate_positive_integer "BATCH_LINES" "$BATCH_LINES" || exit 1
validate_positive_integer "WAN_WAIT_SECONDS" "$WAN_WAIT_SECONDS" || exit 1
validate_non_negative_integer "WAN_MAX_WAIT_SECONDS" "$WAN_MAX_WAIT_SECONDS" || exit 1

# OpenWrt-kompatibilis, atomi mkdir-alapú lock.
# A lock a /tmp alatt van, ezért rebootkor az esetleges elárvult lock is eltűnik.
# Szándékosan nincs rm -rf alapú stale-lock helyreállítás.
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    # Egy másik példány már fut. Ez a rövid időközönkénti cronindítás
    # mellett normális állapot lehet, ezért nem naplózzuk.
    exit 0
fi

LOCK_ACQUIRED=1

if ! printf '%s\n' "$$" > "$LOCK_DIR/pid"; then
    log_error "Could not write lock PID file: $LOCK_DIR/pid"
    exit 1
fi

if ! mkdir -p "$TMP_DIR"; then
    log_error "Could not create temporary directory: $TMP_DIR"
    exit 1
fi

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

# Szinkronban tartandó: resolve.sh, measure.sh
# Ellenőrzi, hogy fut-e éppen PPPoE-újraindítás.
# Beragadt (halott PID-es) lock esetén figyelmeztet, de nem törli a másik szkript lockját.
is_restart_lock_active() {
    [ -d "$PPPOE_RESTART_LOCK_DIR" ] || return 1

    ir_pid=""
    if [ -r "$PPPOE_RESTART_LOCK_DIR/pid" ]; then
        read -r ir_pid 2>/dev/null < "$PPPOE_RESTART_LOCK_DIR/pid" || true
    fi

    case "$ir_pid" in
        ''|0|0[0-9]*|*[!0-9]*)
            # A könyvtár épp most jöhetett létre, vagy még nincs érvényes PID:
            # biztonsági okból aktív karbantartásnak tekintjük.
            return 0
            ;;
    esac

    if kill -0 "$ir_pid" 2>/dev/null; then
        return 0
    fi

    log_warning "Stale PPPoE restart lock detected (PID=$ir_pid); ignoring lock"
    return 1
}

# A mérési lock már a restart-lock vizsgálata előtt a miénk.
# A restart a mérési lock megszűnésére vár, ezért nincs check-then-act rés.
if is_restart_lock_active; then
    # Karbantartás alatt nem keletkezik mesterséges packet loss.
    exit 0
fi

# 1. Megvárjuk a WAN interfészek felépülését (normál üzemben 0 mp).
waited=0
while [ "$waited" -lt "$WAN_MAX_WAIT_SECONDS" ]; do
    v4_ok=1
    v6_ok=1
    ! is_iface_active "$WAN_INTERFACE" ipv4 && v4_ok=0
    ! is_iface_active "$WAN6_INTERFACE" ipv6 && v6_ok=0
    [ "$v4_ok" -eq 1 ] && [ "$v6_ok" -eq 1 ] && break
    sleep "$WAN_WAIT_SECONDS"
    waited=$((waited + WAN_WAIT_SECONDS))
done

# 2. Ha bármelyik protokollhoz hiányzik a feloldott lista (pl. reboot után,
# vagy ha csak az egyik .map fájl esett ki), a főfolyamatban pótoljuk csak
# a hiányzó protokollt (így a resolver $PPID-ja megegyezik a lock PID-del).
NEED_RESOLVE_ARGS=""
[ ! -s "$RESOLVED_MAP_IPV4" ] && NEED_RESOLVE_ARGS="ipv4"
[ ! -s "$RESOLVED_MAP_IPV6" ] && NEED_RESOLVE_ARGS="${NEED_RESOLVE_ARGS:+$NEED_RESOLVE_ARGS }ipv6"

if [ -n "$NEED_RESOLVE_ARGS" ]; then
    if [ -x "$RESOLVER_SCRIPT" ]; then
        # shellcheck disable=SC2086
        if ! "$RESOLVER_SCRIPT" $NEED_RESOLVE_ARGS; then
            log_warning "Initial resolver run returned non-zero status ($NEED_RESOLVE_ARGS): $RESOLVER_SCRIPT"
        fi
    else
        log_warning "Resolver script is missing or not executable: $RESOLVER_SCRIPT"
    fi
fi

# Az időbélyeget a várakozás és az esetleges feloldás után rögzítjük.
NOW=$(date +%s)
TS=$((NOW - (NOW % 120)))

measure_family() {
    family=$1

    if [ "$family" = "ipv6" ]; then
        resolved_map="$RESOLVED_MAP_IPV6"
        history_file="$HISTORY_FILE_IPV6"
        last_sent_file="$LAST_SENT_FILE_IPV6"
        vps_url="$VPS_URL_IPV6"
        tag="$LOG_TAG_IPV6"
        no_targets_msg="No resolved IPv6 targets"
    else
        resolved_map="$RESOLVED_MAP_IPV4"
        history_file="$HISTORY_FILE_IPV4"
        last_sent_file="$LAST_SENT_FILE_IPV4"
        vps_url="$VPS_URL_IPV4"
        tag="$LOG_TAG_IPV4"
        no_targets_msg="No resolved IPv4 targets"
    fi

    if [ ! -s "$resolved_map" ]; then
        log_family_error "$tag" "Resolved target map is missing or empty: $resolved_map"
        return 1
    fi

    snap_map="$TMP_DIR/map_${family}.snap"
    if ! cp "$resolved_map" "$snap_map"; then
        log_family_error "$tag" "Could not snapshot target map: $resolved_map"
        return 1
    fi

    unique_ips=$(
        cut -d'|' -f3 "$snap_map" |
            awk 'NF { gsub(/^[ \t]+|[ \t]+$/, ""); print }' |
            sort -u
    )

    if [ -z "$unique_ips" ]; then
        log_family_error "$tag" "$no_targets_msg"
        return 1
    fi

    tmp_fping="$TMP_DIR/fping_${family}.out"
    new_rows="$TMP_DIR/rows_${family}.out"

    # Az fping nem nulla státusza packet loss vagy unreachable cél esetén
    # normális lehet, ezért önmagában nem minősül scripthibának.
    if [ "$family" = "ipv6" ]; then
        printf '%s\n' "$unique_ips" |
            fping -6 -C 12 -p 8000 -i 25 -t 2000 -B 1 -r 1 -q \
                >"$tmp_fping" 2>&1
    else
        printf '%s\n' "$unique_ips" |
            fping -4 -C 12 -p 8000 -i 25 -t 2000 -B 1 -r 1 -q \
                >"$tmp_fping" 2>&1
    fi

    fping_rc=$?

    if [ ! -s "$tmp_fping" ]; then
        log_family_error "$tag" "fping produced no output; rc=$fping_rc"
        return 1
    fi

    awk -F'|' -v base_ts="$TS" -v family="$family" '
    function norm_addr(addr,    z) {
        gsub(/^[ \t]+|[ \t]+$/, "", addr)
        if (family == "ipv6") {
            z = index(addr, "%")
            if (z > 0) {
                return tolower(substr(addr, 1, z - 1)) substr(addr, z)
            }
            return tolower(addr)
        }
        return addr
    }

    FILENAME == ARGV[1] {
        if (!match($0, /[[:space:]]:[[:space:]]/)) next

        ip = norm_addr(substr($0, 1, RSTART - 1))
        vals_str = substr($0, RSTART + RLENGTH)

        n = split(vals_str, vals, /[ \t]+/)
        idx = 0

        for (i = 1; i <= n; i++) {
            if (vals[i] != "") {
                idx++
                res[ip, idx] = (vals[i] == "-") ? "U" : vals[i]
            }
        }

        next
    }

    {
        grp = $1
        id = $2
        ip = norm_addr($3)

        gsub(/^[ \t]+|[ \t]+$/, "", grp)
        gsub(/^[ \t]+|[ \t]+$/, "", id)

        if (grp == "" || id == "" || ip == "") next

        for (r = 1; r <= 12; r++) {
            v = res[ip, r]

            if (v == "") v = "U"

            entry = grp "." id "=" v

            if (line[r] == "") {
                line[r] = entry
            } else {
                line[r] = line[r] "," entry
            }
        }
    }

    END {
        for (r = 1; r <= 12; r++) {
            if (line[r] != "") {
                print (base_ts + (r - 1) * 10) "|" line[r]
            }
        }
    }
    ' "$tmp_fping" "$snap_map" > "$new_rows"

    if [ ! -s "$new_rows" ]; then
        log_family_error "$tag" "No measurement rows were generated"
        return 1
    fi

    # Pontosan 12 logikai mintát várunk. Eltérésnél nem írunk részleges blokkot.
    new_row_count=$(wc -l < "$new_rows" | awk '{print $1}')

    if [ "$new_row_count" -ne 12 ]; then
        log_family_error "$tag" "Expected 12 measurement rows, got $new_row_count"
        return 1
    fi

    # Dupla vagy kézi indítás esetén ne kerüljön ugyanaz a 120 másodperces
    # logikai blokk kétszer a historyba.
    last_history_ts=0

    if [ -s "$history_file" ]; then
        last_history_ts=$(tail -n 1 "$history_file" | cut -d'|' -f1)

        case "$last_history_ts" in
            ''|*[!0-9]*)
                log_family_error "$tag" "Invalid final timestamp in history file: $history_file"
                return 1
                ;;
        esac
    fi

    if [ "$last_history_ts" -ge "$TS" ]; then
        log_family_warning "$tag" "Measurement block $TS already exists; duplicate not appended"
    else
        if ! cat "$new_rows" >> "$history_file"; then
            log_family_error "$tag" "Could not append measurement rows to history file: $history_file"
            return 1
        fi
    fi

    # A history gördülő pufferként legfeljebb MAX_LINES sort tart meg.
    line_count=$(wc -l < "$history_file" | awk '{print $1}')

    if [ "$line_count" -gt "$MAX_LINES" ]; then
        if tail -n "$MAX_LINES" "$history_file" > "${history_file}.tmp"; then
            if ! mv "${history_file}.tmp" "$history_file"; then
                rm -f "${history_file}.tmp"
                log_family_error "$tag" "Could not replace trimmed history file: $history_file"
                return 1
            fi
        else
            rm -f "${history_file}.tmp"
            log_family_error "$tag" "Could not trim history buffer: $history_file"
            return 1
        fi
    fi

    last_sent=0

    if [ -r "$last_sent_file" ]; then
        last_sent=$(cat "$last_sent_file" 2>/dev/null || true)

        case "$last_sent" in
            ''|*[!0-9]*)
                log_family_warning "$tag" "Invalid last-sent marker; using zero"
                last_sent=0
                ;;
        esac
    fi

    to_send=$(
        awk -F'|' -v last="$last_sent" \
            '$1 ~ /^[0-9]+$/ && $1 > last {print}' \
            "$history_file" |
            head -n "$BATCH_LINES"
    )

    if [ -n "$to_send" ]; then
        http_code=$(
            printf '%s\n' "$to_send" |
                curl -sS -o /dev/null -w '%{http_code}' \
                    --connect-timeout 5 \
                    --max-time 20 \
                    --data-binary @- \
                    "$vps_url"
        )

        curl_rc=$?

        if [ "$curl_rc" -ne 0 ]; then
            log_family_error "$tag" "Transport error: curl_rc=$curl_rc http_code=${http_code:-none}"
            return 1
        fi

        case "$http_code" in
            200)
                last_ack=$(
                    printf '%s\n' "$to_send" |
                        tail -n 1 |
                        cut -d'|' -f1
                )

                case "$last_ack" in
                    ''|*[!0-9]*)
                        log_family_error "$tag" "Server returned success, but the batch has an invalid final timestamp"
                        return 1
                        ;;
                esac

                if ! printf '%s\n' "$last_ack" > "${last_sent_file}.tmp"; then
                    rm -f "${last_sent_file}.tmp"
                    log_family_error "$tag" "Could not write temporary last-sent marker: ${last_sent_file}.tmp"
                    return 1
                fi

                if ! mv "${last_sent_file}.tmp" "$last_sent_file"; then
                    rm -f "${last_sent_file}.tmp"
                    log_family_error "$tag" "Could not update last-sent marker: $last_sent_file"
                    return 1
                fi

                # A sikeres feltöltést szándékosan nem naplózzuk.
                ;;

            400)
                log_family_error "$tag" "Permanent payload rejection (HTTP 400); queue remains blocked for inspection"
                return 2
                ;;

            403)
                log_family_error "$tag" "Client rejected by server (HTTP 403); check WireGuard IP configuration"
                return 3
                ;;

            5??)
                log_family_error "$tag" "Temporary server error: HTTP $http_code"
                return 1
                ;;

            *)
                log_family_error "$tag" "Unexpected HTTP response: ${http_code:-none}"
                return 1
                ;;
        esac
    fi

    return 0
}

# 3. Indítás közvetlenül a .map fájl megléte és az interfész állapota alapján.
if [ -s "$RESOLVED_MAP_IPV4" ]; then
    if is_iface_active "$WAN_INTERFACE" ipv4; then
        measure_family ipv4 &
        PID_IPV4=$!
    else
        log_family_warning "$LOG_TAG_IPV4" "WAN IPv4 not ready after ${waited}s; skipping IPv4 block"
    fi
fi

if [ -s "$RESOLVED_MAP_IPV6" ]; then
    if is_iface_active "$WAN6_INTERFACE" ipv6; then
        measure_family ipv6 &
        PID_IPV6=$!
    else
        log_family_warning "$LOG_TAG_IPV6" "WAN IPv6 not ready after ${waited}s; skipping IPv6 block"
    fi
fi

RC_IPV4=0
RC_IPV6=0

if [ -n "$PID_IPV4" ]; then
    wait "$PID_IPV4" || RC_IPV4=$?
fi

if [ -n "$PID_IPV6" ]; then
    wait "$PID_IPV6" || RC_IPV6=$?
fi

if [ "$RC_IPV4" -eq 0 ] && [ "$RC_IPV6" -eq 0 ]; then
    exit 0
elif [ "$RC_IPV4" -eq "$RC_IPV6" ]; then
    exit "$RC_IPV4"
elif [ "$RC_IPV4" -eq 0 ]; then
    exit "$RC_IPV6"
elif [ "$RC_IPV6" -eq 0 ]; then
    exit "$RC_IPV4"
else
    exit 1
fi