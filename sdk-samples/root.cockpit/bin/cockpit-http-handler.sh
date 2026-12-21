#!/bin/bash
# Root Cockpit Per-Request HTTP/1.1 Handler (:49520, v2.0.3, Pure dm-verity Stock Binaries)
# Full API parity with cockpit_daemon.c: RW File Manager, HTTP 206 Range streaming,
# Snippets persistence, and Persistent Multi-Tab Real /dev/pts/* PTY sessions via socat.
# Bash 3.2.57 compatible, AppArmor usr.bin.jq pure-pipe clean, zero unguarded `[ ] &&`.

set -uo pipefail
export LANG=C LC_ALL=C
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

COCKPIT_VER="2.0.3"
INSTALLED_JSON="/opt/games/usr/appstore/state/installed.json"
CTL_SCRIPT="/opt/games/usr/appstore/bin/appstore-ctl.sh"
SVC_RUN_DIR="/run/appstore/services/root.cockpit"
PTYS_DIR="$SVC_RUN_DIR/ptys"
PLUGIN_DATA_DIR="/opt/games/var/Plugin.root.cockpit"
SNIPPETS_PATH="$PLUGIN_DATA_DIR/snippets.json"
MAX_REQ_BYTES=1048576
MAX_READ_TEXT=262144
PTY_RING_SIZE=131072
MAX_PTYS=6

# Pure-pipe jq wrapper for Tesla OS AppArmor (`usr.bin.jq` pure-pipe confinement)
jq() {
    local args=() files=() filter_seen=0 has_null_in=0
    while [ $# -gt 0 ]; do
        if [ "$filter_seen" -eq 0 ]; then
            case "$1" in
                --arg|--argjson) args+=("$1" "${2:-}" "${3:-}"); shift 3 || break ;;
                --indent)        args+=("$1" "${2:-}"); shift 2 || break ;;
                --null-input)    has_null_in=1; args+=("$1"); shift ;;
                --) shift; if [ $# -gt 0 ]; then args+=("$1"); filter_seen=1; shift; fi; while [ $# -gt 0 ]; do files+=("$1"); shift; done; break ;;
                -?*) case "$1" in *n*) has_null_in=1 ;; esac; args+=("$1"); shift ;;
                *)   args+=("$1"); filter_seen=1; shift ;;
            esac
        else
            files+=("$1"); shift
        fi
    done
    local rc=0
    if [ "${#files[@]}" -gt 0 ]; then
        local f
        for f in "${files[@]}"; do
            if [ ! -r "$f" ]; then echo "jq: error: Could not open file $f" >&2; return 2; fi
        done
        if [ "${#files[@]}" -eq 1 ]; then
            if /bin/cat -- "${files[0]}" | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
        else
            if { for f in "${files[@]}"; do /bin/cat -- "$f"; printf '\n'; done; } | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
        fi
    elif [ "$has_null_in" -eq 1 ]; then
        if printf '' | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
    else
        if /bin/cat | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
    fi
    return "$rc"
}

REQ_FILE=""
OUT_FILE=""
cleanup() {
    if [ -n "$REQ_FILE" ]; then rm -f "$REQ_FILE" 2>/dev/null || true; fi
    if [ -n "$OUT_FILE" ]; then rm -f "$OUT_FILE" 2>/dev/null || true; fi
}
trap cleanup EXIT

send_http_file() {
    local code="$1" text="$2" ctype="$3" bfile="$4"
    local blen=0
    if [ -n "$bfile" ] && [ -f "$bfile" ]; then
        blen="$(wc -c < "$bfile" 2>/dev/null | tr -d ' \r\n')"
        if [ -z "$blen" ]; then blen=0; fi
    fi
    printf 'HTTP/1.1 %s %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, X-Bridge-Token, Range\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n' \
        "$code" "$text" "$ctype" "$blen"
    if [ "$blen" -gt 0 ]; then
        /bin/cat "$bfile"
    fi
}

send_json() {
    local code="$1" text="$2" payload="$3"
    if [ -z "$OUT_FILE" ]; then OUT_FILE="$(mktemp "$SVC_RUN_DIR/resp.XXXXXX")"; fi
    printf '%s' "$payload" > "$OUT_FILE"
    send_http_file "$code" "$text" "application/json; charset=utf-8" "$OUT_FILE"
}

send_err() {
    local code="$1" text="$2" msg="$3"
    local js
    js="$(jq -nc --arg m "$msg" '{ok:false, message:$m}' 2>/dev/null || echo '{"ok":false,"message":"error"}')"
    send_json "$code" "$text" "$js"
}

url_decode() {
    local s="${1//+/ }"
    printf '%b' "${s//%/\\x}"
}

get_qparam() {
    local full="$1" key="$2"
    local qs=""
    case "$full" in *\?*) qs="${full#*\?}" ;; *) return 1 ;; esac
    local oldifs="$IFS" seg
    IFS='&'
    for seg in $qs; do
        case "$seg" in
            "${key}="*)
                IFS="$oldifs"
                url_decode "${seg#${key}=}"
                return 0
                ;;
        esac
    done
    IFS="$oldifs"
    return 1
}

sanitize_abs_path() {
    local raw="$1"
    case "$raw" in /*) ;; *) return 1 ;; esac
    # Normalize slashes and dot segments cleanly without requiring target to exist
    printf '%s\n' "$raw" | LC_ALL=C /usr/bin/awk '{
        n = split($0, parts, "/");
        sp = 0;
        for (i = 1; i <= n; i++) {
            p = parts[i];
            if (p == "" || p == ".") continue;
            if (p == "..") { if (sp > 0) sp--; continue; }
            stack[++sp] = p;
        }
        if (sp == 0) { print "/"; exit }
        out = "";
        for (i = 1; i <= sp; i++) out = out "/" stack[i];
        print out;
    }'
}

is_protected_path() {
    case "$1" in
        /|/opt|/opt/games|/opt/games/usr|/opt/games/usr/appstore|/opt/games/var|/var|/var/log|/run|/run/appstore|/usr|/etc|/bin|/sbin|/lib|/lib64|/dev|/proc|/sys|/media|/tmp)
            return 0 ;;
        *) return 1 ;;
    esac
}

is_l3_readable_path() {
    case "$1" in
        /media|/media/*|/opt/games/usr|/opt/games/usr/*|/opt/games/var|/opt/games/var/*|/run/appstore|/run/appstore/*|/var/log|/var/log/*)
            return 0 ;;
        *) return 1 ;;
    esac
}

path_is_writable_fs() {
    local p="$1"
    local probe="$p"
    if [ ! -e "$probe" ]; then
        probe="$(dirname "$p")"
    fi
    [ -e "$probe" ] || return 1
    [ -w "$probe" ] || return 1
    # Check mount options for target mount point in /proc/mounts
    local mnt_opts
    mnt_opts="$(LC_ALL=C /usr/bin/awk -v target="$probe" '
        BEGIN { best_len = -1; best_opts = "ro"; }
        {
            mp = $2;
            if (mp == "/" || target == mp || index(target, mp "/") == 1) {
                if (length(mp) > best_len) { best_len = length(mp); best_opts = $4; }
            }
        }
        END { print best_opts; }
    ' /proc/mounts 2>/dev/null || echo "ro")"
    case ",${mnt_opts}," in
        *,ro,*) return 1 ;;
        *,rw,*) return 0 ;;
        *) return 1 ;;
    esac
}

classify_kind() {
    local name="$1" ftype="$2" mode_str="$3"
    if [ "$ftype" = "dir" ]; then echo "dir"; return; fi
    local lo
    lo="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"
    case "$lo" in
        *.tpkg.tar.gz) echo "tpkg" ;;
        *.mp4|*.webm|*.mkv) echo "video" ;;
        *.png|*.jpg|*.jpeg|*.svg|*.webp) echo "image" ;;
        *.mp3|*.wav|*.ogg) echo "audio" ;;
        *.json) echo "json" ;;
        *.sh|*.bash|*.py) echo "script" ;;
        *.log) echo "log" ;;
        *.tar.gz|*.tgz|*.zip|*.gz) echo "archive" ;;
        *.txt|*.md|*.conf|*.vars|*.cfg|*.ini|*.html|*.css|*.js|*.c|*.h|*.pub|*.sha256|config|fstab|run|current_version|product-release) echo "text" ;;
        *)
            case "$mode_str" in
                *x*) echo "binary" ;;
                *) echo "text" ;;
            esac
            ;;
    esac
}

mime_for_path() {
    local lo
    lo="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "$lo" in
        *.mp4) echo "video/mp4" ;;
        *.webm) echo "video/webm" ;;
        *.png) echo "image/png" ;;
        *.jpg|*.jpeg) echo "image/jpeg" ;;
        *.svg) echo "image/svg+xml" ;;
        *.webp) echo "image/webp" ;;
        *.mp3) echo "audio/mpeg" ;;
        *.wav) echo "audio/wav" ;;
        *) echo "application/octet-stream" ;;
    esac
}

# Parse HTTP/1.1 request line & headers
mkdir -p "$SVC_RUN_DIR" "$PTYS_DIR" "$PLUGIN_DATA_DIR"
IFS=$' \t\r\n' read -r method full_path proto || exit 0
if [ -z "${method:-}" ] || [ -z "${full_path:-}" ]; then
    send_err 400 "Bad Request" "malformed request"
    exit 0
fi

clen=0
hdr_tok=""
hdr_range=""
while IFS= read -r line; do
    line="${line%$'\r'}"
    if [ -z "$line" ]; then break; fi
    case "$line" in
        [Cc][Oo][Nn][Tt][Ee][Nn][Tt]-[Ll][Ee][Nn][Gg][Tt][Hh]:*)
            v="$(printf '%s' "${line#*:}" | tr -dc '0-9')"
            if [ -n "$v" ]; then clen="$v"; fi
            ;;
        [Xx]-[Bb][Rr][Ii][Dd][Gg][Ee]-[Tt][Oo][Kk][Ee][Nn]:*)
            hdr_tok="$(printf '%s' "${line#*:}" | sed 's/^[ \t]*//; s/[ \t]*$//')"
            ;;
        [Rr][Aa][Nn][Gg][Ee]:*)
            hdr_range="$(printf '%s' "${line#*:}" | sed 's/^[ \t]*//; s/[ \t]*$//')"
            ;;
    esac
done

if [ "$method" = "OPTIONS" ]; then
    printf 'HTTP/1.1 204 No Content\r\nContent-Type: text/plain\r\nContent-Length: 0\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, X-Bridge-Token, Range\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n'
    exit 0
fi

route="${full_path%%\?*}"

# Health endpoint (no auth required)
if [ "$method" = "GET" ] && [ "$route" = "/health" ]; then
    send_json 200 "OK" "{\"ok\":true,\"service\":\"cockpit-d\",\"version\":\"${COCKPIT_VER}\",\"backend\":\"verity-socat-bash\"}"
    exit 0
fi

# Read request body
if [ "$clen" -gt "$MAX_REQ_BYTES" ]; then
    send_err 413 "Payload Too Large" "body > 1MB"
    exit 0
fi
REQ_FILE="$(mktemp "$SVC_RUN_DIR/req.XXXXXX")"
chmod 600 "$REQ_FILE"
if [ "$clen" -gt 0 ]; then
    head -c "$clen" > "$REQ_FILE"
else
    printf '{}\n' > "$REQ_FILE"
fi

# Verify bridge_token from /opt/games/usr/appstore/state/installed.json
AUTH_TOKEN=""
AUTH_LEVEL="L4"
if [ -s "$INSTALLED_JSON" ]; then
    AUTH_TOKEN="$(jq -r '."root.cockpit".bridge_token // ""' "$INSTALLED_JSON" 2>/dev/null || true)"
    AUTH_LEVEL="$(jq -r '."root.cockpit".permission_level // "L4"' "$INSTALLED_JSON" 2>/dev/null || echo "L4")"
fi
if [ -z "$hdr_tok" ]; then
    hdr_tok="$(get_qparam "$full_path" "token" 2>/dev/null || true)"
fi
if [ -z "$AUTH_TOKEN" ] || [ "$hdr_tok" != "$AUTH_TOKEN" ]; then
    send_err 403 "Forbidden" "鉴权失败：无效的 bridge_token"
    exit 0
fi
IS_L4=0
if [ "$AUTH_LEVEL" = "L4" ]; then IS_L4=1; fi

# ---------- PTY Helpers (Real /dev/pts/* via stock socat) ----------
pty_get_shell_pid() {
    local pdir="$1"
    local spid="" shpid=""
    if [ -f "$pdir/socat.pid" ]; then spid="$(cat "$pdir/socat.pid" 2>/dev/null | tr -dc '0-9' || true)"; fi
    if [ -f "$pdir/shell.pid" ]; then shpid="$(cat "$pdir/shell.pid" 2>/dev/null | tr -dc '0-9' || true)"; fi
    if [ -n "$shpid" ] && kill -0 "$shpid" 2>/dev/null; then
        echo "$shpid"
        return 0
    fi
    if [ -n "$spid" ] && kill -0 "$spid" 2>/dev/null; then
        shpid="$(pgrep -P "$spid" 2>/dev/null | head -n 1 || true)"
        if [ -n "$shpid" ]; then
            echo "$shpid" > "$pdir/shell.pid"
            echo "$shpid"
            return 0
        fi
    fi
    return 1
}

pty_meta_json() {
    local pdir="$1"
    local id title created_at spid="" shpid="" alive="false" cwd="/opt/games/usr/appstore" busy="false" bcmd="" seq=0
    id="$(basename "$pdir")"
    title="$(cat "$pdir/title" 2>/dev/null || echo "会话 ${id} · bash")"
    if [ -f "$pdir/socat.pid" ]; then spid="$(cat "$pdir/socat.pid" 2>/dev/null | tr -dc '0-9' || true)"; fi
    if shpid="$(pty_get_shell_pid "$pdir")"; then
        alive="true"
        local rcwd
        rcwd="$(readlink "/proc/${shpid}/cwd" 2>/dev/null || true)"
        if [ -n "$rcwd" ]; then cwd="$rcwd"; fi
        # Inspect /proc/<shell_pid>/stat: strip comm (...), then field 3=pgrp, field 6=tpgid
        local stat_tail pgrp tpgid
        stat_tail="$(sed 's/^.*)[ ]*//' "/proc/${shpid}/stat" 2>/dev/null || true)"
        pgrp="$(printf '%s' "$stat_tail" | awk '{print $3}')"
        tpgid="$(printf '%s' "$stat_tail" | awk '{print $6}')"
        if [ -n "$tpgid" ] && [ "$tpgid" -gt 0 ] 2>/dev/null && [ "$tpgid" != "$pgrp" ] && [ "$tpgid" != "$shpid" ]; then
            busy="true"
            bcmd="$(tr '\0' ' ' < "/proc/${tpgid}/cmdline" 2>/dev/null | sed 's/[ ]*$//' || true)"
            if [ -z "$bcmd" ]; then bcmd="pid ${tpgid}"; fi
        fi
    else
        shpid="-1"
    fi
    if [ -f "$pdir/out.log" ]; then
        seq="$(stat -c '%s' "$pdir/out.log" 2>/dev/null || echo 0)"
    fi
    jq -nc --argjson id "$id" --arg title "$title" --argjson pid "${shpid:--1}" \
           --argjson alive "$alive" --arg cwd "$cwd" --argjson busy "$busy" \
           --arg bcmd "$bcmd" --argjson seq "${seq:-0}" \
        '{id:$id, title:$title, pid:$pid, alive:$alive, cwd:$cwd, busy:$busy, busy_cmd:$bcmd, seq:$seq}'
}

pty_create_session() {
    local init_cwd="${1:-/opt/games/usr/appstore}" title="${2:-}"
    local start_dir="/opt/games/usr/appstore"
    if [ -n "$init_cwd" ] && [ -d "$init_cwd" ]; then
        start_dir="$(sanitize_abs_path "$init_cwd" 2>/dev/null || echo "/opt/games/usr/appstore")"
    fi
    local cnt=0 d
    for d in "$PTYS_DIR"/*; do
        [ -d "$d" ] || continue
        cnt=$((cnt + 1))
    done
    if [ "$cnt" -ge "$MAX_PTYS" ]; then
        return 1
    fi
    local next_id=1
    if [ -f "$SVC_RUN_DIR/next_pty_id" ]; then
        next_id="$(cat "$SVC_RUN_DIR/next_pty_id" 2>/dev/null | tr -dc '0-9' || echo 1)"
        if [ -z "$next_id" ] || [ "$next_id" -lt 1 ]; then next_id=1; fi
    fi
    while [ -d "$PTYS_DIR/$next_id" ]; do
        next_id=$((next_id + 1))
    done
    echo $((next_id + 1)) > "$SVC_RUN_DIR/next_pty_id"

    local pdir="$PTYS_DIR/$next_id"
    mkdir -p "$pdir"
    if [ -z "$title" ]; then title="会话 ${next_id} · bash"; fi
    printf '%s' "$title" > "$pdir/title"
    mkfifo "$pdir/in.fifo"
    printf '\033[90m[cockpit-d v%s · dm-verity] 持久 PTY #%d (关窗不掉线)\033[0m\r\n' "$COCKPIT_VER" "$next_id" > "$pdir/out.log"

    cat > "$pdir/bashrc" <<EOF
export TERM=xterm-256color
export LANG=C.UTF-8
export HOME="$PLUGIN_DATA_DIR"
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PS1='\[\033[1;32m\]root@tesla\[\033[0m\]:\[\033[1;34m\]\w\[\033[0m\]# '
export HISTCONTROL=ignoredups
cd -- '$(printf '%s' "$start_dir" | sed "s/'/'\\\\''/g")' 2>/dev/null || cd /
EOF

    (
        exec </dev/null >/dev/null 2>&1 8>&-
        setsid /usr/bin/socat \
            "PIPE:${pdir}/in.fifo!!OPEN:${pdir}/out.log,creat,append" \
            "EXEC:/bin/bash --rcfile ${pdir}/bashrc -i,pty,setsid,ctty,stderr" &
        echo "$!" > "$pdir/socat.pid"
    )
    local _i
    for _i in 1 2 3 4 5; do
        if pty_get_shell_pid "$pdir" >/dev/null 2>&1; then break; fi
        sleep 0.08
    done
    echo "$next_id"
}

# ---------- Route Dispatch ----------
case "${method} ${route}" in
    "GET /api/fs/mounts")
        mounts='[]'
        for row in \
            "media|U 盘与外设|/media" \
            "usr|商店与应用|/opt/games/usr/appstore" \
            "var|应用数据区|/opt/games/var" \
            "log|系统运行日志|/var/log" \
            "run|内存运行态|/run/appstore" \
            "root|车机根分区|/"; do
            IFS='|' read -r mid mlbl mpath <<< "$row"
            exists="false"; rw="false"; free_b=0; tot_b=0; pct=0
            if [ -d "$mpath" ]; then
                exists="true"
                if path_is_writable_fs "$mpath"; then rw="true"; fi
                df_line="$(df -Pk "$mpath" 2>/dev/null | awk 'NR==2 {print $2, $4, $5}' || true)"
                if [ -n "$df_line" ]; then
                    read -r tot_k free_k pct_s <<< "$df_line"
                    tot_b=$(( ${tot_k:-0} * 1024 ))
                    free_b=$(( ${free_k:-0} * 1024 ))
                    pct="$(printf '%s' "${pct_s:-0}" | tr -dc '0-9')"
                    if [ -z "$pct" ]; then pct=0; fi
                fi
            fi
            mounts="$(printf '%s\n' "$mounts" | jq --arg id "$mid" --arg lbl "$mlbl" --arg p "$mpath" \
                --argjson ex "$exists" --argjson rw "$rw" --argjson fb "$free_b" --argjson tb "$tot_b" --argjson pct "$pct" \
                '. + [{id:$id, label:$lbl, path:$p, exists:$ex, rw:$rw, free_bytes:$fb, total_bytes:$tb, used_pct:$pct}]')"
        done
        is_l4_b="false"; if [ "$IS_L4" -eq 1 ]; then is_l4_b="true"; fi
        resp="$(jq -nc --arg ver "$COCKPIT_VER" --arg lv "$AUTH_LEVEL" --argjson l4 "$is_l4_b" --argjson m "$mounts" \
            '{ok:true, version:$ver, permission_level:$lv, is_l4:$l4, mounts:$m}')"
        send_json 200 "OK" "$resp"
        exit 0
        ;;

    "GET /api/fs/list")
        raw_p="$(get_qparam "$full_path" "path" 2>/dev/null || echo "/opt/games/usr/appstore")"
        if [ -z "$raw_p" ]; then raw_p="/opt/games/usr/appstore"; fi
        clean_p="$(sanitize_abs_path "$raw_p" 2>/dev/null || true)"
        if [ -z "$clean_p" ]; then send_err 400 "Bad Request" "无效路径"; exit 0; fi
        if [ "$IS_L4" -ne 1 ] && ! is_l3_readable_path "$clean_p"; then
            send_err 403 "Forbidden" "当前为 L3 只读权限，仅允许浏览 /media、/opt/games/{usr,var}、/run/appstore、/var/log"
            exit 0
        fi
        if [ ! -d "$clean_p" ]; then send_err 404 "Not Found" "目录不存在"; exit 0; fi

        fs_rw="false"; eff_rw="false"
        if path_is_writable_fs "$clean_p"; then
            fs_rw="true"
            if [ "$IS_L4" -eq 1 ]; then eff_rw="true"; fi
        fi
        free_k="$(df -Pk "$clean_p" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)"
        free_b=$(( ${free_k:-0} * 1024 ))

        # Fast single-pass TSV listing via find + stat -> jq array
        entries_json="$(
            for item in "$clean_p"/* "$clean_p"/.*; do
                [ -e "$item" ] || [ -L "$item" ] || continue
                bn="$(basename "$item")"
                if [ "$bn" = "." ] || [ "$bn" = ".." ]; then continue; fi
                st_out="$(stat -c '%A|%a|%s|%Y|%F' "$item" 2>/dev/null || true)"
                [ -n "$st_out" ] || continue
                IFS='|' read -r mstr moct sz mt fdesc <<< "$st_out"
                ftype="file"; tgt=""
                case "$fdesc" in
                    *directory*) ftype="dir" ;;
                    *symbolic*)
                        ftype="link"
                        tgt="$(readlink "$item" 2>/dev/null || true)"
                        if [ -d "$item" ]; then ftype="dir"; fi
                        ;;
                esac
                kind="$(classify_kind "$bn" "$ftype" "$mstr")"
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$bn" "$ftype" "$kind" "$sz" "$mstr" "$moct" "$mt" "$tgt"
            done | jq -R -s '
                split("\n") | map(select(length > 0)) | map(
                    split("\t") | {
                        name: .[0],
                        type: .[1],
                        kind: .[2],
                        size: ((.[3] | tonumber?) // 0),
                        mode_str: .[4],
                        mode_oct: ("0000" + .[5])[-4:],
                        mtime: ((.[6] | tonumber?) // 0)
                    } + (if (.[7] // "") != "" then {target: .[7]} else {} end)
                ) | sort_by([ (if .type == "dir" then 0 else 1 end), (.name | ascii_downcase) ])
            '
        )"
        resp="$(jq -nc --arg p "$clean_p" --argjson rw "$eff_rw" --argjson frw "$fs_rw" --argjson fb "$free_b" --argjson ents "${entries_json:-[]}" \
            '{ok:true, path:$p, rw:$rw, fs_rw:$frw, free_bytes:$fb, entries:$ents}')"
        send_json 200 "OK" "$resp"
        exit 0
        ;;

    "GET /api/fs/read")
        raw_p="$(get_qparam "$full_path" "path" 2>/dev/null || true)"
        tail_s="$(get_qparam "$full_path" "tail" 2>/dev/null || echo "0")"
        clean_p="$(sanitize_abs_path "$raw_p" 2>/dev/null || true)"
        if [ -z "$clean_p" ]; then send_err 400 "Bad Request" "无效路径"; exit 0; fi
        if [ "$IS_L4" -ne 1 ] && ! is_l3_readable_path "$clean_p"; then send_err 403 "Forbidden" "L3 权限限制"; exit 0; fi
        if [ ! -f "$clean_p" ]; then send_err 404 "Not Found" "文件不存在或是目录"; exit 0; fi
        if [ ! -r "$clean_p" ]; then send_err 403 "Forbidden" "无读取权限"; exit 0; fi

        st_out="$(stat -c '%A|%a|%s|%Y' "$clean_p" 2>/dev/null || echo '-rw-r--r--|644|0|0')"
        IFS='|' read -r mstr moct fsz mtime <<< "$st_out"
        moct="$(printf '%04d' "$((10#${moct:-644}))")"
        rw="false"
        if [ "$IS_L4" -eq 1 ] && path_is_writable_fs "$clean_p"; then rw="true"; fi

        magic="$(head -c 8 "$clean_p" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
        is_bin="false"; desc="UTF-8 文本文件"
        case "$magic" in
            7f454c46*) is_bin="true"; desc="ELF 64-bit Linux 二进制文件" ;;
            1f8b*)     is_bin="true"; desc="gzip / tar.gz 压缩归档包" ;;
            89504e47*) is_bin="true"; desc="PNG 图像文件" ;;
            ????????66747970*) is_bin="true"; desc="MP4 视频媒体文件" ;;
            *)
                if [ "${fsz:-0}" -gt 0 ]; then
                    nuls="$(head -c 4096 "$clean_p" 2>/dev/null | tr -dc '\0' | wc -c | tr -d ' ')"
                    if [ "${nuls:-0}" -gt 0 ]; then is_bin="true"; desc="二进制数据文件"; fi
                fi
                ;;
        esac

        if [ "$is_bin" = "true" ]; then
            sha=""
            if [ "${fsz:-0}" -le 33554432 ]; then
                sha="$(sha256sum "$clean_p" 2>/dev/null | awk '{print $1}' || true)"
            fi
            resp="$(jq -nc --arg p "$clean_p" --argjson sz "${fsz:-0}" --arg ms "$mstr" --arg mo "$moct" \
                --argjson mt "${mtime:-0}" --argjson rw "$rw" --arg desc "$desc" --arg sha "$sha" \
                '{ok:true, path:$p, size:$sz, mode_str:$ms, mode_oct:$mo, mtime:$mt, rw:$rw, is_binary:true, desc:$desc, content:""} + (if $sha != "" then {sha256:$sha} else {} end)')"
            send_json 200 "OK" "$resp"
            exit 0
        fi

        trunc="false"
        if [ "${fsz:-0}" -gt "$MAX_READ_TEXT" ]; then
            trunc="true"
            if [ "$tail_s" = "1" ]; then
                content_js="$(tail -c "$MAX_READ_TEXT" "$clean_p" 2>/dev/null | jq -Rs .)"
            else
                content_js="$(head -c "$MAX_READ_TEXT" "$clean_p" 2>/dev/null | jq -Rs .)"
            fi
        else
            content_js="$(/bin/cat "$clean_p" 2>/dev/null | jq -Rs .)"
        fi
        resp="$(jq -nc --arg p "$clean_p" --argjson sz "${fsz:-0}" --arg ms "$mstr" --arg mo "$moct" \
            --argjson mt "${mtime:-0}" --argjson rw "$rw" --arg desc "$desc" --argjson tr "$trunc" --argjson ct "${content_js:-\"\"}" \
            '{ok:true, path:$p, size:$sz, mode_str:$ms, mode_oct:$mo, mtime:$mt, rw:$rw, is_binary:false, desc:$desc, truncated:$tr, content:$ct}')"
        send_json 200 "OK" "$resp"
        exit 0
        ;;

    "GET /api/fs/stream")
        raw_p="$(get_qparam "$full_path" "path" 2>/dev/null || true)"
        clean_p="$(sanitize_abs_path "$raw_p" 2>/dev/null || true)"
        if [ -z "$clean_p" ]; then send_err 400 "Bad Request" "无效路径"; exit 0; fi
        if [ "$IS_L4" -ne 1 ] && ! is_l3_readable_path "$clean_p"; then send_err 403 "Forbidden" "L3 权限限制"; exit 0; fi
        if [ ! -f "$clean_p" ]; then send_err 404 "Not Found" "文件不存在"; exit 0; fi
        fsz="$(stat -c '%s' "$clean_p" 2>/dev/null || echo 0)"
        ctype="$(mime_for_path "$clean_p")"
        r_start=0; r_end=$((fsz > 0 ? fsz - 1 : 0)); partial=0
        case "$hdr_range" in
            bytes=*-*)
                rspec="${hdr_range#bytes=}"
                rs="${rspec%%-*}"
                re="${rspec#*-}"
                if [ -n "$rs" ]; then r_start="$(printf '%s' "$rs" | tr -dc '0-9')"; fi
                if [ -n "$re" ]; then r_end="$(printf '%s' "$re" | tr -dc '0-9')"; fi
                if [ -z "$r_start" ]; then r_start=0; fi
                if [ -z "$r_end" ] || [ "$r_end" -ge "$fsz" ]; then r_end=$((fsz > 0 ? fsz - 1 : 0)); fi
                if [ "$r_start" -le "$r_end" ] && [ "$fsz" -gt 0 ]; then partial=1; fi
                ;;
        esac
        slen=$((fsz > 0 ? (r_end - r_start + 1) : 0))
        if [ "$partial" -eq 1 ]; then
            printf 'HTTP/1.1 206 Partial Content\r\nContent-Type: %s\r\nAccept-Ranges: bytes\r\nContent-Range: bytes %s-%s/%s\r\nContent-Length: %s\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n' \
                "$ctype" "$r_start" "$r_end" "$fsz" "$slen"
            if [ "$slen" -gt 0 ]; then
                tail -c "+$((r_start + 1))" "$clean_p" 2>/dev/null | head -c "$slen"
            fi
        else
            printf 'HTTP/1.1 200 OK\r\nContent-Type: %s\r\nAccept-Ranges: bytes\r\nContent-Length: %s\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n' \
                "$ctype" "$slen"
            if [ "$slen" -gt 0 ]; then /bin/cat "$clean_p"; fi
        fi
        exit 0
        ;;

    "POST /api/fs/write")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "当前为 L3 只读权限，需在 PlaidBox 授予 L4 权限以保存编辑"; exit 0; fi
        raw_p="$(jq -r '.path // ""' "$REQ_FILE" 2>/dev/null || true)"
        clean_p="$(sanitize_abs_path "$raw_p" 2>/dev/null || true)"
        if [ -z "$clean_p" ]; then send_err 400 "Bad Request" "缺少有效文件路径"; exit 0; fi
        if ! path_is_writable_fs "$clean_p"; then send_err 403 "Forbidden" "只读文件系统（SquashFS 系统保护），拒绝写入"; exit 0; fi
        if ! jq -e 'has("content") and (.content | type == "string")' "$REQ_FILE" >/dev/null 2>&1; then
            send_err 400 "Bad Request" "缺少 content 字段"; exit 0
        fi
        tmp_w="${clean_p}.cockpit.tmp.$$"
        jq -j '.content' "$REQ_FILE" > "$tmp_w" || { rm -f "$tmp_w"; send_err 500 "Internal Server Error" "写入失败"; exit 0; }
        if [ -f "$clean_p" ]; then
            old_m="$(stat -c '%a' "$clean_p" 2>/dev/null || echo 644)"
            chmod "$old_m" "$tmp_w" 2>/dev/null || true
        fi
        wbytes="$(stat -c '%s' "$tmp_w" 2>/dev/null || echo 0)"
        mv -f "$tmp_w" "$clean_p" || { rm -f "$tmp_w"; send_err 500 "Internal Server Error" "原子替换失败"; exit 0; }
        resp="$(jq -nc --arg p "$clean_p" --argjson b "${wbytes:-0}" '{ok:true, path:$p, bytes:$b, message:"已原子保存文件"}')"
        send_json 200 "OK" "$resp"
        exit 0
        ;;

    "POST /api/fs/op")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "当前为 L3 只读权限，需授予 L4 权限以执行文件操作"; exit 0; fi
        op="$(jq -r '.op // ""' "$REQ_FILE" 2>/dev/null || true)"
        case "$op" in
            mkdir|touch)
                raw_p="$(jq -r '.path // ""' "$REQ_FILE" 2>/dev/null || true)"
                clean_p="$(sanitize_abs_path "$raw_p" 2>/dev/null || true)"
                if [ -z "$clean_p" ]; then send_err 400 "Bad Request" "无效路径"; exit 0; fi
                if ! path_is_writable_fs "$clean_p"; then send_err 403 "Forbidden" "只读分区不可新建"; exit 0; fi
                if [ "$op" = "mkdir" ]; then
                    mkdir -p "$clean_p" 2>/dev/null && send_json 200 "OK" '{"ok":true,"message":"文件夹已创建"}' || send_err 500 "Internal Server Error" "创建失败"
                else
                    touch "$clean_p" 2>/dev/null && send_json 200 "OK" '{"ok":true,"message":"文件已创建"}' || send_err 500 "Internal Server Error" "创建失败"
                fi
                ;;
            rename)
                cs="$(sanitize_abs_path "$(jq -r '.src // ""' "$REQ_FILE" 2>/dev/null || true)" 2>/dev/null || true)"
                cdst="$(sanitize_abs_path "$(jq -r '.dst // ""' "$REQ_FILE" 2>/dev/null || true)" 2>/dev/null || true)"
                if [ -z "$cs" ] || [ -z "$cdst" ]; then send_err 400 "Bad Request" "无效源或目标路径"; exit 0; fi
                if is_protected_path "$cs"; then send_err 403 "Forbidden" "安全护栏：禁止重命名系统核心根目录"; exit 0; fi
                if ! path_is_writable_fs "$cs" || ! path_is_writable_fs "$cdst"; then send_err 403 "Forbidden" "只读分区不可操作"; exit 0; fi
                mv -- "$cs" "$cdst" 2>/dev/null && send_json 200 "OK" '{"ok":true,"message":"重命名成功"}' || send_err 500 "Internal Server Error" "重命名失败"
                ;;
            chmod)
                clean_p="$(sanitize_abs_path "$(jq -r '.path // ""' "$REQ_FILE" 2>/dev/null || true)" 2>/dev/null || true)"
                ms="$(jq -r '.mode // ""' "$REQ_FILE" 2>/dev/null || true)"
                if [ -z "$clean_p" ] || ! printf '%s' "$ms" | grep -qE '^[0-7]{3,4}$'; then send_err 400 "Bad Request" "无效路径或八进制权限位"; exit 0; fi
                if ! path_is_writable_fs "$clean_p"; then send_err 403 "Forbidden" "只读分区不可修改权限"; exit 0; fi
                chmod "$ms" "$clean_p" 2>/dev/null && send_json 200 "OK" '{"ok":true,"message":"权限位已更新"}' || send_err 500 "Internal Server Error" "修改权限失败"
                ;;
            clear_log)
                clean_p="$(sanitize_abs_path "$(jq -r '.path // ""' "$REQ_FILE" 2>/dev/null || true)" 2>/dev/null || true)"
                if [ -z "$clean_p" ]; then send_err 400 "Bad Request" "无效路径"; exit 0; fi
                if ! path_is_writable_fs "$clean_p"; then send_err 403 "Forbidden" "只读分区不可清空"; exit 0; fi
                : > "$clean_p" 2>/dev/null && send_json 200 "OK" '{"ok":true,"message":"日志文件已清空"}' || send_err 500 "Internal Server Error" "清空失败"
                ;;
            delete)
                del_list=()
                while IFS= read -r dp; do
                    [ -n "$dp" ] || continue
                    cp="$(sanitize_abs_path "$dp" 2>/dev/null || true)"
                    if [ -z "$cp" ]; then send_err 400 "Bad Request" "非法路径"; exit 0; fi
                    if is_protected_path "$cp"; then send_err 403 "Forbidden" "安全护栏已拦截：禁止删除系统核心根目录或挂载点"; exit 0; fi
                    if ! path_is_writable_fs "$cp"; then send_err 403 "Forbidden" "只读分区不可删除"; exit 0; fi
                    del_list+=("$cp")
                done < <(jq -r '(.paths // [])[]' "$REQ_FILE" 2>/dev/null || true)
                if [ "${#del_list[@]}" -eq 0 ]; then send_err 400 "Bad Request" "未指定待删除路径"; exit 0; fi
                for cp in "${del_list[@]}"; do
                    rm -rf -- "$cp" 2>/dev/null || { send_err 500 "Internal Server Error" "删除失败: $cp"; exit 0; }
                done
                send_json 200 "OK" '{"ok":true,"message":"已安全删除选中项"}'
                ;;
            copy|move)
                cdst="$(sanitize_abs_path "$(jq -r '.dst_dir // ""' "$REQ_FILE" 2>/dev/null || true)" 2>/dev/null || true)"
                if [ -z "$cdst" ] || [ ! -d "$cdst" ]; then send_err 400 "Bad Request" "缺少有效目标目录"; exit 0; fi
                if ! path_is_writable_fs "$cdst"; then send_err 403 "Forbidden" "目标目录为只读分区"; exit 0; fi
                src_list=()
                while IFS= read -r sp; do
                    [ -n "$sp" ] || continue
                    cs="$(sanitize_abs_path "$sp" 2>/dev/null || true)"
                    [ -n "$cs" ] || continue
                    if [ "$op" = "move" ] && is_protected_path "$cs"; then send_err 403 "Forbidden" "禁止移动核心根目录"; exit 0; fi
                    src_list+=("$cs")
                done < <(jq -r '(.sources // [])[]' "$REQ_FILE" 2>/dev/null || true)
                if [ "${#src_list[@]}" -eq 0 ]; then send_err 400 "Bad Request" "缺少源列表"; exit 0; fi
                for cs in "${src_list[@]}"; do
                    if [ "$op" = "move" ]; then mv -- "$cs" "$cdst" 2>/dev/null || { send_err 500 "Internal Server Error" "移动失败"; exit 0; }
                    else cp -a -- "$cs" "$cdst" 2>/dev/null || { send_err 500 "Internal Server Error" "复制失败"; exit 0; }
                    fi
                done
                if [ "$op" = "move" ]; then send_json 200 "OK" '{"ok":true,"message":"移动完成"}'; else send_json 200 "OK" '{"ok":true,"message":"复制完成"}'; fi
                ;;
            export_usb)
                usb_dst=""
                for md in /media/*; do
                    [ -d "$md" ] || continue
                    if path_is_writable_fs "$md"; then usb_dst="$md/PlaidBox-Export"; mkdir -p "$usb_dst"; break; fi
                done
                if [ -z "$usb_dst" ] && path_is_writable_fs "/media"; then
                    usb_dst="/media/PlaidBox-Export"; mkdir -p "$usb_dst"
                fi
                if [ -z "$usb_dst" ]; then send_err 400 "Bad Request" "未检测到可写 U 盘挂载点 (/media)"; exit 0; fi
                ecnt=0
                while IFS= read -r sp; do
                    [ -n "$sp" ] || continue
                    cs="$(sanitize_abs_path "$sp" 2>/dev/null || true)"
                    [ -n "$cs" ] || continue
                    cp -a -- "$cs" "$usb_dst" 2>/dev/null || { send_err 500 "Internal Server Error" "导出 U 盘失败"; exit 0; }
                    ecnt=$((ecnt + 1))
                done < <(jq -r '(.sources // [])[]' "$REQ_FILE" 2>/dev/null || true)
                sync || true
                resp="$(jq -nc --arg d "$usb_dst" --arg m "已导出 ${ecnt} 项到 U 盘目录 ${usb_dst} 并完成 sync" '{ok:true, dst:$d, message:$m}')"
                send_json 200 "OK" "$resp"
                ;;
            tar_pack)
                ccwd="$(sanitize_abs_path "$(jq -r '.cwd // ""' "$REQ_FILE" 2>/dev/null || true)" 2>/dev/null || true)"
                aname="$(jq -r '.archive_name // "archive.tar.gz"' "$REQ_FILE" 2>/dev/null || echo "archive.tar.gz")"
                if [ -z "$ccwd" ] || [ ! -d "$ccwd" ] || printf '%s' "$aname" | grep -q '/'; then send_err 400 "Bad Request" "打包参数无效"; exit 0; fi
                if ! path_is_writable_fs "$ccwd"; then send_err 403 "Forbidden" "当前目录只读"; exit 0; fi
                names=()
                while IFS= read -r nm; do
                    [ -n "$nm" ] || continue
                    if ! printf '%s' "$nm" | grep -q '/' && [ "$nm" != ".." ]; then names+=("$nm"); fi
                done < <(jq -r '(.names // [])[]' "$REQ_FILE" 2>/dev/null || true)
                if [ "${#names[@]}" -eq 0 ]; then send_err 400 "Bad Request" "未选择打包项"; exit 0; fi
                tar -czf "$ccwd/$aname" -C "$ccwd" "${names[@]}" 2>/dev/null && send_json 200 "OK" '{"ok":true,"message":"已打包生成 .tar.gz 归档"}' || send_err 500 "Internal Server Error" "tar 打包失败"
                ;;
            install_tpkg)
                clean_p="$(sanitize_abs_path "$(jq -r '.path // ""' "$REQ_FILE" 2>/dev/null || true)" 2>/dev/null || true)"
                if [ -z "$clean_p" ] || [ ! -f "$clean_p" ]; then send_err 400 "Bad Request" "无效安装包路径"; exit 0; fi
                rc=0
                out="$(/bin/bash "$CTL_SCRIPT" install-archive "$clean_p" 2>&1)" || rc=$?
                case "$out" in
                    \{*) send_json "$([ "$rc" -eq 0 ] && echo 200 || echo 400)" "OK" "$out" ;;
                    *)   send_err "$([ "$rc" -eq 0 ] && echo 200 || echo 400)" "Error" "${out:-安装返回异常}" ;;
                esac
                ;;
            *) send_err 400 "Bad Request" "未知文件操作 op: $op" ;;
        esac
        exit 0
        ;;

    "GET /api/pty/list")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "当前为 L3 只读权限，需 L4 权限启用真终端"; exit 0; fi
        ac="$(get_qparam "$full_path" "autocreate" 2>/dev/null || true)"
        icwd="$(get_qparam "$full_path" "cwd" 2>/dev/null || echo "/opt/games/usr/appstore")"
        cnt=0
        for d in "$PTYS_DIR"/*; do
            [ -d "$d" ] || continue
            cnt=$((cnt + 1))
        done
        if [ "$cnt" -eq 0 ] && [ "$ac" = "1" ]; then
            pty_create_session "$icwd" "" >/dev/null 2>&1 || true
        fi
        sess='[]'
        for d in "$PTYS_DIR"/*; do
            [ -d "$d" ] || continue
            mj="$(pty_meta_json "$d")"
            sess="$(printf '%s\n' "$sess" | jq --argjson m "$mj" '. + [$m]')"
        done
        resp="$(jq -nc --argjson s "$sess" '{ok:true, sessions:($s | sort_by(.id))}')"
        send_json 200 "OK" "$resp"
        exit 0
        ;;

    "POST /api/pty/create")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "需 L4 权限启用真终端"; exit 0; fi
        icwd="$(jq -r '.cwd // "/opt/games/usr/appstore"' "$REQ_FILE" 2>/dev/null || echo "/opt/games/usr/appstore")"
        title="$(jq -r '.title // ""' "$REQ_FILE" 2>/dev/null || true)"
        nid="$(pty_create_session "$icwd" "$title" 2>/dev/null || true)"
        if [ -z "$nid" ]; then send_err 400 "Bad Request" "PTY 会话数量已达上限 (6) 或分配失败"; exit 0; fi
        mj="$(pty_meta_json "$PTYS_DIR/$nid")"
        resp="$(jq -nc --argjson s "$mj" '{ok:true, session:$s}')"
        send_json 200 "OK" "$resp"
        exit 0
        ;;

    "GET /api/pty/poll")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "需 L4 权限"; exit 0; fi
        pid_id="$(get_qparam "$full_path" "id" 2>/dev/null | tr -dc '0-9' || true)"
        since="$(get_qparam "$full_path" "since" 2>/dev/null | tr -dc '0-9' || echo 0)"
        if [ -z "$since" ]; then since=0; fi
        pdir="$PTYS_DIR/$pid_id"
        if [ -z "$pid_id" ] || [ ! -d "$pdir" ]; then send_err 404 "Not Found" "会话不存在"; exit 0; fi
        mj="$(pty_meta_json "$pdir")"
        total="$(printf '%s\n' "$mj" | jq -r '.seq // 0')"
        earliest=0
        if [ "$total" -gt "$PTY_RING_SIZE" ]; then earliest=$((total - PTY_RING_SIZE)); fi
        reset="false"
        if [ "$since" -lt "$earliest" ]; then since="$earliest"; reset="true"; fi
        if [ "$since" -gt "$total" ]; then since="$total"; fi
        avail=$((total - since))
        data_js='""'
        if [ "$avail" -gt 0 ] && [ -f "$pdir/out.log" ]; then
            data_js="$(tail -c "+$((since + 1))" "$pdir/out.log" 2>/dev/null | head -c "$avail" | jq -Rs . 2>/dev/null || echo '""')"
        fi
        resp="$(printf '%s\n' "$mj" | jq --argjson r "$reset" --argjson d "${data_js:-\"\"}" '. + {ok:true, reset:$r, data:$d}')"
        send_json 200 "OK" "$resp"
        exit 0
        ;;

    "POST /api/pty/input")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "需 L4 权限"; exit 0; fi
        pid_id="$(jq -r '.id // 0' "$REQ_FILE" 2>/dev/null | tr -dc '0-9' || true)"
        pdir="$PTYS_DIR/$pid_id"
        if [ -z "$pid_id" ] || [ ! -p "$pdir/in.fifo" ]; then send_err 404 "Not Found" "会话未运行"; exit 0; fi
        jq -j '.data // ""' "$REQ_FILE" > "$pdir/in.fifo" 2>/dev/null || true
        send_json 200 "OK" '{"ok":true}'
        exit 0
        ;;

    "POST /api/pty/chdir")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "需 L4 权限"; exit 0; fi
        pid_id="$(jq -r '.id // 0' "$REQ_FILE" 2>/dev/null | tr -dc '0-9' || true)"
        raw_d="$(jq -r '.cwd // ""' "$REQ_FILE" 2>/dev/null || true)"
        clean_d="$(sanitize_abs_path "$raw_d" 2>/dev/null || true)"
        pdir="$PTYS_DIR/$pid_id"
        if [ -z "$pid_id" ] || [ ! -p "$pdir/in.fifo" ]; then send_err 404 "Not Found" "会话未运行"; exit 0; fi
        if [ -z "$clean_d" ]; then send_err 400 "Bad Request" "无效目录路径"; exit 0; fi
        mj="$(pty_meta_json "$pdir")"
        cur_cwd="$(printf '%s\n' "$mj" | jq -r '.cwd // ""')"
        if [ "$cur_cwd" = "$clean_d" ]; then
            send_json 200 "OK" '{"ok":true,"synced":true,"busy":false}'
            exit 0
        fi
        is_busy="$(printf '%s\n' "$mj" | jq -r '.busy')"
        if [ "$is_busy" = "true" ]; then
            bcmd="$(printf '%s\n' "$mj" | jq -r '.busy_cmd // ""')"
            resp="$(jq -nc --arg b "$bcmd" '{ok:true, synced:false, busy:true, busy_cmd:$b}')"
            send_json 200 "OK" "$resp"
            exit 0
        fi
        esc_d="$(printf '%s' "$clean_d" | sed "s/'/'\\\\''/g")"
        printf '\025cd -- '\''%s'\''\n' "$esc_d" > "$pdir/in.fifo" 2>/dev/null || true
        send_json 200 "OK" '{"ok":true,"synced":true,"busy":false}'
        exit 0
        ;;

    "POST /api/pty/signal")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "需 L4 权限"; exit 0; fi
        pid_id="$(jq -r '.id // 0' "$REQ_FILE" 2>/dev/null | tr -dc '0-9' || true)"
        sigs="$(jq -r '.sig // "INT"' "$REQ_FILE" 2>/dev/null || echo "INT")"
        pdir="$PTYS_DIR/$pid_id"
        if [ -z "$pid_id" ] || [ ! -d "$pdir" ]; then send_err 404 "Not Found" "会话未运行"; exit 0; fi
        if shpid="$(pty_get_shell_pid "$pdir")"; then
            stat_tail="$(sed 's/^.*)[ ]*//' "/proc/${shpid}/stat" 2>/dev/null || true)"
            tpgid="$(printf '%s' "$stat_tail" | awk '{print $6}')"
            if [ -n "$tpgid" ] && [ "$tpgid" -gt 0 ] 2>/dev/null && [ "$tpgid" != "$shpid" ]; then
                kill "-${sigs}" -- "-${tpgid}" "${tpgid}" 2>/dev/null || true
            fi
        fi
        if [ "$sigs" = "INT" ] && [ -p "$pdir/in.fifo" ]; then
            printf '\003' > "$pdir/in.fifo" 2>/dev/null || true
        fi
        send_json 200 "OK" '{"ok":true,"message":"信号已发送"}'
        exit 0
        ;;

    "POST /api/pty/complete")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "需 L4 权限"; exit 0; fi
        pid_id="$(jq -r '.id // 0' "$REQ_FILE" 2>/dev/null | tr -dc '0-9' || true)"
        line_in="$(jq -r '.line // ""' "$REQ_FILE" 2>/dev/null || true)"
        pdir="$PTYS_DIR/$pid_id"
        if [ -z "$pid_id" ] || [ ! -d "$pdir" ]; then send_err 404 "Not Found" "会话不存在"; exit 0; fi
        mj="$(pty_meta_json "$pdir")"
        cwd="$(printf '%s\n' "$mj" | jq -r '.cwd // "/opt/games/usr/appstore"')"
        tok="${line_in##* }"
        head_part="${line_in%"$tok"}"
        scan_dir="$cwd"; disp_dir=""; name_pre="$tok"
        case "$tok" in
            */*)
                rel="${tok%/*}"
                name_pre="${tok##*/}"
                if [ -z "$rel" ]; then scan_dir="/"; disp_dir="/";
                else
                    disp_dir="${rel}/"
                    case "$rel" in
                        /*) scan_dir="$(sanitize_abs_path "$rel" 2>/dev/null || echo "$cwd")" ;;
                        *)  scan_dir="$(sanitize_abs_path "${cwd}/${rel}" 2>/dev/null || echo "$cwd")" ;;
                    esac
                fi
                ;;
        esac
        matches='[]'; first_m=""; mcnt=0
        if [ -d "$scan_dir" ]; then
            for cand in "$scan_dir"/"${name_pre}"*; do
                [ -e "$cand" ] || continue
                bn="$(basename "$cand")"
                suf=""
                if [ -d "$cand" ]; then suf="/"; fi
                matches="$(printf '%s\n' "$matches" | jq --arg m "${bn}${suf}" '. + [$m]')"
                if [ "$mcnt" -eq 0 ]; then first_m="${bn}${suf}"; fi
                mcnt=$((mcnt + 1))
                if [ "$mcnt" -ge 32 ]; then break; fi
            done
        fi
        completed="$line_in"
        if [ "$mcnt" -eq 1 ]; then
            case "$first_m" in
                */) completed="${head_part}${disp_dir}${first_m}" ;;
                *)  completed="${head_part}${disp_dir}${first_m} " ;;
            esac
        fi
        resp="$(jq -nc --arg c "$completed" --argjson m "$matches" '{ok:true, completed:$c, matches:$m}')"
        send_json 200 "OK" "$resp"
        exit 0
        ;;

    "POST /api/pty/resize")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "需 L4 权限"; exit 0; fi
        pid_id="$(jq -r '.id // 0' "$REQ_FILE" 2>/dev/null | tr -dc '0-9' || true)"
        cols="$(jq -r '.cols // 112' "$REQ_FILE" 2>/dev/null | tr -dc '0-9' || echo 112)"
        rows="$(jq -r '.rows // 24' "$REQ_FILE" 2>/dev/null | tr -dc '0-9' || echo 24)"
        pdir="$PTYS_DIR/$pid_id"
        if [ -z "$pid_id" ] || [ ! -d "$pdir" ]; then send_err 404 "Not Found" "会话未运行"; exit 0; fi
        if shpid="$(pty_get_shell_pid "$pdir")"; then
            tty_p="$(readlink "/proc/${shpid}/fd/0" 2>/dev/null || true)"
            if [ -c "$tty_p" ]; then
                stty cols "${cols:-112}" rows "${rows:-24}" < "$tty_p" 2>/dev/null || true
            fi
            kill -WINCH -- "-$shpid" "$shpid" 2>/dev/null || true
        fi
        send_json 200 "OK" '{"ok":true}'
        exit 0
        ;;

    "POST /api/pty/close")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "需 L4 权限"; exit 0; fi
        pid_id="$(jq -r '.id // 0' "$REQ_FILE" 2>/dev/null | tr -dc '0-9' || true)"
        pdir="$PTYS_DIR/$pid_id"
        if [ -z "$pid_id" ] || [ ! -d "$pdir" ]; then send_err 404 "Not Found" "会话不存在"; exit 0; fi
        shpid="$(cat "$pdir/shell.pid" 2>/dev/null | tr -dc '0-9' || true)"
        spid="$(cat "$pdir/socat.pid" 2>/dev/null | tr -dc '0-9' || true)"
        if [ -n "$shpid" ]; then kill -HUP -- "-$shpid" "$shpid" 2>/dev/null || true; fi
        if [ -n "$spid" ]; then kill "$spid" 2>/dev/null || true; fi
        sleep 0.05
        if [ -n "$shpid" ]; then kill -KILL -- "-$shpid" "$shpid" 2>/dev/null || true; fi
        if [ -n "$spid" ]; then kill -KILL "$spid" 2>/dev/null || true; fi
        rm -rf "$pdir"
        send_json 200 "OK" '{"ok":true,"message":"会话已关闭"}'
        exit 0
        ;;

    "GET /api/snippets")
        if [ -s "$SNIPPETS_PATH" ] && jq -e 'type == "array"' "$SNIPPETS_PATH" >/dev/null 2>&1; then
            resp="$(jq -nc --argjson s "$(/bin/cat "$SNIPPETS_PATH")" '{ok:true, snippets:$s}')"
            send_json 200 "OK" "$resp"
        else
            send_json 200 "OK" '{"ok":true,"snippets":null}'
        fi
        exit 0
        ;;

    "POST /api/snippets")
        if [ "$IS_L4" -ne 1 ]; then send_err 403 "Forbidden" "需 L4 权限保存收藏命令"; exit 0; fi
        if ! jq -e 'type == "array"' "$REQ_FILE" >/dev/null 2>&1; then
            send_err 400 "Bad Request" "需要 JSON 数组格式"; exit 0
        fi
        mkdir -p "$PLUGIN_DATA_DIR"
        cp -f "$REQ_FILE" "${SNIPPETS_PATH}.tmp.$$" && chmod 644 "${SNIPPETS_PATH}.tmp.$$" && mv -f "${SNIPPETS_PATH}.tmp.$$" "$SNIPPETS_PATH"
        send_json 200 "OK" '{"ok":true,"message":"常用命令库已保存"}'
        exit 0
        ;;
esac

send_err 404 "Not Found" "unknown route"
