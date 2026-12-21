#!/bin/bash
# PlaidBox Pure Stock dm-verity Top Status Bar Capsules & Quick Switch Overlay (v2.8.7)
# 100% UNCONFINED stock dm-verity binaries (/bin/bash, /usr/bin/gst-launch-1.0,
# /usr/bin/xdotool, /usr/bin/xwininfo, /usr/bin/evtest, /usr/bin/awk, /usr/bin/jq).
# ZERO /usr/bin/feh (which is confined by real-car AppArmor usr.bin.feh).
# Window WM_NAME is natively set to "TeslaTest" via `gst-launch-1.0 --prog-name=TeslaTest`
# to match /etc/compton/center-display.conf paint-allow.
# Bash 3.2.57 compatible, AppArmor usr.bin.jq pure-pipe clean, zero unguarded `[ ] &&`.

set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
unset LANG LC_ALL
export DISPLAY="${DISPLAY:-:0}"

# Load stock Tesla GStreamer registry & plugin environment once
. /etc/gst-registry.vars 2>/dev/null || true

APPSTORE_VER="2.8.7"
STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
CTL_SCRIPT="$STORE_DIR/bin/appstore-ctl.sh"
RUN_DIR="/run/appstore"
STATUS_DIR="$RUN_DIR/statusbar"
SWITCH_DIR="$RUN_DIR/switches"
UI_PREFS_FILE="$RUN_DIR/ui_prefs.json"
UI_THEME_OUT="$RUN_DIR/ui_theme.json"
STATE_OUT="$RUN_DIR/sb_state.json"
LOCK_FILE="$RUN_DIR/statusbar.lock"
PID_FILE="$RUN_DIR/statusbar.pid"
TOUCH_FIFO="$RUN_DIR/sb_touch.fifo"

case "${1:-}" in
    --version)
        echo "$APPSTORE_VER"
        exit 0
        ;;
    --self-test)
        for tool in /bin/bash /usr/bin/gst-launch-1.0 /usr/bin/xdotool /usr/bin/xwininfo /usr/bin/awk /usr/bin/jq; do
            if [ ! -x "$tool" ]; then
                echo "STATUSBAR_SELF_TEST_FAIL missing $tool" >&2
                exit 1
            fi
        done
        echo "STATUSBAR_SELF_TEST_OK $APPSTORE_VER"
        exit 0
        ;;
esac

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

mkdir -p "$RUN_DIR" "$STATUS_DIR" "$SWITCH_DIR"
exec 8>"$LOCK_FILE"
if ! flock -n 8; then
    echo "[plaidbox-verity-statusbar] another instance holds $LOCK_FILE; exiting" >&2
    exit 0
fi
echo "$$" > "$PID_FILE"

GST_PILL_PID=""
GST_POP_PID=""
TOUCH_PID=""
PILL_WID=""
POP_WID=""
PILL_X=1088
PILL_Y=9
PILL_W=240
PILL_H=34
POP_OPEN=0
POP_MODE="none"
POP_TARGET=""
POP_X=1040
POP_Y=54
POP_W=376
POP_H=190
SCR_W=1920
SCR_H=1200
LAST_SPAWN_PID=""
LAST_SPAWN_WID=""

kill_safe() {
    local p="${1:-}"
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
        kill "$p" 2>/dev/null || true
    fi
}

cleanup() {
    set +e
    kill_safe "$GST_POP_PID"
    kill_safe "$GST_PILL_PID"
    kill_safe "$TOUCH_PID"
    rm -f "$TOUCH_FIFO" "$STATE_OUT" 2>/dev/null || true
}
trap cleanup TERM INT EXIT

# Wait briefly for Xorg DISPLAY=:0
for _w in 1 2 3 4 5 6 7 8 9 10; do
    if DISPLAY="$DISPLAY" /usr/bin/xdpyinfo >/dev/null 2>&1; then
        break
    fi
    sleep 0.5
done

# Detect screen dimensions
DIM_STR="$(DISPLAY="$DISPLAY" /usr/bin/xdpyinfo 2>/dev/null | awk '/dimensions:/ {print $2; exit}' || true)"
if [ -n "$DIM_STR" ]; then
    dw="${DIM_STR%%x*}"
    dh="${DIM_STR#*x}"
    case "$dw" in ''|*[!0-9]*) ;; *) if [ "$dw" -ge 800 ]; then SCR_W="$dw"; fi ;; esac
    case "$dh" in ''|*[!0-9]*) ;; *) if [ "$dh" -ge 600 ]; then SCR_H="$dh"; fi ;; esac
fi

# Escape Pango XML markup entities
pango_esc() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e "s/'/\&apos;/g" -e 's/"/\&quot;/g'
}

list_teslatest_wids() {
    DISPLAY="$DISPLAY" /usr/bin/xwininfo -root -children 2>/dev/null \
        | awk '/"TeslaTest"/ {printf "%s ", $1}' || true
}

find_new_teslatest_wid() {
    local old_wids="$1" want_dim="$2"
    local line wid
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
            *'"TeslaTest"'*"${want_dim}+"*)
                wid="$(printf '%s' "$line" | awk '{print $1}')"
                case " $old_wids " in
                    *" $wid "*) continue ;;
                esac
                printf '%s\n' "$wid"
                return 0
                ;;
        esac
    done < <(DISPLAY="$DISPLAY" /usr/bin/xwininfo -root -children 2>/dev/null || true)
    return 1
}

# Spawn an unconfined GStreamer ximagesink window with native WM_NAME="TeslaTest"
# Sets LAST_SPAWN_PID and LAST_SPAWN_WID
spawn_gst_window() {
    local w="$1" h="$2" x="$3" y="$4" bg_argb="$5" fg_hex="$6" markup="$7" font_sz="${8:-13}" valign="${9:-center}" halign="${10:-center}"
    LAST_SPAWN_PID=""
    LAST_SPAWN_WID=""

    local old_wids
    old_wids="$(list_teslatest_wids)"

    /usr/bin/gst-launch-1.0 -q --prog-name=TeslaTest \
        videotestsrc is-live=true pattern=solid-color foreground-color="$bg_argb" \
        ! "video/x-raw,width=${w},height=${h},framerate=1/2,format=BGRx" \
        ! textoverlay text="<span foreground=\"${fg_hex}\">${markup}</span>" \
          font-desc="Noto Sans CJK SC Bold ${font_sz}" \
          valignment="$valign" halignment="$halign" xpad=12 ypad=4 \
          draw-shadow=false draw-outline=false \
        ! ximagesink sync=false </dev/null >/dev/null 2>&1 8>&- 7>&- &
    local gpid="$!"

    local wid="" _t
    for _t in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
        if ! kill -0 "$gpid" 2>/dev/null; then
            return 1
        fi
        wid="$(find_new_teslatest_wid "$old_wids" "${w}x${h}" || true)"
        if [ -n "$wid" ]; then
            break
        fi
        sleep 0.05
    done

    if [ -n "$wid" ]; then
        DISPLAY="$DISPLAY" /usr/bin/xdotool windowmove "$wid" "$x" "$y" windowraise "$wid" 2>/dev/null || true
    fi
    LAST_SPAWN_PID="$gpid"
    LAST_SPAWN_WID="$wid"
    return 0
}

write_sb_state() {
    local tmp="${STATE_OUT}.tmp.$$"
    printf '{"ok":true,"mode":"verity-gst-x11","version":"%s","pill_pid":%s,"pill_wid":"%s","pill_x":%d,"pill_y":%d,"pill_w":%d,"pill_h":%d,"pop_open":%d}\n' \
        "$APPSTORE_VER" "${GST_PILL_PID:-0}" "${PILL_WID:-}" "$PILL_X" "$PILL_Y" "$PILL_W" "$PILL_H" "$POP_OPEN" \
        > "$tmp" 2>/dev/null && mv -f "$tmp" "$STATE_OUT" 2>/dev/null || true
}

close_popover() {
    kill_safe "$GST_POP_PID"
    GST_POP_PID=""
    POP_WID=""
    POP_OPEN=0
    POP_MODE="none"
    POP_TARGET=""
    write_sb_state
}

show_popover_gst() {
    local px="$1" py="$2" pw="$3" ph="$4" bg_argb="$5" fg_hex="$6" markup="$7"
    POP_X="$px"; POP_Y="$py"; POP_W="$pw"; POP_H="$ph"
    local old_pid="$GST_POP_PID"
    if spawn_gst_window "$pw" "$ph" "$px" "$py" "$bg_argb" "$fg_hex" "$markup" 12 top left; then
        GST_POP_PID="$LAST_SPAWN_PID"
        POP_WID="$LAST_SPAWN_WID"
        POP_OPEN=1
        kill_safe "$old_pid"
        write_sb_state
        return 0
    fi
    return 1
}

# Resolve effective day/night theme and publish /run/appstore/ui_theme.json
EFF_IS_DAY=1
update_theme_state() {
    local tmode="auto"
    if [ -s "$UI_PREFS_FILE" ]; then
        tmode="$(jq -r '.theme_mode // "auto"' "$UI_PREFS_FILE" 2>/dev/null || echo "auto")"
    fi
    local veh_day=1 luma=223 bg_hex="#dfe0df"
    if [ "$tmode" = "night" ]; then
        EFF_IS_DAY=0
    elif [ "$tmode" = "day" ]; then
        EFF_IS_DAY=1
    else
        local hr
        hr="$(date +%H 2>/dev/null || echo 12)"
        hr="${hr#0}"
        if [ -z "$hr" ]; then hr=12; fi
        if [ "$hr" -ge 19 ] || [ "$hr" -lt 6 ]; then
            veh_day=0; luma=24; bg_hex="#181a1f"; EFF_IS_DAY=0
        else
            veh_day=1; luma=223; bg_hex="#dfe0df"; EFF_IS_DAY=1
        fi
    fi
    local vt="day" isd_b="true"
    if [ "$veh_day" -eq 0 ]; then vt="night"; isd_b="false"; fi
    local tmp="${UI_THEME_OUT}.tmp.$$"
    printf '{"vehicle_theme":"%s","is_day":%s,"luma":%d,"bg_hex":"%s","source":"verity-gst-statusbar"}\n' \
        "$vt" "$isd_b" "$luma" "$bg_hex" > "$tmp" && mv -f "$tmp" "$UI_THEME_OUT" || true
}

# Start /dev/input/touch evtest tap listener -> FIFO (non-blocking)
start_touch_listener() {
    local tdev=""
    if [ -e /dev/input/touch ]; then
        tdev="$(readlink -f /dev/input/touch 2>/dev/null || echo /dev/input/touch)"
    fi
    if [ -z "$tdev" ] || [ ! -r "$tdev" ] || [ ! -x /usr/bin/evtest ]; then
        return 0
    fi
    rm -f "$TOUCH_FIFO"
    mkfifo "$TOUCH_FIFO" 2>/dev/null || return 0
    (
        exec </dev/null 8>&-
        /usr/bin/evtest "$tdev" 2>/dev/null | LC_ALL=C /usr/bin/awk -v sw="$SCR_W" -v sh="$SCR_H" '
            BEGIN { minx=0; maxx=sw; miny=0; maxy=sh; axis=""; lx=-1; ly=-1; down=0; }
            /Event code 0 \(ABS_X\)|Event code 53 \(ABS_MT_POSITION_X\)/ { axis="x"; next }
            /Event code 1 \(ABS_Y\)|Event code 54 \(ABS_MT_POSITION_Y\)/ { axis="y"; next }
            /Event code / { axis=""; next }
            axis=="x" && /Min[[:space:]]+/ { minx=$2+0; next }
            axis=="x" && /Max[[:space:]]+/ { maxx=$2+0; next }
            axis=="y" && /Min[[:space:]]+/ { miny=$2+0; next }
            axis=="y" && /Max[[:space:]]+/ { maxy=$2+0; next }
            /\(ABS_MT_POSITION_X\)|\(ABS_X\)/ {
                for (i=1; i<=NF; i++) if ($i=="value") { lx=$(i+1)+0; break }
                next
            }
            /\(ABS_MT_POSITION_Y\)|\(ABS_Y\)/ {
                for (i=1; i<=NF; i++) if ($i=="value") { ly=$(i+1)+0; break }
                next
            }
            /\(BTN_TOUCH\)/ {
                v=0; for (i=1; i<=NF; i++) if ($i=="value") { v=$(i+1)+0; break }
                if (v==1) down=1;
                if (v==0) down=0;
                next
            }
            /SYN_REPORT/ {
                if (down==1 && lx>=0 && ly>=0) {
                    rx = (maxx > minx) ? int((lx - minx) * sw / (maxx - minx)) : lx;
                    ry = (maxy > miny) ? int((ly - miny) * sh / (maxy - miny)) : ly;
                    print rx, ry;
                    fflush();
                    down=2;
                }
            }
        ' > "$TOUCH_FIFO"
    ) &
    TOUCH_PID="$!"
}

# Build current capsule + switch arrays and render top pill
SEG_IDS=()
SEG_KINDS=()
SEG_X0=()
SEG_X1=()
SW_IDS=()
SW_TITLES=()
SW_ENABLED=()
CAP_IDS=()
CAP_LABELS=()
CAP_DETAILS=()
CAP_TITLES=()
CAP_SUBS=()
CAP_ONLINES=()
LAST_SIG=""

render_switch_popover() {
    local bg_argb="0xfff1f5f9" fg_hex="#0f172a"
    if [ "$EFF_IS_DAY" -eq 0 ]; then bg_argb="0xff161b26"; fg_hex="#f1f5f9"; fi
    local lines="<b>PlaidBox 快捷开关控制中心</b>        <span foreground=\"#94a3b8\">[点右上角关闭]</span>"
    local i cnt="${#SW_IDS[@]}"
    if [ "$cnt" -eq 0 ]; then
        lines="${lines}
<span foreground=\"#94a3b8\">暂无已安装的开关组件</span>"
    else
        for ((i=0; i<cnt; i++)); do
            local t_esc badge
            t_esc="$(pango_esc "${SW_TITLES[$i]}")"
            if [ "${SW_ENABLED[$i]}" = "true" ]; then
                badge='<span foreground="#10b981">● 已开启</span>'
            else
                badge='<span foreground="#94a3b8">○ 已关闭</span>'
            fi
            lines="${lines}
${badge}  <b>${t_esc}</b>"
        done
    fi
    local ph=$((82 + (cnt > 0 ? cnt : 1) * 36))
    local pw=400
    local px="$PILL_X"
    if [ $((px + pw)) -gt $((SCR_W - 20)) ]; then px=$((SCR_W - pw - 20)); fi
    POP_MODE="switches"
    POP_TARGET=""
    show_popover_gst "$px" "$POP_Y" "$pw" "$ph" "$bg_argb" "$fg_hex" "$lines" || true
}

render_item_popover() {
    local idx="$1"
    local aid="${CAP_IDS[$idx]}"
    local title_e sub_e st_txt bg_argb="0xfff1f5f9" fg_hex="#0f172a"
    if [ "$EFF_IS_DAY" -eq 0 ]; then bg_argb="0xff161b26"; fg_hex="#f1f5f9"; fi
    title_e="$(pango_esc "${CAP_TITLES[$idx]:-$aid}")"
    sub_e="$(pango_esc "${CAP_SUBS[$idx]:-${CAP_DETAILS[$idx]}}")"
    if [ "${CAP_ONLINES[$idx]}" = "true" ]; then
        st_txt='<span foreground="#10b981">● 运行中</span>'
    else
        st_txt='<span foreground="#94a3b8">○ 已停止</span>'
    fi
    local lines="<b>${title_e}</b>  ${st_txt}
<span foreground=\"#64748b\">${sub_e}</span>

<span foreground=\"#3b82f6\">[ 切换启停 ]</span>      <span foreground=\"#f59e0b\">[ 隐藏胶囊 ]</span>      <span foreground=\"#94a3b8\">[ 关闭 ]</span>"
    local pw=390 ph=142
    local px="$PILL_X"
    if [ $((px + pw)) -gt $((SCR_W - 20)) ]; then px=$((SCR_W - pw - 20)); fi
    POP_MODE="item"
    POP_TARGET="$aid"
    show_popover_gst "$px" "$POP_Y" "$pw" "$ph" "$bg_argb" "$fg_hex" "$lines" || true
}

refresh_state_and_pill() {
    update_theme_state

    local hide_all="false" hidden_list="[]"
    if [ -s "$UI_PREFS_FILE" ]; then
        hide_all="$(jq -r 'if .privacy_hide_all_capsules == true then "true" else "false" end' "$UI_PREFS_FILE" 2>/dev/null || echo "false")"
        hidden_list="$(jq -c '.hidden_capsules // []' "$UI_PREFS_FILE" 2>/dev/null || echo "[]")"
    fi

    SW_IDS=(); SW_TITLES=(); SW_ENABLED=()
    local sw_on=0 sw_tot=0 sf
    for sf in "$SWITCH_DIR"/*.json; do
        [ -s "$sf" ] || continue
        local srow said stitle sen
        srow="$(jq -r '[(.app_id // ""), (.title // .app_id // ""), (if .enabled == true then "true" else "false" end)] | @tsv' "$sf" 2>/dev/null || true)"
        [ -n "$srow" ] || continue
        IFS=$'\t' read -r said stitle sen <<< "$srow"
        [ -n "$said" ] || continue
        SW_IDS+=("$said")
        SW_TITLES+=("$stitle")
        SW_ENABLED+=("$sen")
        sw_tot=$((sw_tot + 1))
        if [ "$sen" = "true" ]; then sw_on=$((sw_on + 1)); fi
    done

    CAP_IDS=(); CAP_LABELS=(); CAP_DETAILS=(); CAP_TITLES=(); CAP_SUBS=(); CAP_ONLINES=()
    local cf all_cap_cnt=0
    for cf in "$STATUS_DIR"/*.json; do
        [ -s "$cf" ] || continue
        case "$(basename "$cf")" in .*) continue ;; esac
        local crow caid clbl cdet ctit csub con
        crow="$(jq -r '[(.app_id // ""), (.label // ""), (.detail // ""), (.title // .label // ""), (.subtitle // .detail // ""), (if .online == true then "true" else "false" end)] | @tsv' "$cf" 2>/dev/null || true)"
        [ -n "$crow" ] || continue
        IFS=$'\t' read -r caid clbl cdet ctit csub con <<< "$crow"
        [ -n "$caid" ] || continue
        all_cap_cnt=$((all_cap_cnt + 1))
        if [ "$hide_all" = "true" ]; then continue; fi
        if printf '%s\n' "$hidden_list" | jq -e --arg id "$caid" 'index($id) != null' >/dev/null 2>&1; then
            continue
        fi
        CAP_IDS+=("$caid")
        CAP_LABELS+=("$clbl")
        CAP_DETAILS+=("$cdet")
        CAP_TITLES+=("$ctit")
        CAP_SUBS+=("$csub")
        CAP_ONLINES+=("$con")
    done

    local cap_cnt="${#CAP_IDS[@]}"
    if [ "$cap_cnt" -eq 0 ] && [ "$sw_tot" -eq 0 ] && [ "$all_cap_cnt" -eq 0 ]; then
        if [ -n "$GST_PILL_PID" ]; then
            kill_safe "$GST_PILL_PID"
            GST_PILL_PID=""
            PILL_WID=""
            LAST_SIG=""
            write_sb_state
        fi
        if [ "$POP_OPEN" -eq 1 ]; then close_popover; fi
        return 0
    fi

    # Compose markup and approximate segment hitboxes
    SEG_IDS=(); SEG_KINDS=(); SEG_X0=(); SEG_X1=()
    local markup="" cur_x=12
    if [ "$sw_tot" -gt 0 ]; then
        local sw_dot="#38bdf8"
        if [ "$sw_on" -gt 0 ]; then sw_dot="#10b981"; fi
        markup="<span foreground=\"${sw_dot}\">●</span> <b>开关</b> ${sw_on}/${sw_tot}"
        SEG_IDS+=("_cc"); SEG_KINDS+=("cc"); SEG_X0+=("$cur_x"); cur_x=$((cur_x + 104)); SEG_X1+=("$cur_x")
    elif [ "$cap_cnt" -eq 0 ] && [ "$all_cap_cnt" -gt 0 ]; then
        markup="<span foreground=\"#94a3b8\">●</span> <b>顶栏已隐身</b>"
        SEG_IDS+=("_cc"); SEG_KINDS+=("cc"); SEG_X0+=("$cur_x"); cur_x=$((cur_x + 124)); SEG_X1+=("$cur_x")
    fi

    local i max_caps=3
    for ((i=0; i<cap_cnt && i<max_caps; i++)); do
        local lbl="${CAP_LABELS[$i]}" det="${CAP_DETAILS[$i]}" onl="${CAP_ONLINES[$i]}"
        local dcol="#94a3b8"
        if [ "$onl" = "true" ]; then dcol="#10b981"; fi
        local short_det="${det:0:15}"
        local lbl_e det_e seg_txt seg_w
        lbl_e="$(pango_esc "$lbl")"
        det_e="$(pango_esc "$short_det")"
        if [ -n "$markup" ]; then
            markup="${markup}   <span foreground=\"#64748b\">|</span>   "
            cur_x=$((cur_x + 22))
        fi
        markup="${markup}<span foreground=\"${dcol}\">●</span> <b>${lbl_e}</b> ${det_e}"
        seg_txt="${lbl} ${short_det}"
        seg_w=$((38 + ${#seg_txt} * 9))
        if [ "$seg_w" -lt 88 ]; then seg_w=88; fi
        SEG_IDS+=("${CAP_IDS[$i]}"); SEG_KINDS+=("item"); SEG_X0+=("$cur_x"); cur_x=$((cur_x + seg_w)); SEG_X1+=("$cur_x")
    done

    PILL_W=$((cur_x + 16))
    if [ "$PILL_W" -lt 150 ]; then PILL_W=150; fi
    if [ "$PILL_W" -gt 640 ]; then PILL_W=640; fi
    PILL_X=1088
    if [ $((PILL_X + PILL_W)) -gt $((SCR_W - 140)) ]; then
        PILL_X=$((SCR_W - PILL_W - 140))
    fi
    if [ "$PILL_X" -lt 820 ]; then PILL_X=820; fi

    local bg_argb="0xffe8eaed" fg_hex="#111827"
    if [ "$EFF_IS_DAY" -eq 0 ]; then
        bg_argb="0xff1e2430"
        fg_hex="#f8fafc"
    fi

    local need_respawn=0
    local sig="${EFF_IS_DAY}|${PILL_X}|${PILL_W}|${markup}"
    if [ "$sig" != "$LAST_SIG" ] || [ -z "$GST_PILL_PID" ] || ! kill -0 "$GST_PILL_PID" 2>/dev/null; then
        need_respawn=1
    elif [ -n "$PILL_WID" ] && ! DISPLAY="$DISPLAY" /usr/bin/xwininfo -id "$PILL_WID" >/dev/null 2>&1; then
        need_respawn=1
    fi

    if [ "$need_respawn" -eq 1 ]; then
        local old_pid="$GST_PILL_PID"
        if spawn_gst_window "$PILL_W" "$PILL_H" "$PILL_X" "$PILL_Y" "$bg_argb" "$fg_hex" "$markup" 13 center center; then
            GST_PILL_PID="$LAST_SPAWN_PID"
            PILL_WID="$LAST_SPAWN_WID"
            LAST_SIG="$sig"
            kill_safe "$old_pid"
            if [ "$POP_OPEN" -eq 1 ] && [ -n "$POP_WID" ]; then
                DISPLAY="$DISPLAY" /usr/bin/xdotool windowraise "$POP_WID" 2>/dev/null || true
            fi
            write_sb_state
        fi
    else
        if [ -n "$PILL_WID" ]; then
            DISPLAY="$DISPLAY" /usr/bin/xdotool windowraise "$PILL_WID" 2>/dev/null || true
        fi
        if [ "$POP_OPEN" -eq 1 ] && [ -n "$POP_WID" ]; then
            DISPLAY="$DISPLAY" /usr/bin/xdotool windowraise "$POP_WID" 2>/dev/null || true
        fi
    fi
}

handle_tap() {
    local tx="$1" ty="$2"
    # Tap on top statusbar pill
    if [ "$ty" -ge 0 ] && [ "$ty" -le 56 ] && [ "$tx" -ge $((PILL_X - 8)) ] && [ "$tx" -le $((PILL_X + PILL_W + 8)) ]; then
        local rx=$((tx - PILL_X))
        local hit=-1 i scnt="${#SEG_KINDS[@]}"
        for ((i=0; i<scnt; i++)); do
            if [ "$rx" -ge $((SEG_X0[i] - 6)) ] && [ "$rx" -le $((SEG_X1[i] + 6)) ]; then
                hit="$i"; break
            fi
        done
        if [ "$hit" -lt 0 ] && [ "$scnt" -gt 0 ]; then hit=0; fi
        if [ "$hit" -ge 0 ]; then
            if [ "${SEG_KINDS[$hit]}" = "cc" ]; then
                if [ "$POP_OPEN" -eq 1 ] && [ "$POP_MODE" = "switches" ]; then
                    close_popover
                else
                    render_switch_popover
                fi
            else
                local tid="${SEG_IDS[$hit]}"
                if [ "$POP_OPEN" -eq 1 ] && [ "$POP_MODE" = "item" ] && [ "$POP_TARGET" = "$tid" ]; then
                    close_popover
                else
                    local cidx=-1 j ccnt="${#CAP_IDS[@]}"
                    for ((j=0; j<ccnt; j++)); do
                        if [ "${CAP_IDS[$j]}" = "$tid" ]; then cidx="$j"; break; fi
                    done
                    if [ "$cidx" -ge 0 ]; then render_item_popover "$cidx"; fi
                fi
            fi
        fi
        return 0
    fi

    # Tap inside open popover
    if [ "$POP_OPEN" -eq 1 ] && [ "$tx" -ge "$POP_X" ] && [ "$tx" -le $((POP_X + POP_W)) ] && [ "$ty" -ge "$POP_Y" ] && [ "$ty" -le $((POP_Y + POP_H)) ]; then
        local rx=$((tx - POP_X)) ry=$((ty - POP_Y))
        if [ "$POP_MODE" = "switches" ]; then
            if [ "$ry" -le 36 ] && [ "$rx" -ge $((POP_W - 130)) ]; then
                close_popover
            elif [ "$ry" -gt 36 ] && [ "${#SW_IDS[@]}" -gt 0 ]; then
                local row=$(((ry - 38) / 36))
                if [ "$row" -ge 0 ] && [ "$row" -lt "${#SW_IDS[@]}" ]; then
                    local next_st="on"
                    if [ "${SW_ENABLED[$row]}" = "true" ]; then next_st="off"; fi
                    APPSTORE_LOCK_HELD=0 /bin/bash "$CTL_SCRIPT" switch-toggle "${SW_IDS[$row]}" "$next_st" >/dev/null 2>&1 8>&- 7>&- &
                    sleep 0.3
                    refresh_state_and_pill
                    render_switch_popover
                fi
            fi
        elif [ "$POP_MODE" = "item" ] && [ -n "$POP_TARGET" ]; then
            if [ "$ry" -ge $((POP_H - 48)) ]; then
                if [ "$rx" -lt 140 ]; then
                    APPSTORE_LOCK_HELD=0 /bin/bash "$CTL_SCRIPT" statusbar-action "$POP_TARGET" toggle >/dev/null 2>&1 8>&- 7>&- &
                    close_popover
                elif [ "$rx" -lt 275 ]; then
                    APPSTORE_LOCK_HELD=0 /bin/bash "$CTL_SCRIPT" capsule-visibility "$POP_TARGET" hide >/dev/null 2>&1 8>&- 7>&- &
                    close_popover
                else
                    close_popover
                fi
            fi
        fi
        return 0
    fi

    # Tap outside popover closes it
    if [ "$POP_OPEN" -eq 1 ]; then
        close_popover
    fi
}

echo "[plaidbox-verity-statusbar v${APPSTORE_VER}] starting unconfined GStreamer ximagesink X11 overlay (${SCR_W}x${SCR_H}, pid=$$)" >&2
start_touch_listener
refresh_state_and_pill

# Open touch FIFO O_RDWR if created so read -t never sees EOF
HAS_TOUCH_FD=0
if [ -p "$TOUCH_FIFO" ]; then
    exec 7<>"$TOUCH_FIFO"
    HAS_TOUCH_FD=1
fi

while true; do
    if [ "$HAS_TOUCH_FD" -eq 1 ]; then
        tx="" ty=""
        if read -t 1 -u 7 tx ty 2>/dev/null; then
            case "$tx" in ''|*[!0-9]*) ;; *)
                case "$ty" in ''|*[!0-9]*) ;; *) handle_tap "$tx" "$ty" ;; esac
            ;; esac
        fi
    else
        sleep 1
    fi
    refresh_state_and_pill
done
