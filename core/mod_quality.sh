#!/bin/bash
# ==========================================================
# IP-Sentinel: 深海声呐 (IP 质量全维异步检测模块)
# 核心功能: 多出口/双栈精准路由、第三方 API 容灾获取、流媒体解锁链路剖析
# ==========================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-/opt/ip_sentinel/config.conf}"
[ ! -f "$CONFIG_FILE" ] && exit 1
source "$CONFIG_FILE"
INSTALL_DIR="${INSTALL_DIR:-/opt/ip_sentinel}"

if [ -f "${SCRIPT_DIR}/net_bind.sh" ]; then
    source "${SCRIPT_DIR}/net_bind.sh"
elif [ -f "${INSTALL_DIR}/core/net_bind.sh" ]; then
    source "${INSTALL_DIR}/core/net_bind.sh"
else
    echo "缺少网络绑定引擎 net_bind.sh！退出执行。"
    exit 1
fi

# --- [环境预载] 若宿主环境未注入日志函数，则启动 Fallback 接管 ---
if ! type log >/dev/null 2>&1; then
    log() {
        local local_ver="${AGENT_VERSION:-未知}"
        local install_root="${INSTALL_DIR:-/opt/ip_sentinel}"
        mkdir -p "${install_root}/logs"
        local core_msg=$(printf "[v%-5s] [%-5s] [%-7s] [%s] %s" "$local_ver" "$2" "$1" "$REGION_CODE" "$3")
        echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] $core_msg" >> "${install_root}/logs/sentinel.log"
        if command -v logger >/dev/null 2>&1; then
            logger -t ip-sentinel "$core_msg"
        else
            echo "$core_msg"
        fi
    }
fi

# [v4.x] 统一出网构建器（DoH 绕行 + 源 IP 锁定），缺失时走下方各分支的内联兜底
if [ -f "${INSTALL_DIR}/core/net_common.sh" ]; then
    source "${INSTALL_DIR}/core/net_common.sh"
fi

# ==========================================================
# 0. Multi-IP pool: pick a random IP for this probe session
# ==========================================================
if [[ -n "$MULTI_IP_MODE" ]] || [[ -n "$NETNS_NAME" ]]; then
    # [快速声呐] fast 模式下沿用外部注入的 BIND_IP，避免 section 0 重选覆盖调用方指定的 IP
    if [[ "${QC_MODE}" == "fast" && -n "$BIND_IP" ]]; then
        :
    else
        _QUALITY_POOL=()
        _QP_IFACE="${NETNS_IFACE:-veth0}"
        if ! ip link show "$_QP_IFACE" >/dev/null 2>&1; then
            _QP_IFACE=$(ip -o link show up 2>/dev/null | awk -F'[ :]+' '$2 != "lo" {print $2; exit}')
        fi
        if [[ -n "$_QP_IFACE" ]]; then
            _QP_PROTO="${IP_POOL_PROTO}"
            if [[ -z "$_QP_PROTO" || "$_QP_PROTO" == *"4"* ]]; then
                while IFS= read -r _a; do [[ -n "$_a" ]] && _QUALITY_POOL+=("$_a"); done < <(
                    ip -4 addr show dev "$_QP_IFACE" 2>/dev/null | awk '/inet /{split($2,a,"/"); print a[1]}')
            fi
            if [[ -z "$_QP_PROTO" || "$_QP_PROTO" == *"6"* ]]; then
                while IFS= read -r _a; do [[ -n "$_a" ]] && _QUALITY_POOL+=("$_a"); done < <(
                    ip -6 addr show dev "$_QP_IFACE" scope global 2>/dev/null | awk '/inet6 /{split($2,a,"/"); print a[1]}')
            fi
            if [[ -n "$IP_POOL_FILTER" ]] && [ ${#_QUALITY_POOL[@]} -gt 0 ]; then
                _QP_FILTERED=()
                while IFS= read -r _a; do [[ -n "$_a" ]] && _QP_FILTERED+=("$_a"); done < <(
                    printf '%s\n' "${_QUALITY_POOL[@]}" | python3 -c "
import ipaddress, sys
nets = [ipaddress.ip_network(c.strip(), strict=False) for c in sys.argv[1].split(',') if c.strip()]
for line in sys.stdin:
    s = line.strip()
    if not s: continue
    try:
        if any(ipaddress.ip_address(s) in n for n in nets): print(s)
    except ValueError: pass
" "$IP_POOL_FILTER")
                _QUALITY_POOL=("${_QP_FILTERED[@]}")
            fi
            if [ ${#_QUALITY_POOL[@]} -gt 0 ]; then
                _QP_IDX=$((RANDOM % ${#_QUALITY_POOL[@]}))
                _QP_SELECTED="${_QUALITY_POOL[$_QP_IDX]}"
                if [[ "$_QP_SELECTED" == *":"* ]]; then
                    PUBLIC_IP="[${_QP_SELECTED}]"
                    BIND_IP="[${_QP_SELECTED}]"
                    IP_PREF="6"
                else
                    PUBLIC_IP="$_QP_SELECTED"
                    BIND_IP="$_QP_SELECTED"
                    IP_PREF="4"
                fi
                # net_list_targets prefers BIND_TARGETS (the node's primary slot);
                # clear it so the deep probe below runs on the pool IP just picked.
                BIND_TARGETS=""
            fi
        fi
    fi
fi

# ==========================================================
# [快速声呐] QC_MODE=fast: 轻量三核送中探测 (Jump / YT Premium / YT Music)
# 任一核心命中 CN 即判定送中。纯本地日志，不发 TG、不落趋势库。
# ==========================================================
if [[ "${QC_MODE}" == "fast" ]]; then
    PROBE_UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    FAST_BIND_ARGS=()
    DYNAMIC_IP_PREF="-${IP_PREF:-4}"
    if declare -f sentinel_net_init >/dev/null 2>&1; then
        sentinel_net_init
        FAST_BIND_ARGS=("${CURL_BIND_ARGS[@]}")
    else
        if [[ -n "$BIND_IP" ]]; then
            # curl --interface 不接受带方括号的 IPv6，必须剥离后绑定；
            # 若出口 IP 已漂移丢失，则降级为系统默认路由出网（与 mod_google 防线一致）。
            RAW_BIND_IP=$(echo "$BIND_IP" | tr -d '[]')
            if ip addr show 2>/dev/null | grep -Fqw "$RAW_BIND_IP"; then
                FAST_BIND_ARGS=(--interface "$RAW_BIND_IP")
            fi
        fi
    fi

    # [HTML 兜底] net_common.sh 缺失、或 sw.js_data 版式变更时退回整页正则提取。
    extract_yt_gl() {
        grep -Eo '"(contentRegion|countryCode|INNERTUBE_CONTEXT_GL|GL)":"[A-Za-z]{2}"' | head -n 1 | cut -d'"' -f4 | tr 'a-z' 'A-Z'
    }

    yt_html_probe() {
        local html
        html=$(curl "${FAST_BIND_ARGS[@]}" "$DYNAMIC_IP_PREF" -m 12 -s -L --compressed -A "$PROBE_UA" "$1")
        if [[ "$html" == *"www.google.cn"* ]]; then
            echo "CN"
        else
            printf '%s' "$html" | extract_yt_gl
        fi
    }

    log "Quality" "START" "========== 唤醒快速声呐 [区域: $REGION_NAME] =========="
    log "Quality" "INFO " "当前出网 IP: ${BIND_IP:-${PUBLIC_IP:-Unknown}}"

    # 核心 1: URL 跳转探测
    JUMP_GL=""
    JUMP_HDR=$(curl "${FAST_BIND_ARGS[@]}" "$DYNAMIC_IP_PREF" -m 10 -sI "http://www.google.com/")
    JUMP_LOC=$(echo "$JUMP_HDR" | grep -i "^location:" | tr -d '\r\n')
    if [ -z "$JUMP_LOC" ]; then
        JUMP_GL=""
    elif [[ "$JUMP_LOC" == *".google.cn"* ]] || [[ "$JUMP_LOC" == *"gl=CN"* ]]; then
        JUMP_GL="CN"
    elif [[ "$JUMP_LOC" == *"gl="* ]]; then
        JUMP_GL=$(echo "$JUMP_LOC" | grep -o 'gl=[A-Za-z]\{2\}' | head -n 1 | cut -d'=' -f2 | tr 'a-z' 'A-Z')
    else
        JUMP_DOMAIN=$(echo "$JUMP_LOC" | grep -o 'google\.[a-z\.]*' | head -n 1 | sed 's/google\.//')
        case "$JUMP_DOMAIN" in
            "com") JUMP_GL="US" ;;
            "com.hk") JUMP_GL="HK" ;;
            "com.tw") JUMP_GL="TW" ;;
            "co.jp") JUMP_GL="JP" ;;
            "co.uk") JUMP_GL="GB" ;;
            "co.kr") JUMP_GL="KR" ;;
            "co.in") JUMP_GL="IN" ;;
            "co.id") JUMP_GL="ID" ;;
            "co.th") JUMP_GL="TH" ;;
            "com.sg") JUMP_GL="SG" ;;
            "com.my") JUMP_GL="MY" ;;
            "com.au") JUMP_GL="AU" ;;
            "com.br") JUMP_GL="BR" ;;
            "com.mx") JUMP_GL="MX" ;;
            "com.ar") JUMP_GL="AR" ;;
            "co.za") JUMP_GL="ZA" ;;
            "cn") JUMP_GL="CN" ;;
            "")
                JUMP_GL=""
                ;;
            *)
                LAST_EXT=$(echo "$JUMP_DOMAIN" | awk -F'.' '{print $NF}' | tr 'a-z' 'A-Z')
                if [ ${#LAST_EXT} -eq 2 ]; then
                    JUMP_GL="$LAST_EXT"
                else
                    JUMP_GL="US"
                fi
                ;;
        esac
    fi

    # 核心 2 / 3: YouTube 区域锁嗅探 (sw.js_data 优先，HTML 兜底)
    YT_EGRESS_IP=""

    if declare -f sentinel_yt_probe >/dev/null 2>&1 && sentinel_yt_probe "www.youtube.com"; then
        YT_PR_GL="$SENTINEL_YT_GL"
        YT_EGRESS_IP="$SENTINEL_YT_IP"
    else
        YT_PR_GL=$(yt_html_probe "https://www.youtube.com/premium")
    fi

    if declare -f sentinel_yt_probe >/dev/null 2>&1 && sentinel_yt_probe "music.youtube.com"; then
        YT_MU_GL="$SENTINEL_YT_GL"
        [ -n "$YT_EGRESS_IP" ] || YT_EGRESS_IP="$SENTINEL_YT_IP"
    else
        YT_MU_GL=$(yt_html_probe "https://music.youtube.com/")
    fi

    # [出口校验] 绑定地址 vs Google 实际观测到的地址
    declare -f sentinel_check_egress >/dev/null 2>&1 && sentinel_check_egress \
        "$(echo "${BIND_IP:-${PUBLIC_IP}}" | tr -d '[]')" "$YT_EGRESS_IP"

    # [终极审判] 任一核心命中 CN 即判定送中
    IS_CN=0
    VALID_PROBES=0
    for val in "$JUMP_GL" "$YT_PR_GL" "$YT_MU_GL"; do
        if [ -n "$val" ]; then
            ((VALID_PROBES++))
            [ "$val" == "CN" ] && IS_CN=1
        fi
    done

    if [ $VALID_PROBES -eq 0 ]; then
        FAST_STATUS="⚠️ 探针失效 (三核全部熔断，可能遭严重风控拦截)"
        FAST_VERDICT="BLIND"
    elif [ $IS_CN -eq 1 ]; then
        FAST_STATUS="❌ 快速声呐判定 IP 已被中国大陆锁定 (送中)！"
        FAST_VERDICT="CN"
    else
        FAST_STATUS="✅ 区域正常 (Jump: ${JUMP_GL:-无} | Prem: ${YT_PR_GL:-无} | Music: ${YT_MU_GL:-无})"
        FAST_VERDICT="OK"
    fi

    log "Quality" "SCORE" "自检结论: $FAST_STATUS"

    # [态势归档] 写入结构化事件流, 供池级日报做 per-IP / per-CIDR 归因
    declare -f sentinel_event >/dev/null 2>&1 && sentinel_event \
        "$(echo "${BIND_IP:-${PUBLIC_IP:-unknown}}" | tr -d '[]')" "fastqc" "$FAST_VERDICT" \
        "jump=${JUMP_GL:-x},pr=${YT_PR_GL:-x},mu=${YT_MU_GL:-x}"

    log "Quality" "END  " "========== 快速声呐结束，释放进程 =========="
    exit 0
fi

# ----------------------------------------------------------
# 1. 智能拉取探针引擎 (防 RCE 与文件防伪校验，多出口共享一次下载)
# ----------------------------------------------------------
PROBE_SCRIPT="${INSTALL_DIR}/core/ip_probe.sh"

# [完整性校验] 验证本地残留脚本是否损坏 (防止因被墙或拦截导致本地缓存了无效的 HTML 报错页)
if [ -f "$PROBE_SCRIPT" ] && ! grep -q "xykt" "$PROBE_SCRIPT" 2>/dev/null; then
    rm -f "$PROBE_SCRIPT"
fi

if [ ! -s "$PROBE_SCRIPT" ]; then
    # [首选防线] 严格遵守从官方主干拉取，捍卫纯净底线
    curl -sL -m 10 "https://raw.githubusercontent.com/xykt/IPQuality/main/ip.sh" -o "$PROBE_SCRIPT" 2>/dev/null

    # [文件防伪校验] 剔除因解析失效返回的污染文本，并降级至双栈 CDN 节点兜底
    if ! grep -q "xykt" "$PROBE_SCRIPT" 2>/dev/null; then
        rm -f "$PROBE_SCRIPT" 2>/dev/null
        curl -sL -m 15 "https://IP.Check.Place" -o "$PROBE_SCRIPT" 2>/dev/null
    fi
    chmod +x "$PROBE_SCRIPT" 2>/dev/null
fi

# ----------------------------------------------------------
# 2. 极速预检与辅助解析函数
# ----------------------------------------------------------
preflight_check() {
    local curl_args=("-s" "-m" "4")
    local i next
    for ((i=1; i<=$#; i++)); do
        if [[ "${!i}" == "-i" ]]; then
            next=$((i + 1))
            curl_args+=("--interface" "${!next}")
        elif [[ "${!i}" == "-4" ]]; then
            curl_args+=("-4")
        elif [[ "${!i}" == "-6" ]]; then
            curl_args+=("-6")
        fi
    done
    curl "${curl_args[@]}" "https://www.cloudflare.com/cdn-cgi/trace" >/dev/null 2>&1
    return $?
}

parse_media() {
    local json_data="$1"
    local svc="$2"
    local status reg type
    status=$(echo "$json_data" | jq -r ".Media.${svc}.Status // \"未知\"" 2>/dev/null)
    reg=$(echo "$json_data" | jq -r ".Media.${svc}.Region // \"\"" 2>/dev/null)
    type=$(echo "$json_data" | jq -r ".Media.${svc}.Type // \"\"" 2>/dev/null)

    if [[ "$status" == *"解锁"* ]]; then
        echo "🟢 ${reg} (${type})"
    elif [[ "$status" == *"仅"* ]] || [[ "$status" == *"机房"* ]] || [[ "$status" == *"待支持"* ]]; then
        echo "🟡 ${status} ${reg}"
    elif [[ "$status" == *"屏蔽"* ]] || [[ "$status" == *"失败"* ]] || [[ "$status" == *"中国"* ]] || [[ "$status" == *"禁"* ]]; then
        echo "🔴 ${status}"
    else
        echo "⚪ ${status}"
    fi
}

send_quality_error() {
    local slot_title="$1"
    local target_ip_disp="$2"
    local reason="$3"
    curl -s -X POST "${TG_API_URL}" \
        -d "chat_id=${CHAT_ID}" \
        -d "parse_mode=Markdown" \
        -d "text=❌ *深海声呐探测失败*
📍 节点：\`${slot_title}\`
🌐 锁定IP：\`${target_ip_disp}\`
⚠️ *${reason}*" >/dev/null
}

# ----------------------------------------------------------
# 3. 单出口实弹打靶与情报萃取
# ----------------------------------------------------------
run_quality_for_target() {
    local spec="$1"
    local idx="$2"
    local total="$3"

    local allow_fallback="true"
    [ "$total" -gt 1 ] && allow_fallback="false"

    local slot_title="${NODE_ALIAS:-${NODE_NAME:-Unknown}}"
    net_parse_target "$spec"
    if [ "$total" -gt 1 ]; then
        slot_title="${slot_title} [IPv${NET_TARGET_PROTO} ${idx}/${total} | ${NET_TARGET_IFACE}]"
    fi

    if ! net_build_curl_args "$spec" "$allow_fallback"; then
        send_quality_error "$slot_title" "${NET_TARGET_PUBLIC}" "${NET_BIND_REASON}"
        return 1
    fi

    local PROBE_ARGS=("-y" "-j" "-f")
    if [ "$NET_BIND_STATUS" == "ok" ]; then
        if [[ "$NET_TARGET_BIND_SRC" == dev:* ]]; then
            PROBE_ARGS+=("-i" "${NET_TARGET_BIND_SRC#dev:}")
        elif [ -n "$NET_TARGET_BIND_SRC" ] && [ "$NET_TARGET_BIND_SRC" != "auto" ]; then
            PROBE_ARGS+=("-i" "$NET_TARGET_BIND_SRC")
        fi
    fi
    PROBE_ARGS+=("-${NET_TARGET_PROTO}")

    # [寻路雷达] 单出口沿用三级阶梯容灾；多出口严格锁定协议/绑定源，避免跨 IP 误报
    local FINAL_ARGS=()
    if preflight_check "${PROBE_ARGS[@]}"; then
        FINAL_ARGS=("${PROBE_ARGS[@]}")
    elif [ "$total" -eq 1 ]; then
        local FALLBACK_ARGS=("-y" "-j" "-f" "-${NET_TARGET_PROTO}")
        if preflight_check "${FALLBACK_ARGS[@]}"; then
            FINAL_ARGS=("${FALLBACK_ARGS[@]}")
        else
            FINAL_ARGS=("-y" "-j" "-f")
        fi
    else
        send_quality_error "$slot_title" "${NET_TARGET_PUBLIC}" "该绑定出口链路预检超时 (IPv${NET_TARGET_PROTO} / ${NET_TARGET_BIND_SRC})，为避免串测其他 IP 已跳过本次探测。"
        return 1
    fi

    local RAW_OUTPUT JSON_DATA ESC IP_ADDR
    # [DoH 绕行] 按本出口协议族选定 DoH 端点，经 CURL_HOME/.curlrc 注入第三方探针，绕开系统 DNS
    local SENTINEL_CURL_HOME=""
    if declare -f sentinel_net_init >/dev/null 2>&1; then
        sentinel_net_init
        SENTINEL_CURL_HOME=$(sentinel_make_doh_curlrc)
    fi
    if [ -n "$SENTINEL_CURL_HOME" ]; then
        RAW_OUTPUT=$(CURL_HOME="$SENTINEL_CURL_HOME" timeout 300 bash "$PROBE_SCRIPT" "${FINAL_ARGS[@]}" 2>/dev/null)
        sentinel_rm_doh_curlrc "$SENTINEL_CURL_HOME"
    else
        RAW_OUTPUT=$(timeout 300 bash "$PROBE_SCRIPT" "${FINAL_ARGS[@]}" 2>/dev/null)
    fi
    JSON_DATA="{${RAW_OUTPUT#*\{}"
    ESC=$(printf '\033')
    JSON_DATA=$(printf "%s" "$JSON_DATA" | sed -e "s/${ESC}\[[0-9;]*[a-zA-Z]//g" -e "s/${ESC}[0-9;]*[a-zA-Z]//g" -e "s/x1b\\[[0-9;]*[a-zA-Z]//g" -e "s/x1b[0-9;]*[a-zA-Z]//g")
    IP_ADDR=$(echo "$JSON_DATA" | jq -r '.Head.IP // empty' 2>/dev/null)

    if [ -z "$IP_ADDR" ]; then
        send_quality_error "$slot_title" "${NET_TARGET_PUBLIC}" "未收到有效回波。检测源超时或数据解析受阻。"
        return 1
    fi

    local ASN ORG CITY COUNTRY IP_TYPE USAGE_TYPE
    ASN=$(echo "$JSON_DATA" | jq -r '.Info.ASN // "Unknown"' 2>/dev/null)
    ORG=$(echo "$JSON_DATA" | jq -r '.Info.Organization // "Unknown"' 2>/dev/null)
    CITY=$(echo "$JSON_DATA" | jq -r '.Info.City.Name // "Unknown"' 2>/dev/null)
    COUNTRY=$(echo "$JSON_DATA" | jq -r '.Info.Region.Name // "Unknown"' 2>/dev/null)
    IP_TYPE=$(echo "$JSON_DATA" | jq -r '.Info.Type // "未知属性"' 2>/dev/null)
    USAGE_TYPE=$(echo "$JSON_DATA" | jq -r '.Type.Usage.IPinfo // "未知场景"' 2>/dev/null)

    local SCAM_SCORE ABUSE_SCORE IPQS_SCORE IP2L_SCORE FRAUD_RISK
    SCAM_SCORE=$(echo "$JSON_DATA" | jq -r '.Score.SCAMALYTICS // "0"' 2>/dev/null)
    ABUSE_SCORE=$(echo "$JSON_DATA" | jq -r '.Score.AbuseIPDB // "0"' 2>/dev/null)
    IPQS_SCORE=$(echo "$JSON_DATA" | jq -r '.Score.IPQS // "0"' 2>/dev/null)
    IP2L_SCORE=$(echo "$JSON_DATA" | jq -r '.Score.IP2LOCATION // "0"' 2>/dev/null)
    FRAUD_RISK=$(echo "$JSON_DATA" | jq -r '.Score.ipapi // "0%"' 2>/dev/null)

    [ "$SCAM_SCORE" == "null" ] || [ -z "$SCAM_SCORE" ] && SCAM_SCORE="N/A"
    [ "$ABUSE_SCORE" == "null" ] || [ -z "$ABUSE_SCORE" ] && ABUSE_SCORE="N/A"
    [ "$IPQS_SCORE" == "null" ] || [ -z "$IPQS_SCORE" ] && IPQS_SCORE="N/A"
    [ "$IP2L_SCORE" == "null" ] || [ -z "$IP2L_SCORE" ] && IP2L_SCORE="N/A"
    [ "$FRAUD_RISK" == "null" ] || [ -z "$FRAUD_RISK" ] && FRAUD_RISK="N/A"

    local IS_PROXY="🟢 干净"
    if echo "$JSON_DATA" | jq -e '.Factor.Proxy | to_entries | any(.value == true)' >/dev/null 2>&1 || \
       echo "$JSON_DATA" | jq -e '.Factor.VPN | to_entries | any(.value == true)' >/dev/null 2>&1; then
        IS_PROXY="🟡 疑似代理/VPN"
    fi

    local NF_STAT YT_STAT DP_STAT TK_STAT GPT_STAT APV_STAT
    NF_STAT=$(parse_media "$JSON_DATA" "Netflix")
    YT_STAT=$(parse_media "$JSON_DATA" "Youtube")
    DP_STAT=$(parse_media "$JSON_DATA" "DisneyPlus")
    TK_STAT=$(parse_media "$JSON_DATA" "TikTok")
    GPT_STAT=$(parse_media "$JSON_DATA" "ChatGPT")
    APV_STAT=$(parse_media "$JSON_DATA" "AmazonPrimeVideo")

    local RAW_NF_STAT RAW_YT_REG RAW_YT_STAT
    RAW_NF_STAT=$(echo "$JSON_DATA" | jq -r '.Media.Netflix.Status // "Unknown"' 2>/dev/null)
    RAW_YT_REG=$(echo "$JSON_DATA" | jq -r '.Media.Youtube.Region // ""' 2>/dev/null)
    RAW_YT_STAT=$(echo "$JSON_DATA" | jq -r '.Media.Youtube.Status // "Unknown"' 2>/dev/null)

    local PORT25 P25_TEXT DNS_BLACK DNS_MARK
    PORT25=$(echo "$JSON_DATA" | jq -r '.Mail.Port25 // "false"' 2>/dev/null)
    [ "$PORT25" == "true" ] && P25_TEXT="✅ 畅通" || P25_TEXT="❌ 封堵"
    DNS_BLACK=$(echo "$JSON_DATA" | jq -r '.Mail.DNSBlacklist.Blacklisted // "0"' 2>/dev/null)
    DNS_MARK=$(echo "$JSON_DATA" | jq -r '.Mail.DNSBlacklist.Marked // "0"' 2>/dev/null)

    local WARNING_MSG=""
    if [[ "$RAW_YT_REG" == "CN" ]] || [[ "$RAW_YT_STAT" == *"中国"* ]]; then
        WARNING_MSG=$'\n🚨 **[高危] 该节点已被 Google 判定为中国大陆 (送中)！**\n'
    fi

    local LOCAL_VER="${AGENT_VERSION:-未知}"
    local CURRENT_TIME
    CURRENT_TIME=$(date -u "+%Y-%m-%d %H:%M:%S UTC")

    local LINK_IP
    if [[ "$IP_ADDR" != *"*"* ]]; then
        LINK_IP=$(net_strip_ip "$IP_ADDR")
    elif [ -n "$NET_TARGET_PUBLIC_RAW" ] && [ "$NET_TARGET_PUBLIC_RAW" != "auto" ] && [[ "$NET_TARGET_PUBLIC_RAW" != dev:* ]]; then
        LINK_IP="$NET_TARGET_PUBLIC_RAW"
    else
        LINK_IP=$(net_strip_ip "${PUBLIC_IP:-$IP_ADDR}")
    fi

    local REPORT="🎯 *IP-Sentinel 深海声呐报告*
📍 节点：\`${slot_title}\`
🌐 地址：\`${IP_ADDR}\`${WARNING_MSG}

*🏢 物理身份与网络属性*
\`AS${ASN}\` | \`${ORG}\`
**定位:** \`${COUNTRY} - ${CITY}\`
**属性:** \`${IP_TYPE}\` | \`${USAGE_TYPE}\`
**探针:** ${IS_PROXY}

*🛡️ 欺诈雷达 (0为最优)*
• **Scamalytics:** \`${SCAM_SCORE}/100\`
• **AbuseIPDB:** \`${ABUSE_SCORE}/100\`
• **IPQS:** \`${IPQS_SCORE}/100\`
• **IP2Location:** \`${IP2L_SCORE}/100\`
• **IPAPI 风险率:** \`${FRAUD_RISK}\`

*🎬 核心业务解锁*
• **YouTube:** ${YT_STAT}
• **Netflix:** ${NF_STAT}
• **Disney+:** ${DP_STAT}
• **PrimeVideo:** ${APV_STAT}
• **TikTok:** ${TK_STAT}
• **ChatGPT:** ${GPT_STAT}

*✉️ 邮局与污染度*
• **25 端口出站:** ${P25_TEXT}
• **DNS 污染库:** 严重 \`${DNS_BLACK}\` | 轻微 \`${DNS_MARK}\`

_👉 [🔍 详细信用图谱直达 (Scamalytics)](https://scamalytics.com/ip/${LINK_IP})_

⏱️ \`${CURRENT_TIME}\` | ⚙️ \`v${LOCAL_VER}\`"

    local SAFE_SCAM_SCORE RAW_GOOG_STAT RAW_GPT_STAT S_GOOG S_NF S_GPT CB_DATA JSON_PAYLOAD
    SAFE_SCAM_SCORE=$(echo "$SCAM_SCORE" | tr -cd '0-9')
    [ -z "$SAFE_SCAM_SCORE" ] && SAFE_SCAM_SCORE="0"

    RAW_GOOG_STAT="${RAW_YT_REG:-$RAW_YT_STAT}"
    [ -z "$RAW_GOOG_STAT" ] && RAW_GOOG_STAT="未知"
    RAW_GPT_STAT=$(echo "$JSON_DATA" | jq -r '.Media.ChatGPT.Status // "未知"' 2>/dev/null)

    S_GOOG=$(echo "$RAW_GOOG_STAT" | tr -d '\n\r ')
    S_NF=$(echo "$RAW_NF_STAT" | tr -d '\n\r ')
    S_GPT=$(echo "$RAW_GPT_STAT" | tr -d '\n\r ')
    CB_DATA="svq|${NODE_NAME}|${SAFE_SCAM_SCORE}|${S_GOOG}|${S_NF}|${S_GPT}"

    JSON_PAYLOAD=$(jq -n \
      --arg cid "$CHAT_ID" \
      --arg txt "$REPORT" \
      --arg cb "$CB_DATA" \
      --arg cb_manage "manage:${NODE_NAME}" \
      '{
        chat_id: $cid,
        text: $txt,
        parse_mode: "Markdown",
        disable_web_page_preview: true,
        reply_markup: {
          inline_keyboard: [
            [{text: "📥 将本次体检录入趋势库", callback_data: $cb}],
            [{text: "⚙️ 调出该节点控制台", callback_data: $cb_manage}]
          ]
        }
      }')

    curl -s -X POST "${TG_API_URL}" -H "Content-Type: application/json" -d "$JSON_PAYLOAD" >/dev/null
}

# ==========================================================
# 4. 顺序遍历全部绑定出口 (规避第三方探针临时文件并发冲突，并即时回传卡片)
# ==========================================================
TARGET_LIST=()
mapfile -t TARGET_LIST < <(net_list_targets)
TOTAL_TARGETS=${#TARGET_LIST[@]}
[ "$TOTAL_TARGETS" -eq 0 ] && exit 1

idx=0
for spec in "${TARGET_LIST[@]}"; do
    idx=$((idx + 1))
    run_quality_for_target "$spec" "$idx" "$TOTAL_TARGETS"
done
