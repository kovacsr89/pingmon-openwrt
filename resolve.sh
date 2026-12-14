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

TMP_DIR="${TMPDIR:-/tmp}/pingmon_resolve.$$"
CURRENT_TMP_MAP=""
CURRENT_TMP_CACHE=""

LOCK_OWNED=0
RECOVERY_LOCK_OWNED=0
OVERALL_RC=0

log_error() {
    logger -p user.err -t "$LOG_TAG" -- "$*"
}

log_warning() {
    logger -p user.warn -t "$LOG_TAG" -- "$*"
}

cleanup() {
    [ -n "$CURRENT_TMP_MAP" ] && rm -f "$CURRENT_TMP_MAP"
    [ -n "$CURRENT_TMP_CACHE" ] && rm -f "$CURRENT_TMP_CACHE"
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

if ! command -v logger >/dev/null 2>&1; then
    printf '%s\n' "Required command not found: logger" >&2
    exit 1
fi

for command_name in awk cmp date mkdir mv nslookup rm sleep; do
    require_command "$command_name"
done

for num_var_name in CACHE_TTL MAX_RETRY_HOSTS DNS_RETRY_DELAY MAX_WAIT_SECONDS; do
    eval "num_var_val=\$$num_var_name"
    case "$num_var_val" in
        ''|*[!0-9]*)
            log_error "$num_var_name must be a non-negative integer"
            exit 1
            ;;
    esac
done

for pos_var_name in MAX_PARALLEL WAIT_SECONDS; do
    eval "pos_var_val=\$$pos_var_name"
    case "$pos_var_val" in
        ''|0|*[!0-9]*)
            log_error "$pos_var_name must be a positive integer"
            exit 1
            ;;
    esac
done

FAMILIES_TO_RUN=""
if [ "$#" -eq 0 ]; then
    FAMILIES_TO_RUN="ipv4 ipv6"
else
    for arg in "$@"; do
        case "$arg" in
            ipv4|ipv6)
                FAMILIES_TO_RUN="$FAMILIES_TO_RUN $arg"
                ;;
            all)
                FAMILIES_TO_RUN="$FAMILIES_TO_RUN ipv4 ipv6"
                ;;
            *)
                log_error "Invalid address family argument: $arg (expected: ipv4, ipv6, all)"
                exit 1
                ;;
        esac
    done
fi

acquire_lock() {
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        LOCK_OWNED=1
        printf '%s\n' "$$" > "$LOCK_DIR/pid"
        return 0
    fi

    old_pid=""
    [ -r "$LOCK_DIR/pid" ] && read -r old_pid < "$LOCK_DIR/pid" 2>/dev/null
    case "$old_pid" in
        ''|0|*[!0-9]*)
            ;;
        *)
            if kill -0 "$old_pid" 2>/dev/null; then
                log_warning "Another resolver instance is already running (PID=$old_pid); waiting for it to finish"
                waited=0
                while kill -0 "$old_pid" 2>/dev/null; do
                    if [ "$MAX_WAIT_SECONDS" -gt 0 ] && [ "$waited" -ge "$MAX_WAIT_SECONDS" ]; then
                        log_error "Timed out after ${waited}s waiting for running resolver (PID=$old_pid)"
                        exit 1
                    fi
                    sleep "$WAIT_SECONDS"
                    waited=$((waited + WAIT_SECONDS))
                done
                exit 0
            fi
            ;;
    esac

    # Kizarolag mkdir alapjan szerezheto meg a helyreallitasi lock.
    # Beragadt .recover eseten nem veszunk at lockot automatikusan.
    if ! mkdir "${LOCK_DIR}.recover" 2>/dev/null; then
        log_warning "Resolver recovery lock exists; skipping (manual inspection may be needed): ${LOCK_DIR}.recover"
        exit 0
    fi
    RECOVERY_LOCK_OWNED=1

    # A recovery lock birtokaban ujraellenorizzuk a resolver PID-jet.
    old_pid=""
    [ -r "$LOCK_DIR/pid" ] && read -r old_pid < "$LOCK_DIR/pid" 2>/dev/null
    case "$old_pid" in
        ''|0|*[!0-9]*) ;;
        *) if kill -0 "$old_pid" 2>/dev/null; then
               exit 0
           fi ;;
    esac

    log_warning "Removing stale resolver lock (PID=${old_pid:-unknown})"
    rm -rf "$LOCK_DIR"
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        LOCK_OWNED=1
        if ! printf '%s\n' "$$" > "$LOCK_DIR/pid"; then
            log_error "Could not write resolver lock PID file: $LOCK_DIR/pid"
            exit 1
        fi
        rmdir "${LOCK_DIR}.recover" 2>/dev/null || true
        RECOVERY_LOCK_OWNED=0
        return 0
    fi
    log_error "Could not acquire resolver lock: $LOCK_DIR"
    exit 1
}

wait_for_pingmon() {
    pid_file=$1
    family=$2
    waited=0
    logged_wait=0

    while [ -f "$pid_file" ]; do
        pid=""
        read -r pid < "$pid_file" 2>/dev/null

        case "$pid" in
            ''|0|*[!0-9]*)
                log_warning "[$family] Invalid pingmon PID file; aborting wait: $pid_file"
                break
                ;;
        esac

        # Ha maga a mérőszkript indította ezt a resolvert (pl. reboot után),
        # nem szabad a szülőfolyamatra várni, különben holtpont alakulna ki.
        case "${PPID:-}" in
            ''|0|*[!0-9]*)
                ;;
            *)
                if [ "$pid" -eq "$PPID" ]; then
                    break
                fi
                ;;
        esac

        if ! kill -0 "$pid" 2>/dev/null; then
            log_warning "[$family] Stale pingmon lock (PID=$pid); process is no longer running"
            break
        fi

        if [ "$MAX_WAIT_SECONDS" -gt 0 ] && [ "$waited" -ge "$MAX_WAIT_SECONDS" ]; then
            log_error "[$family] Timed out after ${waited}s waiting for pingmon (PID=$pid) to finish"
            return 1
        fi

        if [ "$logged_wait" -eq 0 ]; then
            log_warning "[$family] Waiting for running pingmon process (PID=$pid) to finish"
            logged_wait=1
        fi

        sleep "$WAIT_SECONDS"
        waited=$((waited + WAIT_SECONDS))
    done

    return 0
}

run_parallel_queries() {
    family=$1
    query_list_file=$2
    work_dir=$3
    job_count=0

    while IFS='|' read -r rec_type h_idx h_name; do
        [ "$rec_type" = "QUERY" ] || continue
        if [ "$family" = "ipv6" ]; then
            nslookup -type=AAAA "$h_name" >"$work_dir/raw.$h_idx" 2>&1 &
        else
            nslookup "$h_name" >"$work_dir/raw.$h_idx" 2>&1 &
        fi
        job_count=$((job_count + 1))
        if [ "$job_count" -ge "$MAX_PARALLEL" ]; then
            wait
            job_count=0
        fi
    done < "$query_list_file"
    [ "$job_count" -gt 0 ] && wait
}

parse_nslookup_batch() {
    family=$1
    query_list_file=$2
    work_dir=$3
    emit_retry=$4
    retry_limit=$5

    awk -F'|' -v family="$family" -v tmp_dir="$work_dir" -v emit_retry="$emit_retry" -v retry_limit="$retry_limit" '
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
                if (left ~ /^:/ || left ~ /:$/ || right ~ /^:/ || right ~ /:$/) return 0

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

        function is_ipv6(str,    i, last_colon, v6_prefix, v4_part) {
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
                if (v6_prefix == ":") return is_ipv6_pure("::0:0")
                if (v6_prefix ~ /:$/) return is_ipv6_pure(v6_prefix ":0:0")
                return is_ipv6_pure(v6_prefix ":0:0")
            }
            return is_ipv6_pure(str)
        }

        function valid_addr(str) {
            return (family == "ipv6") ? is_ipv6(str) : is_ipv4(str)
        }

        function norm_addr(str) {
            return (family == "ipv6") ? tolower(str) : str
        }

        function parse_one(h_idx,    raw_file, out_file, sample_file, line, answer, ip_norm, seen, found, raw_concat) {
            raw_file = tmp_dir "/raw." h_idx
            out_file = tmp_dir "/parsed." h_idx
            sample_file = tmp_dir "/sample." h_idx
            answer = 0
            found = 0
            raw_concat = ""
            split("", seen)

            printf "" > out_file
            while ((getline line < raw_file) > 0) {
                if (line ~ /[^[:space:]]/) {
                    raw_concat = (raw_concat == "") ? line : raw_concat " | " line
                }
                if (line ~ /^Name:[[:space:]]*/) {
                    answer = 1
                    continue
                }
                if (answer && line ~ /^Address([[:space:]][0-9]+)?:[[:space:]]*/) {
                    sub(/^Address([[:space:]][0-9]+)?:[[:space:]]*/, "", line)
                    sub(/[[:space:]]+$/, "", line)
                    if (valid_addr(line)) {
                        ip_norm = norm_addr(line)
                        if (!seen[ip_norm]++) {
                            print ip_norm >> out_file
                            found = 1
                        }
                    }
                }
            }
            close(raw_file)
            close(out_file)

            if (!found) {
                printf "%s\n", substr(raw_concat, 1, 240) > sample_file
                close(sample_file)
            }
            return found
        }

        $1 == "QUERY" {
            if (!parse_one($2) && emit_retry == "1" && retry_limit > 0) {
                retry_limit--
                printf "QUERY|%s|%s\n", $2, $3
            }
        }
    ' "$query_list_file"
}

resolve_family() {
    family=$1

    if [ "$family" = "ipv6" ]; then
        targets_file="$TARGETS_FILE_IPV6"
        resolved_map="$RESOLVED_MAP_IPV6"
        cache_file="$CACHE_FILE_IPV6"
        pingmon_pid_file="$PINGMON_PID_FILE_IPV6"
    else
        targets_file="$TARGETS_FILE_IPV4"
        resolved_map="$RESOLVED_MAP_IPV4"
        cache_file="$CACHE_FILE_IPV4"
        pingmon_pid_file="$PINGMON_PID_FILE_IPV4"
    fi

    work_dir="$TMP_DIR/$family"
    tmp_map="${resolved_map}.tmp.$$"
    tmp_cache="${cache_file}.tmp.$$"

    CURRENT_TMP_MAP="$tmp_map"
    CURRENT_TMP_CACHE="$tmp_cache"

    resolved_count=0
    cached_count=0
    fallback_count=0
    failed_count=0
    static_count=0
    changed="no"

    if [ -s "$resolved_map" ]; then
        if ! wait_for_pingmon "$pingmon_pid_file" "$family"; then
            rm -f "$tmp_map" "$tmp_cache"
            CURRENT_TMP_MAP=""
            CURRENT_TMP_CACHE=""
            return 1
        fi
    fi

    if [ ! -r "$targets_file" ]; then
        log_error "[$family] Targets file is missing or unreadable: $targets_file"
        rm -f "$tmp_map" "$tmp_cache"
        CURRENT_TMP_MAP=""
        CURRENT_TMP_CACHE=""
        return 1
    fi

    if ! mkdir -p "$work_dir"; then
        log_error "[$family] Could not create temporary directory: $work_dir"
        rm -f "$tmp_map" "$tmp_cache"
        CURRENT_TMP_MAP=""
        CURRENT_TMP_CACHE=""
        return 1
    fi

    if ! : > "$tmp_map"; then
        log_error "[$family] Could not create temporary map file: $tmp_map"
        rm -f "$tmp_map" "$tmp_cache"
        CURRENT_TMP_MAP=""
        CURRENT_TMP_CACHE=""
        return 1
    fi

    if [ "$CACHE_TTL" -gt 0 ]; then
        : > "$tmp_cache" || log_warning "[$family] Could not initialize temporary cache file: $tmp_cache"
    fi

    now_epoch=$(date +%s)

    # 1. Konfiguráció validálása, duplikációk szűrése és élő cache-bejegyzések leválogatása
    plan_file="$work_dir/plan.tsv"
    awk -F'|' -v family="$family" -v cache_file="$cache_file" -v cache_ttl="$CACHE_TTL" -v now="$now_epoch" '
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
                if (left ~ /^:/ || left ~ /:$/ || right ~ /^:/ || right ~ /:$/) return 0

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
                if (v6_prefix == ":") return is_ipv6_pure("::0:0")
                if (v6_prefix ~ /:$/) return is_ipv6_pure(v6_prefix "0:0")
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
    ' "$targets_file" > "$plan_file"

    has_dup=0
    while IFS='|' read -r rec_type f1 f2; do
        case "$rec_type" in
            ERR_DUP)
                log_error "[$family] Duplicate group|id entries in $targets_file: $f1"
                has_dup=1
                ;;
            WARN_LINE)
                log_warning "[$family] $f1"
                failed_count=$((failed_count + 1))
                ;;
        esac
    done < "$plan_file"

    if [ "$has_dup" -ne 0 ]; then
        rm -f "$tmp_map" "$tmp_cache"
        CURRENT_TMP_MAP=""
        CURRENT_TMP_CACHE=""
        return 1
    fi

    # 2. Első párhuzamos lekérdezési kör + egyszeri parse
    run_parallel_queries "$family" "$plan_file" "$work_dir"

    retry_file="$work_dir/retry.tsv"
    parse_nslookup_batch "$family" "$plan_file" "$work_dir" "1" "$MAX_RETRY_HOSTS" > "$retry_file"

    # 3. Retry kör legfeljebb MAX_RETRY_HOSTS sikertelen hostra, és csak azok újra-parse-olása
    if [ -s "$retry_file" ]; then
        sleep "$DNS_RETRY_DELAY"
        run_parallel_queries "$family" "$retry_file" "$work_dir"
        parse_nslookup_batch "$family" "$retry_file" "$work_dir" "0" "0" >/dev/null
    fi

    # 4. Eredmények összeállítása és csak az aktív targetek mentése a mapbe és a cache-be
    events_file="$work_dir/events.tsv"
    awk -F'|' -v family="$family" -v old_map="$resolved_map" -v tmp_dir="$work_dir" -v out_map="$tmp_map" -v out_cache="$tmp_cache" -v write_cache="$CACHE_TTL" '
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
                if (left ~ /^:/ || left ~ /:$/ || right ~ /^:/ || right ~ /:$/) return 0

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
                if (v6_prefix == ":") return is_ipv6_pure("::0:0")
                if (v6_prefix ~ /:$/) return is_ipv6_pure(v6_prefix "0:0")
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

        function read_sample(h_idx,    s_file, line) {
            s_file = tmp_dir "/sample." h_idx
            line = ""
            getline line < s_file
            close(s_file)
            return line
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
    ' "$plan_file" > "$events_file"

    while IFS='|' read -r ev_type a1 a2 a3 a4 a5; do
        case "$ev_type" in
            SAMPLE)
                log_warning "[$family] Sample nslookup output on failure ($a1): $a2"
                ;;
            FALLBACK)
                log_warning "[$family] DNS lookup failed; keeping previous IP: $a1:$a2:$a3 -> $a4"
                ;;
            FAIL)
                log_error "[$family] Could not resolve target and no valid fallback exists: $a1:$a2:$a3"
                ;;
            STATS)
                resolved_count=$a1
                cached_count=$a2
                fallback_count=$a3
                failed_count=$((failed_count + a4))
                static_count=$a5
                ;;
        esac
    done < "$events_file"

    if [ ! -s "$tmp_map" ]; then
        log_error "[$family] Resolver produced an empty map; keeping the previous map"
        rm -f "$tmp_map" "$tmp_cache"
        CURRENT_TMP_MAP=""
        CURRENT_TMP_CACHE=""
        return 1
    fi

    if [ "$CACHE_TTL" -gt 0 ] && [ -f "$tmp_cache" ]; then
        mv "$tmp_cache" "$cache_file" 2>/dev/null || log_warning "[$family] Could not update cache file: $cache_file"
    fi
    CURRENT_TMP_CACHE=""

    # Ha a DNS-lekérdezések közben elindult egy mérési ciklus, megvárjuk a végét,
    # hogy ne cseréljük le a map fájlt aktív mérés alatt.
    if [ -s "$resolved_map" ]; then
        if ! wait_for_pingmon "$pingmon_pid_file" "$family"; then
            rm -f "$tmp_map"
            CURRENT_TMP_MAP=""
            return 1
        fi
    fi

    if [ ! -f "$resolved_map" ] || ! cmp -s "$tmp_map" "$resolved_map"; then
        if ! mv "$tmp_map" "$resolved_map"; then
            log_error "[$family] Could not update resolved map: $resolved_map"
            rm -f "$tmp_map"
            CURRENT_TMP_MAP=""
            return 1
        fi
        changed="yes"
    else
        rm -f "$tmp_map"
    fi
    CURRENT_TMP_MAP=""

    if [ "$fallback_count" -gt 0 ] || [ "$failed_count" -gt 0 ]; then
        log_warning "[$family] Resolver finished with issues: resolved=$resolved_count cached=$cached_count fallback=$fallback_count failed=$failed_count static=$static_count changed=$changed"
    fi

    return 0
}

acquire_lock
# A resolver lock megszerzése után a restart lock már biztonságosan
# vizsgálható: a restart a resolver PID megszűnésére vár.
if [ -d "$PPPOE_RESTART_LOCK_DIR" ]; then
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