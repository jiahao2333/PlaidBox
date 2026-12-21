#!/bin/bash
# PlaidBox LAN-Drop Pairing Handler on :49510 (v2.8.6, Pure dm-verity Stock Binaries)
# Invoked by socat TCP-LISTEN:49510,bind=0.0.0.0,reuseaddr,fork when pairing session is active.

set -uo pipefail
export LANG=C LC_ALL=C
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
CTL_SCRIPT="$STORE_DIR/bin/appstore-ctl.sh"
RUN_DIR="/run/appstore"
PAIR_SESSION_FILE="$RUN_DIR/pair_session.json"
PAIR_PENDING_FILE="$RUN_DIR/pair_pending.json"
PAIR_UPLOAD_PATH="$RUN_DIR/pair-upload.tpkg.tar.gz"
MAX_UPLOAD_BYTES=33554432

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
            if /bin/cat -- "${files[0]}" | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
        else
            if { for f in "${files[@]}"; do /bin/cat -- "$f"; printf '\n'; done; } | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
        fi
    elif [ "$has_null_in" -eq 1 ]; then
        if printf '' | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
    else
        if /bin/cat | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
    fi
    return "$rc"
}

TMP_REQ=""
TMP_OUT=""
cleanup() {
    [ -n "$TMP_REQ" ] && rm -f "$TMP_REQ" 2>/dev/null || true
    [ -n "$TMP_OUT" ] && rm -f "$TMP_OUT" 2>/dev/null || true
}
trap cleanup EXIT

send_http_file() {
    local code="$1" text="$2" ctype="$3" bfile="$4"
    local blen
    blen="$(wc -c < "$bfile" 2>/dev/null | tr -d ' \r\n')"
    [ -n "$blen" ] || blen=0
    printf 'HTTP/1.1 %s %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, X-Filename, X-Client-SHA256\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n' \
        "$code" "$text" "$ctype" "$blen"
    if [ "$blen" -gt 0 ]; then /bin/cat "$bfile"; fi
}

send_http_json() {
    local code="$1" text="$2" payload="$3"
    TMP_OUT="${TMP_OUT:-$(mktemp "$RUN_DIR/pout.XXXXXX")}"
    printf '%s' "$payload" > "$TMP_OUT"
    send_http_file "$code" "$text" "application/json" "$TMP_OUT"
}

IFS=$' \t\r\n' read -r method raw_path proto || exit 0
clen=0 xfname="upload.tpkg.tar.gz" xsha=""
while IFS= read -r line; do
    line="${line%$'\r'}"
    if [ -z "$line" ]; then break; fi
    case "$line" in
        [Cc][Oo][Nn][Tt][Ee][Nn][Tt]-[Ll][Ee][Nn][Gg][Tt][Hh]:*)
            v="$(printf '%s' "${line#*:}" | tr -dc '0-9')"
            if [ -n "$v" ]; then clen="$v"; fi
            ;;
        [Xx]-[Ff][Ii][Ll][Ee][Nn][Aa][Mm][Ee]:*)
            v="$(printf '%s' "${line#*:}" | sed 's/^[ \t]*//' | tr -c 'A-Za-z0-9._-' '_')"
            if [ -n "$v" ]; then xfname="${v:0:120}"; fi
            ;;
        [Xx]-[Cc][Ll][Ii][Ee][Nn][Tt]-[Ss][Hh][Aa]256:*)
            v="$(printf '%s' "${line#*:}" | tr '[:upper:]' '[:lower:]' | tr -dc '0-9a-f')"
            if [ "${#v}" -eq 64 ]; then xsha="$v"; fi
            ;;
    esac
done

if [ "$method" = "OPTIONS" ]; then
    printf 'HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, X-Filename, X-Client-SHA256\r\nConnection: close\r\n\r\n'
    exit 0
fi

# Extract query parameter t=...
qs=""
case "$raw_path" in *\?*) qs="${raw_path#*\?}" ;; esac
tok=""
IFS='&' read -ra qparts <<< "$qs"
for qp in "${qparts[@]}"; do
    case "$qp" in t=*) tok="${qp#t=}"; break ;; esac
done

now="$(date +%s)"
if [ ! -s "$PAIR_SESSION_FILE" ]; then
    send_http_json 403 "Forbidden" '{"ok":false,"message":"配对令牌无效或已过期，请在车机重新开启扫码配对"}'
    exit 0
fi
exp_tok="$(jq -r '.token // ""' "$PAIR_SESSION_FILE" 2>/dev/null || true)"
exp_ts="$(jq -r '.expiry // 0' "$PAIR_SESSION_FILE" 2>/dev/null || echo 0)"
if [ -z "$tok" ] || [ "$tok" != "$exp_tok" ] || [ "$now" -ge "${exp_ts:-0}" ]; then
    send_http_json 403 "Forbidden" '{"ok":false,"message":"配对令牌无效或已过期，请在车机重新开启扫码配对"}'
    exit 0
fi

# Layer 1: Pin pairing session to first scanning phone IP
peer_ip="${SOCAT_PEERADDR:-unknown}"
bound_ip="$(jq -r '.bound_ip // ""' "$PAIR_SESSION_FILE" 2>/dev/null || true)"
if [ -z "$bound_ip" ]; then
    jq --arg ip "$peer_ip" '.bound_ip = $ip' "$PAIR_SESSION_FILE" > "${PAIR_SESSION_FILE}.tmp.$$" \
        && mv -f "${PAIR_SESSION_FILE}.tmp.$$" "$PAIR_SESSION_FILE"
elif [ "$bound_ip" != "$peer_ip" ]; then
    send_http_json 403 "Forbidden" '{"ok":false,"message":"LAN 防劫持拦截：本次配对已锁定首发手机 IP，拒绝其他局域网设备抢占"}'
    exit 0
fi

route="${raw_path%%\?*}"
if [ "$method" = "GET" ] && [ "$route" = "/pair" ]; then
    TMP_OUT="$(mktemp "$RUN_DIR/phtml.XXXXXX")"
    cat > "$TMP_OUT" <<'HTML_EOF'
<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>PlaidBox 手机扫码投送 · 内网防劫持</title><style>body{margin:0;padding:18px;background:#0a0f1d;color:#eef2ff;font-family:-apple-system,BlinkMacSystemFont,'PingFang SC',sans-serif;}.box{max-width:460px;margin:0 auto;background:#121a2f;border:1px solid rgba(255,255,255,.12);border-radius:20px;padding:20px;}h1{margin:0 0 6px;font-size:19px;}p{margin:0 0 14px;color:#94a3b8;font-size:12.5px;line-height:1.5;}label{display:block;font-size:12px;color:#cbd5e1;margin:12px 0 6px;}input[type=text],input[type=file]{width:100%;box-sizing:border-box;padding:11px;border-radius:12px;border:1px solid rgba(255,255,255,.15);background:#090d19;color:#fff;font-size:14px;}button{width:100%;margin-top:12px;padding:12px;border:none;border-radius:12px;background:linear-gradient(135deg,#3b82f6,#06b6d4);color:#fff;font-weight:700;font-size:15px;}.sep{height:1px;background:rgba(255,255,255,.1);margin:18px 0;}.sas{display:none;margin-top:14px;padding:14px;border-radius:14px;background:rgba(245,158,11,.15);border:1px solid rgba(251,191,36,.5);text-align:center;}.sas b{display:block;font-size:26px;letter-spacing:3px;color:#fcd34d;font-family:ui-monospace,monospace;margin:6px 0;}#msg{margin-top:12px;padding:12px;border-radius:12px;background:#090d19;font-size:12.5px;color:#7dd3fc;display:none;white-space:pre-wrap;line-height:1.5;}</style></head><body><div class="box"><h1>PlaidBox · 局域网安全投送</h1><p>已启用 IP 绑定 + 单次锁定 + 双屏 SAS 防掉包核验。上传后请核对下方 6 位核验码与车机屏幕一致再确认。</p><label>方式 1：粘贴自定义第三方软件源地址（index.json）</label><input id="url" type="text" placeholder="https://example.com/tesla-repo/index.json"><label>软件源备注名（可选）</label><input id="name" type="text" placeholder="例如：车友极客源"><button onclick="sendSource()">推送软件源到车机</button><div class="sep"></div><label>方式 2：上传本地离线包（.tpkg.tar.gz）</label><input id="pkg" type="file" accept=".gz,.tgz"><button onclick="sendPkg()">计算核验码并上传到车机</button><div class="sas" id="sasBox"><div>手机端双屏防篡改核验码（SAS）</div><b id="sasVal">----</b><div style="font-size:11.5px;color:#fde68a;">请确认车机屏幕显示完全一致的 6 位码后再点接收</div></div><div id="msg"></div></div><script>
const tok=new URLSearchParams(location.search).get('t')||'';const msg=document.getElementById('msg');
function show(t){msg.style.display='block';msg.textContent=t;}
function showSas(h){const c=(h.slice(0,4)+'-'+h.slice(4,6)).toUpperCase();document.getElementById('sasVal').textContent=c;document.getElementById('sasBox').style.display='block';return c;}
function sha256Hex(u8){const K=[0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2];let H=[0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19];const l=u8.length,bl=((l+9+63)&~63),b=new Uint8Array(bl);b.set(u8);b[l]=0x80;const dv=new DataView(b.buffer);dv.setUint32(bl-8,Math.floor(l/0x20000000),false);dv.setUint32(bl-4,(l<<3)>>>0,false);const w=new Uint32Array(64);const rr=(x,n)=>(x>>>n)|(x<<(32-n));for(let o=0;o<bl;o+=64){for(let i=0;i<16;i++)w[i]=dv.getUint32(o+i*4,false);for(let i=16;i<64;i++){const s0=rr(w[i-15],7)^rr(w[i-15],18)^(w[i-15]>>>3),s1=rr(w[i-2],17)^rr(w[i-2],19)^(w[i-2]>>>10);w[i]=(w[i-16]+s0+w[i-7]+s1)>>>0;}let[a,B,c,d,e,f,g,h]=H;for(let i=0;i<64;i++){const S1=rr(e,6)^rr(e,11)^rr(e,25),ch=(e&f)^(~e&g),t1=(h+S1+ch+K[i]+w[i])>>>0,S0=rr(a,2)^rr(a,13)^rr(a,22),maj=(a&B)^(a&c)^(B&c),t2=(S0+maj)>>>0;h=g;g=f;f=e;e=(d+t1)>>>0;d=c;c=B;B=a;a=(t1+t2)>>>0;}H=[H[0]+a,H[1]+B,H[2]+c,H[3]+d,H[4]+e,H[5]+f,H[6]+g,H[7]+h].map(x=>x>>>0);}return H.map(x=>x.toString(16).padStart(8,'0')).join('');}
async function sendSource(){const url=document.getElementById('url').value.trim(),name=document.getElementById('name').value.trim();if(!url){show('请填写软件源 index.json 地址');return;}const hx=sha256Hex(new TextEncoder().encode(url));showSas(hx);show('正在推送到车机并校验...');const r=await fetch('/pair/submit-source?t='+encodeURIComponent(tok),{method:'POST',headers:{'Content-Type':'application/json','X-Client-SHA256':hx},body:JSON.stringify({url,name})});const d=await r.json();show(d.ok?'已推送到车机，请核对上方 6 位码并在车屏确认！\n'+(d.message||''):('失败: '+(d.message||r.status)));}
async function sendPkg(){const f=document.getElementById('pkg').files[0];if(!f){show('请先选择一个 .tpkg.tar.gz 文件');return;}show('正在本地计算 SHA-256 防篡改核验码...');const buf=await f.arrayBuffer(),u8=new Uint8Array(buf),hx=sha256Hex(u8),sas=showSas(hx);show('正在上传 '+f.name+' ('+Math.round(f.size/1024)+' KB) · 核验码 '+sas+'...');const r=await fetch('/pair/upload-pkg?t='+encodeURIComponent(tok),{method:'POST',headers:{'Content-Type':'application/octet-stream','X-Filename':f.name,'X-Client-SHA256':hx},body:buf});const d=await r.json();show(d.ok?'上传并通过预检！请核对上方 6 位码并在车屏确认安装。\n'+(d.message||''):('拦截/失败: '+(d.message||r.status)));}
</script></body></html>
HTML_EOF
    send_http_file 200 "OK" "text/html; charset=utf-8" "$TMP_OUT"
    exit 0
fi

if [ -f "$PAIR_PENDING_FILE" ]; then
    send_http_json 409 "Conflict" '{"ok":false,"message":"车机端已有待确认的投送内容，请先在车屏确认或忽略后再投送"}'
    exit 0
fi

if [ "$method" = "POST" ] && [ "$route" = "/pair/submit-source" ]; then
    if [ "$clen" -le 0 ] || [ "$clen" -gt 16384 ]; then
        send_http_json 400 "Bad Request" '{"ok":false,"message":"invalid body size"}'
        exit 0
    fi
    TMP_REQ="$(mktemp "$RUN_DIR/preq.XXXXXX")"
    TMP_OUT="$(mktemp "$RUN_DIR/pout.XXXXXX")"
    chmod 600 "$TMP_REQ"
    head -c "$clen" > "$TMP_REQ"
    rc=0
    /bin/bash "$CTL_SCRIPT" pair-stage-source "$TMP_REQ" "$peer_ip" "$xsha" >"$TMP_OUT" 2>&1 || rc=$?
    code="200"; text="OK"
    if [ "$rc" -eq 43 ]; then code="403"; text="Forbidden"
    elif [ "$rc" -ne 0 ]; then code="400"; text="Bad Request"
    fi
    send_http_file "$code" "$text" "application/json" "$TMP_OUT"
    exit 0
fi

if [ "$method" = "POST" ] && [ "$route" = "/pair/upload-pkg" ]; then
    if [ "$clen" -le 0 ] || [ "$clen" -gt "$MAX_UPLOAD_BYTES" ]; then
        send_http_json 400 "Bad Request" '{"ok":false,"message":"package size out of range (max 32MB)"}'
        exit 0
    fi
    head -c "$clen" > "$PAIR_UPLOAD_PATH"
    chmod 600 "$PAIR_UPLOAD_PATH"
    got_sz="$(wc -c < "$PAIR_UPLOAD_PATH" 2>/dev/null | tr -d ' \r\n')"
    if [ "${got_sz:-0}" -ne "$clen" ]; then
        rm -f "$PAIR_UPLOAD_PATH"
        send_http_json 400 "Bad Request" '{"ok":false,"message":"truncated upload"}'
        exit 0
    fi
    TMP_OUT="$(mktemp "$RUN_DIR/pout.XXXXXX")"
    rc=0
    /bin/bash "$CTL_SCRIPT" pair-stage-pkg "$PAIR_UPLOAD_PATH" "$xfname" "$peer_ip" "$xsha" >"$TMP_OUT" 2>&1 || rc=$?
    code="200"; text="OK"
    if [ "$rc" -eq 43 ]; then code="403"; text="Forbidden"
    elif [ "$rc" -ne 0 ]; then code="400"; text="Bad Request"
    fi
    send_http_file "$code" "$text" "application/json" "$TMP_OUT"
    exit 0
fi

send_http_json 404 "Not Found" '{"ok":false,"message":"unknown pair route"}'
