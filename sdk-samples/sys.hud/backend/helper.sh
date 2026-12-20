#!/bin/bash
# sys.hud helper — Cycles top-bar capsule visual style on popover tap
set -euo pipefail

DATA_DIR="/opt/games/var/Plugin.sys.hud"
CFG_FILE="$DATA_DIR/style.json"
mkdir -p "$DATA_DIR"
[ -f "$CFG_FILE" ] || printf '{"theme":"auto","display_mode":"full","label":"CPU","radius":16}\n' > "$CFG_FILE"

CMD="${1:-status}"
case "$CMD" in
    statusbar-toggle|toggle)
        cur_t="$(jq -r '.theme // "auto"' "$CFG_FILE")"
        cur_m="$(jq -r '.display_mode // "full"' "$CFG_FILE")"
        nxt_t="auto"; nxt_m="full"
        if [ "$cur_t" = "auto" ] && [ "$cur_m" = "full" ]; then nxt_t="frameless"; nxt_m="full"
        elif [ "$cur_t" = "frameless" ]; then nxt_t="dark_glass"; nxt_m="full"
        elif [ "$cur_t" = "dark_glass" ]; then nxt_t="auto"; nxt_m="compact"
        else nxt_t="auto"; nxt_m="full"; fi
        tmp="${CFG_FILE}.tmp.$$"
        jq --arg t "$nxt_t" --arg m "$nxt_m" '.theme = $t | .display_mode = $m' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        jq -n --arg t "$nxt_t" --arg m "$nxt_m" '{ok:true, theme:$t, display_mode:$m}'
        ;;
    *)
        cat "$CFG_FILE"
        ;;
esac
