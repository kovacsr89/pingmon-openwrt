#!/bin/sh

set -u
umask 077

TARGETS_FILE_IPV4="${TARGETS_FILE_IPV4:-/etc/pingmon/targets_ipv4.conf}"
RESOLVED_MAP_IPV4="${RESOLVED_MAP_IPV4:-/tmp/pingmon_resolved_ipv4.map}"
CACHE_FILE_IPV4="${CACHE_FILE_IPV4:-/tmp/pingmon_resolved_ipv4.cache}"
PINGMON_PID_FILE_IPV4="${PINGMON_PID_FILE_IPV4:-/tmp/pingmon.lock.d/pid}"

TARGETS_FILE_IPV6="${TARGETS_FILE_IPV6:-/etc/pingmon/targets_ipv6.conf}"
RESOLVED_MAP_IPV6="${RESOLVED_MAP_IPV6:-/tmp/pingmon_resolved_ipv6.map}"
CACHE_FILE_IPV6="${CACHE_FILE_IPV6:-/tmp/pingmon_resolved_ipv6.cache}"
PINGMON_PID_FILE_IPV6="${PINGMON_PID_FILE_IPV6:-/tmp/pingmon.lock.d/pid}"

CACHE_TTL="${CACHE_TTL:-0}"
MAX_RETRY_HOSTS="${MAX_RETRY_HOSTS:-${DNS_RETRY_BUDGET:-3}}"
DNS_RETRY_DELAY="${DNS_RETRY_DELAY:-2}"
MAX_PARALLEL="${MAX_PARALLEL:-32}"
LOCK_DIR="${LOCK_DIR:-/tmp/pingmon_resolve.lock.d}"
PPPOE_RESTART_LOCK_DIR="${PPPOE_RESTART_LOCK_DIR:-/tmp/pppoe_restart.lock.d}"
WAIT_SECONDS="${WAIT_SECONDS:-5}"
MAX_WAIT_SECONDS="${MAX_WAIT_SECONDS:-105}"
LOG_TAG="${LOG_TAG:-pingmon-resolve}"
WAN_INTERFACE="${WAN_INTERFACE:-wan}"
WAN6_INTERFACE="${WAN6_INTERFACE:-wan_6}"
DNS_PROBE_HOST="${DNS_PROBE_HOST:-k.root-servers.net}"
DNS_PROBE_EXPECTED_IPV4="${DNS_PROBE_EXPECTED_IPV4-193.0.14.129}"
DNS_PROBE_EXPECTED_IPV6="${DNS_PROBE_EXPECTED_IPV6-2001:7fd::1}"
DNS_SERVER_IPV4_PRIMARY="${DNS_SERVER_IPV4_PRIMARY-84.2.44.1}"
DNS_SERVER_IPV4_SECONDARY="${DNS_SERVER_IPV4_SECONDARY-84.2.46.1}"
DNS_SERVER_IPV6_PRIMARY="${DNS_SERVER_IPV6_PRIMARY-2001:4c48:1::1}"
DNS_SERVER_IPV6_SECONDARY="${DNS_SERVER_IPV6_SECONDARY-2001:4c48:2::1}"

TMP_DIR="${TMPDIR:-/tmp}/pingmon_resolve.$$"
CURRENT_TMP_MAP=""
CURRENT_TMP_CACHE=""

LOCK_OWNED=0
RECOVERY_LOCK_OWNED=0
OVERALL_RC=0

# Közös awk segédfüggvények IPv4/IPv6 validáláshoz és normalizáláshoz
AWK_IP_HELPERS='
function is_ipv4(str,    n, oct, i) {
    n = split(str, oct, ".")
    if (n != 4) return 0
    for (i = 1; i <= 4; i++) {
        if (oct[i] !~ /^(0|[1-9][0-9]*)$/ || oct[i] + 0 > 255) return 0
    }
    return 1
}

function is_ipv6_pure(str,    idx, left, right, n, grp, i, l_cnt, r_cnt) {
    if (str == "" || index(str, ":::") > 0) return 0
    idx = index(str, "::")
    if (idx > 0) {
        left = substr(str, 1, idx - 1)
        right = substr(str, idx + 2)
        if (index(right, "::") > 0) return 0
        if (left ~ /^:/ || left ~ /:$/ \vert{}\vert{} right ~ /^:/ \vert{}\vert{} right ~ /:$/) return 0

        l_cnt = 0
        if (left != "") {
            l_cnt = split(left, grp, ":")
            for (i = 1; i <= l_cnt; i++) {
                if (grp[i] !~ /^[0-9A-Fa-f][0-9A-Fa-f]?[0-9A-Fa-f]?[0-9A-Fa-f]?$/) return 0
            }
        }

        r_cnt = 0
        if (right != "") {
            r_cnt = split(right, grp, ":")
            for (i = 1; i <= r_cnt; i++) {
                if (grp[i] !~ /^[0-9A-Fa-f][0-9A-Fa-f]?[0-9A-Fa-f]?[0-9A-Fa-f]?$/) return 0
            }
        }

        return (l_cnt + r_cnt <= 7) ? 1 : 0
    }

    n = split(str, grp, ":")
    if (n != 8) return 0
    for (i = 1; i <= 8; i++) {
        if (grp[i] !~ /^[0-9A-Fa-f][0-9A-Fa-f]?[0-9A-Fa-f]?[0-9A-Fa-f]?$/) return 0
    }
    return 1
}

function is_ipv6(str, allow_zone,    z_idx, i, last_colon, v6_prefix, v4_part) {
    if (allow_zone) {
        z_idx = index(str, "%")
        if (z_idx > 0) {
            if (substr(str, z_idx + 1) !~ /^[A-Za-z0-9_.-]+$/) return 0
            str = substr(str, 1, z_idx - 1)
        }
    }
    if (index(str, ".") > 0) {
        if (index(str, ":::") > 0) return 0
        last_colon = 0
        for (i = length(str); i >= 1; i--) {
            if (substr(str, i, 1) == ":") {
                last_colon = i
                break
            }
        }
        if (last_colon == 0) return 0
        v6_prefix = substr(str, 1, last_colon - 1)
        v4_part = substr(str, last_colon + 1)
        if (!is_ipv4(v4_part)) return 0
        return is_ipv6_pure(v6_prefix ":0:0")
    }
    return is_ipv6_pure(str)
}

function valid_addr(str, allow_zone) {
    return (family == "ipv6") ? is_ipv6(str, allow_zone) : is_ipv4(str)
}

function norm_addr(str) {
    return (family == "ipv6") ? tolower(str) : str
}
'

log_error() {
    logger -p user.err -t "$LOG_TAG" -- "$*"
}

log_warning() {
    logger -p user.warn -t "$LOG_TAG" -- "$*"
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

clear_family_tmp() {
    [ -n "$CURRENT_TMP_MAP" ] && rm -f "$CURRENT_TMP_MAP"
    [ -n "$CURRENT_TMP_CACHE" ] && rm -f "$CURRENT_TMP_CACHE"
    CURRENT_TMP_MAP=""
    CURRENT_TMP_CACHE=""
}

cleanup() {
    clear_family_tmp
    rm -rf "$TMP_DIR"
    if [ "$LOCK_OWNED" -eq 1 ]; then
        rm -rf "$LOCK_DIR"
    fi
    if [ "$RECOVERY_LOCK_OWNED" -eq 1 ]; then
        rmdir "${LOCK_DIR}.recover" 2>/dev/null || true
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

for command_name in awk cmp date mkdir mv nslookup rm sleep; do
    require_command "$command_name"
done

validate_non_negative_integer "CACHE_TTL" "$CACHE_TTL" || exit 1
validate_non_negative_integer "MAX_RETRY_HOSTS" "$MAX_RETRY_HOSTS" || exit 1
validate_non_negative_integer "DNS_RETRY_DELAY" "$DNS_RETRY_DELAY" || exit 1
validate_non_negative_integer "MAX_WAIT_SECONDS" "$MAX_WAIT_SECONDS" || exit 1

validate_positive_integer "MAX_PARALLEL" "$MAX_PARALLEL" || exit 1
validate_positive_integer "WAIT_SECONDS" "$WAIT_SECONDS" || exit 1

add_family() {
    case " $FAMILIES_TO_RUN " in
        *" $1 "*) ;;
        *) FAMILIES_TO_RUN="${FAMILIES_TO_RUN:+$FAMILIES_TO_RUN }$1" ;;
    esac
}

FAMILIES_TO_RUN=""
if [ "$#" -eq 0 ]; then
    FAMILIES_TO_RUN="ipv4 ipv6"
else
    for arg in "$@"; do
        case "$arg" in
            ipv4|ipv6)
                add_family "$arg"
                ;;
            all)
                add_family ipv4
                add_family ipv6
                ;;
            *)
                log_error "Invalid address family argument: $arg (expected: ipv4, ipv6, all)"
                exit 1
                ;;
        esac
    done
fi

acquire_lock() {
    # Egyetlen falióra-alapú időkeret a teljes lock-szerzésre, a helyreállítással együtt.
    al_start=$(date +%s)
    while :; do
        if mkdir "$LOCK_DIR" 2>/dev/null; then
            LOCK_OWNED=1
            if ! printf '%s\n' "$$" > "$LOCK_DIR/pid"; then
                log_error "Could not write resolver lock PID file: $LOCK_DIR/pid"
                exit 1
            fi
            return 0
        fi

        al_now=$(date +%s)
        if [ "$MAX_WAIT_SECONDS" -gt 0 ] &&
           [ $((al_now - al_start)) -ge "$MAX_WAIT_SECONDS" ]; then
            if [ -d "${LOCK_DIR}.recover" ]; then
                log_error "Timed out waiting for resolver lock after ${MAX_WAIT_SECONDS}s; recovery lock exists: ${LOCK_DIR}.recover (manual inspection required)"
            else
                log_error "Timed out waiting for resolver lock after ${MAX_WAIT_SECONDS}s"
            fi
            return 1
        fi

        al_old_pid=""
        if [ -r "$LOCK_DIR/pid" ]; then
            read -r al_old_pid 2>/dev/null < "$LOCK_DIR/pid" || true
        fi
        case "$al_old_pid" in
            ''|0|0[0-9]*|*[!0-9]*) ;;
            *)
                if kill -0 "$al_old_pid" 2>/dev/null; then
                    sleep "$WAIT_SECONDS"
                    continue
                fi
                ;;
        esac

        # A helyreállítási lock sorba rendezi a beragadt lock takarítását a versengő példányok között.
        if ! mkdir "${LOCK_DIR}.recover" 2>/dev/null; then
            sleep "$WAIT_SECONDS"
            continue
        fi
        RECOVERY_LOCK_OWNED=1
        # Türelmi idő egy frissen létrehozott lock-könyvtár PID-jének kiírásához.
        sleep 1
        al_old_pid=""
        if [ -r "$LOCK_DIR/pid" ]; then
            read -r al_old_pid 2>/dev/null < "$LOCK_DIR/pid" || true
        fi
        case "$al_old_pid" in
            ''|0|0[0-9]*|*[!0-9]*) ;;
            *)
                if kill -0 "$al_old_pid" 2>/dev/null; then
                    rmdir "${LOCK_DIR}.recover" 2>/dev/null || true
                    RECOVERY_LOCK_OWNED=0
                    continue
                fi
                ;;
        esac
        # Csak élő tulajdonos nélküli lock távolítható el.
        if [ -d "$LOCK_DIR" ]; then
            log_warning "Removing stale resolver lock (PID=${al_old_pid:-unknown})"
            rm -rf "$LOCK_DIR"
        fi
        rmdir "${LOCK_DIR}.recover" 2>/dev/null || true
        RECOVERY_LOCK_OWNED=0
    done
}

wait_for_pingmon() {
    wp_pid_file=$1
    wp_family=$2
    wp_waited=0
    wp_logged_wait=0

    while [ -f "$wp_pid_file" ]; do
        wp_pid=""
        if ! read -r wp_pid 2>/dev/null < "$wp_pid_file"; then
            [ -e "$wp_pid_file" ] || break
        fi

        case "$wp_pid" in
            ''|0|0[0-9]*|*[!0-9]*)
                log_warning "[$wp_family] Invalid pingmon PID file; aborting wait: $wp_pid_file"
                break
                ;;
        esac

        # Ha maga a mérőszkript indította ezt a resolvert (pl. reboot után),
        # nem szabad a szülőfolyamatra várni, különben holtpont alakulna ki.
        case "${PPID:-}" in
            ''|0|0[0-9]*|*[!0-9]*)
                ;;
            *)
                if [ "$wp_pid" -eq "$PPID" ]; then
                    break
                fi
                ;;
        esac

        if ! kill -0 "$wp_pid" 2>/dev/null; then
            log_warning "[$wp_family] Stale pingmon lock (PID=$wp_pid); process is no longer running"
            break
        fi

        if [ "$MAX_WAIT_SECONDS" -gt 0 ] && [ "$wp_waited" -ge "$MAX_WAIT_SECONDS" ]; then
            log_error "[$wp_family] Timed out after ${wp_waited}s waiting for pingmon (PID=$wp_pid) to finish"
            return 1
        fi

        if [ "$wp_logged_wait" -eq 0 ]; then
            log_warning "[$wp_family] Waiting for running pingmon process (PID=$wp_pid) to finish"
            wp_logged_wait=1
        fi

        sleep "$WAIT_SECONDS"
        wp_waited=$((wp_waited + WAIT_SECONDS))
    done

    return 0
}

run_parallel_queries() {
    rq_family=$1
    rq_query_list_file=$2
    rq_work_dir=$3
    rq_job_count=0

    while IFS='|' read -r rq_rec_type rq_h_idx rq_h_name; do
        [ "$rq_rec_type" = "QUERY" ] || continue
        if [ "$rq_family" = "ipv6" ]; then
            nslookup -type=AAAA "$rq_h_name" >"$rq_work_dir/raw.$rq_h_idx" 2>&1 &
        else
            nslookup -type=A "$rq_h_name" >"$rq_work_dir/raw.$rq_h_idx" 2>&1 &
        fi
        rq_job_count=$((rq_job_count + 1))
        if [ "$rq_job_count" -ge "$MAX_PARALLEL" ]; then
            wait
            rq_job_count=0
        fi
    done < "$rq_query_list_file"
    [ "$rq_job_count" -gt 0 ] && wait
}

parse_nslookup_batch() {
    pn_family=$1
    pn_query_list_file=$2
    pn_work_dir=$3
    pn_emit_retry=$4
    pn_retry_limit=$5

    awk -F'|' -v family="$pn_family" -v tmp_dir="$pn_work_dir" -v emit_retry="$pn_emit_retry" -v retry_limit="$pn_retry_limit" "$AWK_IP_HELPERS"'
        function parse_one(h_idx,    raw_file, out_file, line, answer, ip_norm, seen, found) {
            raw_file = tmp_dir "/raw." h_idx
            out_file = tmp_dir "/parsed." h_idx
            answer = 0
            found = 0
            split("", seen)

            while ((getline line < raw_file) > 0) {
                if (line ~ /^Name:[[:space:]]*/) {
                    answer = 1
                    continue
                }
                if (answer && line ~ /^Address([[:space:]][0-9]+)?:[[:space:]]*/) {
                    sub(/^Address([[:space:]][0-9]+)?:[[:space:]]*/, "", line)
                    sub(/[[:space:]]+$/, "", line)
                    if (valid_addr(line, 0)) {
                        ip_norm = norm_addr(line)
                        if (!seen[ip_norm]++) {
                            print ip_norm > out_file
                            found = 1
                        }
                    }
                }
            }
            close(raw_file)
            if (found) {
                close(out_file)
            }
            return found
        }

        $1 == "QUERY" {
            if (!parse_one($2) && emit_retry == "1" && retry_limit > 0) {
                retry_limit--
                printf "QUERY|%s|%s\n", $2, $3
            }
        }
    ' "$pn_query_list_file"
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

# Párhuzamos DNS-próba közös 2 másodperces időablakkal; külső timeout nélkül.
# Minden elindított nslookup folyamatot leállít és megvár, mielőtt visszatér.
dns_probe() (
    probe_family=$1
    if [ "$probe_family" = "ipv6" ]; then
        probe_type=AAAA
        expected_ip=$DNS_PROBE_EXPECTED_IPV6
        primary_server=$DNS_SERVER_IPV6_PRIMARY
        secondary_server=$DNS_SERVER_IPV6_SECONDARY
    else
        probe_type=A
        expected_ip=$DNS_PROBE_EXPECTED_IPV4
        primary_server=$DNS_SERVER_IPV4_PRIMARY
        secondary_server=$DNS_SERVER_IPV4_SECONDARY
    fi
    probe_dir="$TMP_DIR/probe_$probe_family"
    mkdir -p "$probe_dir" || return 1
    [ -n "$DNS_PROBE_HOST" ] && [ -n "$expected_ip" ] || return 1
    [ -n "$primary_server" ] || [ -n "$secondary_server" ] || return 1
    probe_pid1=""
    probe_pid2=""
    if [ -n "$primary_server" ]; then
        nslookup -type="$probe_type" "$DNS_PROBE_HOST" "$primary_server" \
            >"$probe_dir/primary" 2>&1 &
        probe_pid1=$!
    else
        : > "$probe_dir/primary"
    fi
    if [ -n "$secondary_server" ]; then
        nslookup -type="$probe_type" "$DNS_PROBE_HOST" "$secondary_server" \
            >"$probe_dir/secondary" 2>&1 &
        probe_pid2=$!
    else
        : > "$probe_dir/secondary"
    fi
    trap 'for p in $probe_pid1 $probe_pid2; do kill -KILL "$p" 2>/dev/null || true; done; for p in $probe_pid1 $probe_pid2; do wait "$p" 2>/dev/null || true; done; exit 1' HUP INT TERM
    sleep 2
    for p in $probe_pid1 $probe_pid2; do
        kill -KILL "$p" 2>/dev/null || true
    done
    for p in $probe_pid1 $probe_pid2; do
        wait "$p" 2>/dev/null || true
    done
    trap - HUP INT TERM
    awk -v expected="$expected_ip" '
        FNR == 1 { answer=0 }
        /^Name:[[:space:]]*/ { answer=1; next }
        answer && /^Address([[:space:]][0-9]+)?:[[:space:]]*/ {
            sub(/^Address([[:space:]][0-9]+)?:[[:space:]]*/, "", $0)
            sub(/[[:space:]]+$/, "", $0)
            if (tolower($0) == tolower(expected)) found=1
        }
        END { exit found ? 0 : 1 }
    ' "$probe_dir/primary" "$probe_dir/secondary"
)

resolve_family() {
    rf_family=$1

    if [ "$rf_family" = "ipv6" ]; then
        rf_targets_file="$TARGETS_FILE_IPV6"
        rf_resolved_map="$RESOLVED_MAP_IPV6"
        rf_cache_file="$CACHE_FILE_IPV6"
        rf_pingmon_pid_file="$PINGMON_PID_FILE_IPV6"
        rf_wan_iface="$WAN6_INTERFACE"
    else
        rf_targets_file="$TARGETS_FILE_IPV4"
        rf_resolved_map="$RESOLVED_MAP_IPV4"
        rf_cache_file="$CACHE_FILE_IPV4"
        rf_pingmon_pid_file="$PINGMON_PID_FILE_IPV4"
        rf_wan_iface="$WAN_INTERFACE"
    fi

    if ! is_iface_active "$rf_wan_iface" "$rf_family"; then
        log_warning "[$rf_family] WAN not ready; skipping resolver"
        return 0
    fi
    # DNS-próba csak hiányzó vagy üres map esetén fut.
    if [ ! -s "$rf_resolved_map" ]; then
        if ! dns_probe "$rf_family"; then
            log_warning "[$rf_family] ISP DNS probe failed; leaving map unchanged"
            return 0
        fi
    fi

    rf_work_dir="$TMP_DIR/$rf_family"
    rf_tmp_map="${rf_resolved_map}.tmp.$$"
    rf_tmp_cache="${rf_cache_file}.tmp.$$"

    CURRENT_TMP_MAP="$rf_tmp_map"
    CURRENT_TMP_CACHE="$rf_tmp_cache"

    rf_resolved_count=0
    rf_cached_count=0
    rf_fallback_count=0
    rf_failed_count=0
    rf_static_count=0
    rf_changed="no"

    if [ -s "$rf_resolved_map" ]; then
        if ! wait_for_pingmon "$rf_pingmon_pid_file" "$rf_family"; then
            clear_family_tmp
            return 1
        fi
    fi

    if [ ! -r "$rf_targets_file" ]; then
        log_error "[$rf_family] Targets file is missing or unreadable: $rf_targets_file"
        clear_family_tmp
        return 1
    fi

    if ! mkdir -p "$rf_work_dir"; then
        log_error "[$rf_family] Could not create temporary directory: $rf_work_dir"
        clear_family_tmp
        return 1
    fi

    if ! : > "$rf_tmp_map"; then
        log_error "[$rf_family] Could not create temporary map file: $rf_tmp_map"
        clear_family_tmp
        return 1
    fi

    if [ "$CACHE_TTL" -gt 0 ]; then
        : > "$rf_tmp_cache" || log_warning "[$rf_family] Could not initialize temporary cache file: $rf_tmp_cache"
    fi

    rf_now_epoch=$(date +%s)

    # 1. Konfiguráció validálása, duplikációk szűrése és élő cache-bejegyzések leválogatása
    rf_plan_file="$rf_work_dir/plan.tsv"
    awk -F'|' -v family="$rf_family" -v cache_file="$rf_cache_file" -v cache_ttl="$CACHE_TTL" -v now="$rf_now_epoch" "$AWK_IP_HELPERS"'
        BEGIN {
            if (cache_ttl > 0) {
                while ((getline line < cache_file) > 0) {
                    n = split(line, f, "|")
                    if (n >= 5 && valid_addr(f[4], 0) && f[5] ~ /^[0-9]+$/) {
                        if ((now - f[5]) >= 0 && (now - f[5]) < cache_ttl) {
                            cache_ip[f[1], f[2], f[3]] = norm_addr(f[4])
                            cache_ts[f[1], f[2], f[3]] = f[5]
                        }
                    }
                }
                close(cache_file)
            }
        }

        {
            grp = $1; id = $2; host = $3; label = $4
            trimmed_grp = grp
            sub(/^[ \t]+/, "", trimmed_grp)

            if (trimmed_grp == "" && id == "" && host == "" && label == "") next
            if (trimmed_grp ~ /^#/) next

            if (grp ~ /[ \t]/ || id ~ /[ \t]/ || host ~ /[ \t]/) {
                printf "WARN_LINE|Whitespace is not allowed in group, id or host: %s:%s:%s\n", grp, id, host
                next
            }

            if (NF < 4 || grp == "" || id == "" || host == "" || label == "") {
                printf "WARN_LINE|Invalid target line; missing group, id, host or label: %s:%s:%s:%s\n", grp, id, host, label
                next
            }

            key = grp ":" id
            if (++key_count[key] > 1 && !dup_seen[key]++) {
                dups = (dups == "") ? key : dups ", " key
            }

            target_idx++
            if (valid_addr(host, 1)) {
                printf "TARGET|%d|%s|%s|%s|static|0|%s|%s\n", target_idx, grp, id, host, host, now
            } else if ((grp SUBSEP id SUBSEP host) in cache_ip) {
                printf "TARGET|%d|%s|%s|%s|cached|0|%s|%s\n", target_idx, grp, id, host, cache_ip[grp, id, host], cache_ts[grp, id, host]
            } else {
                if (!(host in host_to_idx)) {
                    host_idx++
                    host_to_idx[host] = host_idx
                    printf "QUERY|%d|%s\n", host_idx, host
                }
                printf "TARGET|%d|%s|%s|%s|query|%d||%s\n", target_idx, grp, id, host, host_to_idx[host], now
            }
        }

        END {
            if (dups != "") {
                printf "ERR_DUP|%s\n", dups
            }
        }
    ' "$rf_targets_file" > "$rf_plan_file"

    rf_has_dup=0
    while IFS='|' read -r rf_rec_type rf_f1 rf_f2; do
        case "$rf_rec_type" in
            ERR_DUP)
                log_error "[$rf_family] Duplicate group|id entries in $rf_targets_file: $rf_f1"
                rf_has_dup=1
                ;;
            WARN_LINE)
                log_warning "[$rf_family] $rf_f1"
                rf_failed_count=$((rf_failed_count + 1))
                ;;
        esac
    done < "$rf_plan_file"

    if [ "$rf_has_dup" -ne 0 ]; then
        clear_family_tmp
        return 1
    fi

    # 2. Első párhuzamos lekérdezési kör és egyszeri feldolgozás
    run_parallel_queries "$rf_family" "$rf_plan_file" "$rf_work_dir"

    rf_retry_file="$rf_work_dir/retry.tsv"
    parse_nslookup_batch "$rf_family" "$rf_plan_file" "$rf_work_dir" "1" "$MAX_RETRY_HOSTS" > "$rf_retry_file"

    # 3. Újrapróba kör legfeljebb MAX_RETRY_HOSTS sikertelen hostra, és csak azok újra-feldolgozása
    if [ -s "$rf_retry_file" ]; then
        sleep "$DNS_RETRY_DELAY"
        run_parallel_queries "$rf_family" "$rf_retry_file" "$rf_work_dir"
        parse_nslookup_batch "$rf_family" "$rf_retry_file" "$rf_work_dir" "0" "0" >/dev/null
    fi

    # 4. Eredmények összeállítása és csak az aktív targetek mentése a mapbe és a cache-be
    rf_events_file="$rf_work_dir/events.tsv"
    awk -F'|' -v family="$rf_family" -v old_map="$rf_resolved_map" -v tmp_dir="$rf_work_dir" -v out_map="$rf_tmp_map" -v out_cache="$rf_tmp_cache" -v write_cache="$CACHE_TTL" "$AWK_IP_HELPERS"'
        function read_parsed(h_idx,    p_file, line, ips) {
            p_file = tmp_dir "/parsed." h_idx
            ips = ""
            while ((getline line < p_file) > 0) {
                if (line != "") {
                    ips = (ips == "") ? line : ips "\n" line
                }
            }
            close(p_file)
            return ips
        }

        function read_sample(h_idx,    r_file, line, raw_concat) {
            r_file = tmp_dir "/raw." h_idx
            raw_concat = ""
            while ((getline line < r_file) > 0) {
                if (line ~ /[^[:space:]]/) {
                    raw_concat = (raw_concat == "") ? line : raw_concat " ; " line
                    if (length(raw_concat) >= 240) {
                        break
                    }
                }
            }
            close(r_file)
            return substr(raw_concat, 1, 240)
        }

        BEGIN {
            while ((getline line < old_map) > 0) {
                n = split(line, f, "|")
                if (n >= 3) {
                    old_ip[f[1], f[2]] = f[3]
                }
            }
            close(old_map)
        }

        $1 == "QUERY" {
            host_ips[$2] = read_parsed($2)
        }

        $1 == "TARGET" {
            grp = $3; id = $4; host = $5; mode = $6; h_idx = $7; preset_ip = $8; entry_ts = $9
            prev = old_ip[grp, id]
            prev_norm = norm_addr(prev)
            all_ips = ""
            chosen = ""
            cacheable = 0

            if (mode == "static") {
                chosen = preset_ip
                static_cnt++
            } else if (mode == "cached") {
                chosen = preset_ip
                cached_cnt++
                cacheable = 1
            } else {
                all_ips = host_ips[h_idx]
                if (all_ips == "" && !sample_logged) {
                    sample_logged = 1
                    sample_out = read_sample(h_idx)
                    if (sample_out == "") sample_out = "<empty output>"
                    printf "SAMPLE|%s|%s\n", host, sample_out
                }

                if (prev_norm != "" && all_ips != "") {
                    if (index("\n" all_ips "\n", "\n" prev_norm "\n") > 0) {
                        chosen = prev_norm
                    } else {
                        nl = index(all_ips, "\n")
                        chosen = (nl > 0) ? substr(all_ips, 1, nl - 1) : all_ips
                    }
                    resolved_cnt++
                    cacheable = 1
                } else if (all_ips != "") {
                    nl = index(all_ips, "\n")
                    chosen = (nl > 0) ? substr(all_ips, 1, nl - 1) : all_ips
                    resolved_cnt++
                    cacheable = 1
                } else if (prev != "" && valid_addr(prev, 1)) {
                    chosen = prev
                    fallback_cnt++
                    printf "FALLBACK|%s|%s|%s|%s\n", grp, id, host, prev
                } else {
                    failed_cnt++
                    printf "FAIL|%s|%s|%s\n", grp, id, host
                }
            }

            if (chosen != "") {
                printf "%s|%s|%s\n", grp, id, chosen >> out_map
                if (write_cache > 0 && cacheable) {
                    printf "%s|%s|%s|%s|%s\n", grp, id, host, chosen, entry_ts >> out_cache
                }
            }
        }

        END {
            close(out_map)
            if (write_cache > 0) close(out_cache)
            printf "STATS|%d|%d|%d|%d|%d\n", resolved_cnt + 0, cached_cnt + 0, fallback_cnt + 0, failed_cnt + 0, static_cnt + 0
        }
    ' "$rf_plan_file" > "$rf_events_file"

    while IFS='|' read -r rf_ev_type rf_a1 rf_a2 rf_a3 rf_a4 rf_a5; do
        case "$rf_ev_type" in
            SAMPLE)
                log_warning "[$rf_family] Sample nslookup output on failure ($rf_a1): $rf_a2"
                ;;
            FALLBACK)
                log_warning "[$rf_family] DNS lookup failed; keeping previous IP: $rf_a1:$rf_a2:$rf_a3 -> $rf_a4"
                ;;
            FAIL)
                log_error "[$rf_family] Could not resolve target and no valid fallback exists: $rf_a1:$rf_a2:$rf_a3"
                ;;
            STATS)
                rf_resolved_count=$rf_a1
                rf_cached_count=$rf_a2
                rf_fallback_count=$rf_a3
                rf_failed_count=$((rf_failed_count + rf_a4))
                rf_static_count=$rf_a5
                ;;
        esac
    done < "$rf_events_file"

    if [ ! -s "$rf_tmp_map" ]; then
        log_error "[$rf_family] Resolver produced an empty map; keeping the previous map"
        clear_family_tmp
        return 1
    fi

    if [ ! -f "$rf_resolved_map" ] || ! cmp -s "$rf_tmp_map" "$rf_resolved_map"; then
        # Ha a map ténylegesen változott és közben elindult egy mérési ciklus,
        # megvárjuk a végét, hogy ne cseréljük le a map fájlt aktív mérés alatt.
        if [ -s "$rf_resolved_map" ]; then
            if ! wait_for_pingmon "$rf_pingmon_pid_file" "$rf_family"; then
                clear_family_tmp
                return 1
            fi
        fi
        if ! mv "$rf_tmp_map" "$rf_resolved_map"; then
            log_error "[$rf_family] Could not update resolved map: $rf_resolved_map"
            clear_family_tmp
            return 1
        fi
        rf_changed="yes"
    else
        rm -f "$rf_tmp_map"
    fi
    CURRENT_TMP_MAP=""
    if [ "$CACHE_TTL" -gt 0 ] && [ -f "$rf_tmp_cache" ]; then
        if ! mv "$rf_tmp_cache" "$rf_cache_file" 2>/dev/null; then
            log_warning "[$rf_family] Could not update cache file: $rf_cache_file"
            rm -f "$rf_tmp_cache"
        fi
    fi
    CURRENT_TMP_CACHE=""

    if [ "$rf_fallback_count" -gt 0 ] || [ "$rf_failed_count" -gt 0 ]; then
        log_warning "[$rf_family] Resolver finished with issues: resolved=$rf_resolved_count cached=$rf_cached_count fallback=$rf_fallback_count failed=$rf_failed_count static=$rf_static_count changed=$rf_changed"
    fi

    return 0
}

acquire_lock || exit 1
# A resolver lock megszerzése után a restart lock már biztonságosan
# vizsgálható: a restart a resolver PID megszűnésére vár.
if is_restart_lock_active; then
    exit 0
fi

if ! mkdir -p "$TMP_DIR"; then
    log_error "Could not create temporary directory: $TMP_DIR"
    exit 1
fi

for family in $FAMILIES_TO_RUN; do
    if ! resolve_family "$family"; then
        OVERALL_RC=1
    fi
done

exit "$OVERALL_RC"