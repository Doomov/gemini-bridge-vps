#!/usr/bin/env bash
set -euo pipefail

# Self-contained guided VPS setup for Gemini Bridge (supports curl ... | sudo bash)
# - Auto-detects existing Caddy https_port (e.g. 8443) and port 443 occupancy
# - Installs Caddy if missing (preserving existing Caddyfile)
# - Creates restricted SSH reverse-tunnel user (gb-tunnel)
# - Installs /usr/local/bin/gb-add-node for adding/managing nodes
# - Guides through adding the first node and verifies DNS + HTTPS certificate

TUNNEL_USER="gb-tunnel"
NODE_NAME=""
DOMAIN=""
REMOTE_PORT=""#!/usr/bin/env bash
set -euo pipefail

# Self-contained guided VPS setup & management for Gemini Bridge (supports curl ... | sudo bash)
# - Installs Caddy if missing (auto-detects existing https_port / port 443 occupancy)
# - Creates restricted SSH reverse-tunnel user (gb-tunnel)
# - Installs /usr/local/bin/gb-add-node and /usr/local/bin/gb-vps (list / add / edit / remove / keys / check)
# - Guides through adding the first node and verifies DNS + HTTPS certificate

TUNNEL_USER="gb-tunnel"
NODE_NAME=""
DOMAIN=""
REMOTE_PORT=""
HTTPS_PORT=""
PUBKEY=""
NON_INTERACTIVE=false
MANAGE_ONLY=false

usage() {
  cat <<'EOF'
Usage: sudo bash setup-vps.sh [options]
  --name <node_name>         Node identifier (e.g. pc1)
  --domain <fqdn>            HTTPS domain pointing to this VPS (e.g. pc1.example.com)
  --port <port>              Loopback port on VPS for this node (default: 48001)
  --https-port <port>        Public HTTPS port (auto-detected from Caddyfile, or 443/8443)
  --tunnel-user <username>   Restricted SSH user for reverse tunnels (default: gb-tunnel)
  --pubkey "<ssh-pubkey>"    Optional SSH public key to authorize immediately
  --manage                   Open VPS node management menu directly (after installation)
  --non-interactive          Fail instead of prompting if required args missing
  --help                     Show this help
EOF
}

while (($# > 0)); do
  case "$1" in
    --name) NODE_NAME="${2:?}"; shift 2 ;;
    --domain) DOMAIN="${2:?}"; shift 2 ;;
    --port) REMOTE_PORT="${2:?}"; shift 2 ;;
    --https-port) HTTPS_PORT="${2:?}"; shift 2 ;;
    --tunnel-user) TUNNEL_USER="${2:?}"; shift 2 ;;
    --pubkey) PUBKEY="${2:?}"; shift 2 ;;
    --manage) MANAGE_ONLY=true; shift ;;
    --non-interactive) NON_INTERACTIVE=true; shift ;;
    --help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

prompt_tty() {
  local prompt="$1"
  local default_val="${2:-}"
  local reply=""
  if $NON_INTERACTIVE; then
    echo "$default_val"
    return
  fi
  if [[ -r /dev/tty ]]; then
    if [[ -n "$default_val" ]]; then
      read -r -p "$prompt [$default_val]: " reply </dev/tty || true
    else
      read -r -p "$prompt: " reply </dev/tty || true
    fi
  else
    if [[ -n "$default_val" ]]; then
      read -r -p "$prompt [$default_val]: " reply || true
    else
      read -r -p "$prompt: " reply || true
    fi
  fi
  echo "${reply:-$default_val}"
}

step() {
  echo ""
  echo "----------------------------------------------------------"
  echo " $1"
  echo "----------------------------------------------------------"
}

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "请使用 root 权限运行，例如：sudo bash setup-vps.sh" >&2
  exit 1
fi

install_gb_tools() {
cat > /usr/local/bin/gb-add-node <<'GB_ADD_EOF'
#!/usr/bin/env bash
set -euo pipefail

NODE_NAME=""
DOMAIN=""
REMOTE_PORT=""
HTTPS_PORT=""
TUNNEL_USER="gb-tunnel"
PUBKEY=""
LIST_ONLY=false
REMOVE_NAME=""
EDIT_NAME=""
NEW_NAME=""
MENU_MODE=false
CADDY_DIR="/etc/caddy/gemini-bridge.d"

usage() {
  cat <<'EOF'
Usage:
  sudo gb-vps                              # 打开交互式管理菜单（查看/新增/修改/删除/公钥/检测）
  sudo gb-add-node --name <pc1> --domain <pc1.example.com> [--port <48001>] [--https-port <443|8443>] [--pubkey "<ssh-pubkey>"]
  sudo gb-add-node --list                  # 展示所有已配置节点、域名、端口与隧道状态
  sudo gb-add-node --edit <pc1>            # 交互式修改指定节点（或配合 --name/--domain/--port/--https-port）
  sudo gb-add-node --remove <pc1>          # 删除指定节点
EOF
}

if (($# == 0)); then
  MENU_MODE=true
fi

while (($# > 0)); do
  case "$1" in
    --name) NODE_NAME="${2:?}"; shift 2 ;;
    --new-name) NEW_NAME="${2:?}"; shift 2 ;;
    --domain) DOMAIN="${2:?}"; shift 2 ;;
    --port) REMOTE_PORT="${2:?}"; shift 2 ;;
    --https-port) HTTPS_PORT="${2:?}"; shift 2 ;;
    --tunnel-user) TUNNEL_USER="${2:?}"; shift 2 ;;
    --pubkey) PUBKEY="${2:?}"; shift 2 ;;
    --list) LIST_ONLY=true; shift ;;
    --edit) EDIT_NAME="${2:?}"; shift 2 ;;
    --remove) REMOVE_NAME="${2:?}"; shift 2 ;;
    --menu) MENU_MODE=true; shift ;;
    --help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "请使用 root 运行，例如：sudo gb-vps" >&2
  exit 1
fi

mkdir -p "$CADDY_DIR"

ask_tty() {
  local prompt="$1"
  local def="${2:-}"
  local ans=""
  if [[ -r /dev/tty ]]; then
    if [[ -n "$def" ]]; then
      read -r -p "$prompt [$def]: " ans </dev/tty || true
    else
      read -r -p "$prompt: " ans </dev/tty || true
    fi
  else
    if [[ -n "$def" ]]; then
      read -r -p "$prompt [$def]: " ans || true
    else
      read -r -p "$prompt: " ans || true
    fi
  fi
  echo "${ans:-$def}"
}

detect_global_https_port() {
  if [[ -f /etc/caddy/Caddyfile ]]; then
    grep -E '^\s*https_port\s+[0-9]+' /etc/caddy/Caddyfile | awk '{print $2}' | head -n 1 || true
  fi
}

parse_caddy_node() {
  local file="$1"
  local site="" port="" global_hp="" hp="443" dom=""
  site=$(awk 'NF && $1 !~ /^#/ {gsub(/\{/, "", $1); print $1; exit}' "$file")
  port=$(sed -n 's/.*reverse_proxy[[:space:]]\+127\.0\.0\.1:\([0-9]\+\).*/\1/p' "$file" | head -n 1)
  global_hp=$(detect_global_https_port)
  if [[ "$site" == *:* ]]; then
    dom="${site%%:*}"
    hp="${site##*:}"
  else
    dom="$site"
    hp="${global_hp:-443}"
  fi
  echo "$dom|$hp|$port"
}

check_port_conflict() {
  local target_port="$1"
  local ignore_name="${2:-}"
  shopt -s nullglob
  for f in "$CADDY_DIR"/*.caddy; do
    local n
    n=$(basename "$f" .caddy)
    [[ "$n" == "$ignore_name" ]] && continue
    local info p
    info=$(parse_caddy_node "$f")
    p="${info##*|}"
    if [[ "$p" == "$target_port" ]]; then
      echo "$n"
      return 0
    fi
  done
  return 1
}

list_nodes() {
  local vps_ip=""
  vps_ip=$(curl -4 -fsSL --max-time 3 https://api.ipify.org 2>/dev/null || true)
  local global_hp
  global_hp=$(detect_global_https_port)
  local listening_ports=""
  if command -v ss >/dev/null 2>&1; then
    listening_ports=$(ss -tln 2>/dev/null || true)
  fi

  echo ""
  echo "==================== VPS 已配置节点列表 ===================="
  echo " VPS 公网 IP : ${vps_ip:-未知} | Caddy 全局 HTTPS 端口: ${global_hp:-443(默认)}"
  echo " 配置目录    : $CADDY_DIR"
  echo "------------------------------------------------------------"
  shopt -s nullglob
  local files=("$CADDY_DIR"/*.caddy)
  if ((${#files[@]} == 0)); then
    echo " （暂无已配置的节点）"
  else
    printf " %-12s %-34s %-12s %-10s\n" "节点名" "MCP 访问地址" "转发端口" "隧道在线"
    echo " ------------------------------------------------------------"
    for f in "${files[@]}"; do
      local name info dom hp rport url tun_state
      name=$(basename "$f" .caddy)
      info=$(parse_caddy_node "$f")
      IFS='|' read -r dom hp rport <<< "$info"
      url="https://${dom}"
      [[ "$hp" != "443" ]] && url="https://${dom}:${hp}"
      tun_state="离线"
      if [[ -n "$rport" ]] && grep -qE "127\.0\.0\.1:${rport}\b" <<< "$listening_ports"; then
        tun_state="在线"
      fi
      printf " %-12s %-34s %-12s %-10s\n" "$name" "${url}/mcp" "127.0.0.1:${rport}" "$tun_state"
    done
  fi

  local home_dir auth_keys key_count=0
  if id "$TUNNEL_USER" >/dev/null 2>&1; then
    home_dir=$(getent passwd "$TUNNEL_USER" | cut -d: -f6)
    auth_keys="$home_dir/.ssh/authorized_keys"
    if [[ -f "$auth_keys" ]]; then
      key_count=$(grep -cve '^\s*$' "$auth_keys" 2>/dev/null || echo 0)
    fi
  fi
  echo "------------------------------------------------------------"
  echo " 已授权隧道 SSH 公钥数量 ($TUNNEL_USER): $key_count"
  echo "============================================================"
}

write_and_reload_node() {
  local name="$1"
  local dom="$2"
  local hp="$3"
  local rport="$4"
  local old_file="${5:-}"
  local pub="${6:-}"

  local site_addr="$dom"
  local tls_block=""
  if [[ "$hp" != "443" ]]; then
    local global_hp
    global_hp=$(detect_global_https_port)
    if [[ "$global_hp" != "$hp" ]]; then
      site_addr="${dom}:${hp}"
    fi
    tls_block=$(cat <<'TLSEOF'
    tls {
        issuer acme {
            disable_tlsalpn_challenge
        }
    }
TLSEOF
)
  fi

  local conf_file="$CADDY_DIR/${name}.caddy"
  local backup_file=""
  if [[ -f "$conf_file" ]]; then
    backup_file=$(mktemp)
    cp -f "$conf_file" "$backup_file"
  fi
  if [[ -n "$old_file" && "$old_file" != "$conf_file" && -f "$old_file" ]]; then
    rm -f "$old_file"
  fi

  cat > "$conf_file" <<EOF
$site_addr {
$tls_block
    reverse_proxy 127.0.0.1:$rport {
        flush_interval -1
    }
}
EOF

  if ! caddy validate --config /etc/caddy/Caddyfile; then
    echo "[!] Caddy 配置校验失败，已回滚！" >&2
    if [[ -n "$backup_file" ]]; then mv -f "$backup_file" "$conf_file"; else rm -f "$conf_file"; fi
    return 1
  fi
  [[ -n "$backup_file" ]] && rm -f "$backup_file"
  systemctl reload caddy

  if [[ -n "$pub" ]]; then
    local home_dir auth_keys
    home_dir=$(getent passwd "$TUNNEL_USER" | cut -d: -f6)
    auth_keys="$home_dir/.ssh/authorized_keys"
    mkdir -p "$home_dir/.ssh"
    touch "$auth_keys"
    chmod 700 "$home_dir/.ssh"
    chmod 600 "$auth_keys"
    chown -R "$TUNNEL_USER:$TUNNEL_USER" "$home_dir/.ssh"
    if ! grep -Fq "$pub" "$auth_keys"; then
      printf 'restrict,port-forwarding %s\n' "$pub" >> "$auth_keys"
      echo "[OK] 已写入 SSH 公钥至 $auth_keys"
    else
      echo "[OK] SSH 公钥已存在，跳过重复写入。"
    fi
  fi

  local origin_url="https://${dom}"
  [[ "$hp" != "443" ]] && origin_url="https://${dom}:${hp}"

  echo ""
  echo "=========================================================="
  echo " VPS 节点已保存并生效: $name"
  echo "=========================================================="
  echo " Caddy 配置     : $conf_file"
  echo " Origin URL     : $origin_url"
  echo " MCP Endpoint   : ${origin_url}/mcp"
  echo " VPS 回环端口   : 127.0.0.1:$rport"
  echo " 隧道账号       : $TUNNEL_USER"
  echo "=========================================================="
}

edit_node_flow() {
  local target="${1:-}"
  if [[ -z "$target" ]]; then
    list_nodes
    target=$(ask_tty "请输入要修改的节点名（如 pc1）" "")
  fi
  [[ -n "$target" ]] || return 0
  local old_file="$CADDY_DIR/${target}.caddy"
  if [[ ! -f "$old_file" ]]; then
    echo "未找到节点: $target ($old_file)" >&2
    return 1
  fi

  local info cur_dom cur_hp cur_port
  info=$(parse_caddy_node "$old_file")
  IFS='|' read -r cur_dom cur_hp cur_port <<< "$info"

  local final_name="${NEW_NAME:-${NODE_NAME:-}}"
  local final_dom="$DOMAIN"
  local final_hp="$HTTPS_PORT"
  local final_port="$REMOTE_PORT"

  # If no CLI override flags were passed, run interactive editor
  if [[ -z "$final_name" && -z "$final_dom" && -z "$final_hp" && -z "$final_port" ]]; then
    echo ""
    echo "正在修改节点 [$target]（直接回车保留当前值）："
    final_name=$(ask_tty "  节点名称" "$target")
    final_dom=$(ask_tty "  域名（不含 https://）" "$cur_dom")
    final_hp=$(ask_tty "  公网 HTTPS 端口" "$cur_hp")
    final_port=$(ask_tty "  VPS 回环转发端口" "$cur_port")
  else
    final_name="${final_name:-$target}"
    final_dom="${final_dom:-$cur_dom}"
    final_hp="${final_hp:-$cur_hp}"
    final_port="${final_port:-$cur_port}"
  fi

  final_dom="${final_dom#https://}"
  final_dom="${final_dom#http://}"
  final_dom="${final_dom%%/*}"
  if [[ "$final_dom" == *:* ]]; then
    final_hp="${final_dom##*:}"
    final_dom="${final_dom%%:*}"
  fi

  if [[ ! "$final_name" =~ ^[a-zA-Z0-9_-]{1,64}$ ]]; then
    echo "无效节点名: $final_name" >&2
    return 1
  fi
  if [[ ! "$final_port" =~ ^[0-9]+$ ]] || (( final_port < 1024 || final_port > 65535 )); then
    echo "无效转发端口: $final_port" >&2
    return 1
  fi
  if conflict=$(check_port_conflict "$final_port" "$target"); then
    echo "[!] 端口 $final_port 已被节点 $conflict 占用，请换一个端口。" >&2
    return 1
  fi

  write_and_reload_node "$final_name" "$final_dom" "$final_hp" "$final_port" "$old_file" "$PUBKEY"
}

manage_keys_flow() {
  local home_dir auth_keys
  home_dir=$(getent passwd "$TUNNEL_USER" | cut -d: -f6)
  auth_keys="$home_dir/.ssh/authorized_keys"
  mkdir -p "$home_dir/.ssh"
  touch "$auth_keys"
  chmod 700 "$home_dir/.ssh"
  chmod 600 "$auth_keys"
  chown -R "$TUNNEL_USER:$TUNNEL_USER" "$home_dir/.ssh"

  while true; do
    echo ""
    echo "--- 已授权 SSH 公钥 ($auth_keys) ---"
    nl -ba "$auth_keys" | sed 's/restrict,port-forwarding /[受限转发] /' || true
    echo ""
    echo "A. 添加一条公钥   D. 按行号删除公钥   0. 返回上级"
    local ch
    ch=$(ask_tty "请选择" "0")
    case "${ch^^}" in
      A)
        local pk
        pk=$(ask_tty "请粘贴客户端的 ssh-ed25519 公钥全文" "")
        if [[ -n "$pk" ]] && ! grep -Fq "$pk" "$auth_keys"; then
          printf 'restrict,port-forwarding %s\n' "$pk" >> "$auth_keys"
          echo "[OK] 已添加公钥。"
        fi
        ;;
      D)
        local ln
        ln=$(ask_tty "请输入要删除的行号" "")
        if [[ "$ln" =~ ^[0-9]+$ ]]; then
          sed -i "${ln}d" "$auth_keys"
          echo "[OK] 已删除第 $ln 行公钥。"
        fi
        ;;
      0) return 0 ;;
    esac
  done
}

check_all_nodes() {
  shopt -s nullglob
  local files=("$CADDY_DIR"/*.caddy)
  if ((${#files[@]} == 0)); then
    echo "暂无节点可检测。"
    return 0
  fi
  echo ""
  echo "=== 逐个节点连通性探测 ==="
  for f in "${files[@]}"; do
    local name info dom hp rport url dns_ip code
    name=$(basename "$f" .caddy)
    info=$(parse_caddy_node "$f")
    IFS='|' read -r dom hp rport <<< "$info"
    url="https://${dom}"
    [[ "$hp" != "443" ]] && url="https://${dom}:${hp}"
    dns_ip=$(getent ahostsv4 "$dom" 2>/dev/null | awk '{print $1; exit}' || true)
    code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "${url}/healthz" 2>/dev/null || echo "000")
    echo "[$name] DNS=${dns_ip:-失败} | ${url}/healthz -> HTTP $code (200=全通, 502=证书正常但客户端未连)"
  done
}

run_menu() {
  while true; do
    list_nodes
    echo "1. 刷新展示所有域名与状态"
    echo "2. 新增一个电脑节点"
    echo "3. 修改已有节点（改域名 / 改 HTTPS 端口 / 改转发端口 / 改名）"
    echo "4. 删除已有节点"
    echo "5. 查看 / 添加 / 删除客户端 SSH 公钥"
    echo "6. 一键探测全部节点的 DNS 与 HTTPS 连通性"
    echo "0. 退出"
    local ch
    ch=$(ask_tty "请选择操作" "0")
    case "$ch" in
      1) ;;
      2)
        local n d hp rp pk
        d=$(ask_tty "请输入新节点域名（如 pc2.gemini.100018.xyz）" "")
        [[ -n "$d" ]] || continue
        d="${d#https://}"; d="${d#http://}"; d="${d%%/*}"
        local def_hp
        def_hp=$(detect_global_https_port)
        def_hp="${def_hp:-443}"
        if [[ "$d" == *:* ]]; then
          def_hp="${d##*:}"
          d="${d%%:*}"
        fi
        n=$(ask_tty "请输入节点简称" "${d%%.*}")
        hp=$(ask_tty "请输入公网 HTTPS 端口" "$def_hp")
        local max_port=48000
        shopt -s nullglob
        for f in "$CADDY_DIR"/*.caddy; do
          local p
          p=$(parse_caddy_node "$f"); p="${p##*|}"
          [[ "$p" =~ ^[0-9]+$ ]] && (( p > max_port )) && max_port="$p"
        done
        rp=$(ask_tty "请输入 VPS 回环转发端口" "$((max_port + 1))")
        pk=$(ask_tty "可选：直接粘贴该电脑 SSH 公钥（留空稍后添加）" "")
        if conflict=$(check_port_conflict "$rp"); then
          echo "[!] 端口 $rp 已被节点 $conflict 占用！" >&2
          continue
        fi
        write_and_reload_node "$n" "$d" "$hp" "$rp" "" "$pk"
        ;;
      3)
        DOMAIN=""; HTTPS_PORT=""; REMOTE_PORT=""; NODE_NAME=""; NEW_NAME=""; PUBKEY=""
        edit_node_flow ""
        ;;
      4)
        list_nodes
        local rm_name
        rm_name=$(ask_tty "请输入要删除的节点名" "")
        if [[ -n "$rm_name" && -f "$CADDY_DIR/${rm_name}.caddy" ]]; then
          rm -f "$CADDY_DIR/${rm_name}.caddy"
          caddy validate --config /etc/caddy/Caddyfile
          systemctl reload caddy
          echo "[OK] 已删除节点: $rm_name"
        else
          echo "未找到节点: $rm_name"
        fi
        ;;
      5) manage_keys_flow ;;
      6) check_all_nodes ;;
      0) exit 0 ;;
    esac
  done
}

if $MENU_MODE; then
  run_menu
  exit 0
fi

if $LIST_ONLY; then
  list_nodes
  exit 0
fi

if [[ -n "$REMOVE_NAME" ]]; then
  rm -f "$CADDY_DIR/${REMOVE_NAME}.caddy"
  caddy validate --config /etc/caddy/Caddyfile
  systemctl reload caddy
  echo "[OK] 已移除节点: $REMOVE_NAME"
  exit 0
fi

if [[ -n "$EDIT_NAME" ]]; then
  edit_node_flow "$EDIT_NAME"
  exit 0
fi

if [[ -z "$DOMAIN" ]]; then
  DOMAIN=$(ask_tty "请输入节点域名 (如 pc2.gemini.100018.xyz)" "")
fi
DOMAIN="${DOMAIN#https://}"
DOMAIN="${DOMAIN#http://}"
DOMAIN="${DOMAIN%%/*}"
if [[ "$DOMAIN" == *:* ]]; then
  HTTPS_PORT="${HTTPS_PORT:-${DOMAIN##*:}}"
  DOMAIN="${DOMAIN%%:*}"
fi
[[ -n "$DOMAIN" ]] || { echo "域名不能为空。" >&2; exit 1; }

if [[ -z "$NODE_NAME" ]]; then
  NODE_NAME="${DOMAIN%%.*}"
fi
if [[ ! "$NODE_NAME" =~ ^[a-zA-Z0-9_-]{1,64}$ ]]; then
  echo "无效节点名称: $NODE_NAME" >&2
  exit 1
fi

if [[ -z "$HTTPS_PORT" ]]; then
  HTTPS_PORT=$(detect_global_https_port)
fi
HTTPS_PORT="${HTTPS_PORT:-443}"

if [[ -z "$REMOTE_PORT" ]]; then
  max_port=48000
  shopt -s nullglob
  for f in "$CADDY_DIR"/*.caddy; do
    p=$(parse_caddy_node "$f"); p="${p##*|}"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p > max_port )) && max_port="$p"
  done
  REMOTE_PORT=$((max_port + 1))
fi

if conflict=$(check_port_conflict "$REMOTE_PORT" "$NODE_NAME"); then
  echo "[!] 端口 $REMOTE_PORT 已被节点 $conflict 占用，请换一个端口。" >&2
  exit 1
fi

write_and_reload_node "$NODE_NAME" "$DOMAIN" "$HTTPS_PORT" "$REMOTE_PORT" "" "$PUBKEY"
GB_ADD_EOF
chmod 755 /usr/local/bin/gb-add-node
ln -sf /usr/local/bin/gb-add-node /usr/local/bin/gb-vps
}

if $MANAGE_ONLY; then
  install_gb_tools
  exec /usr/local/bin/gb-vps --menu
fi

# Auto-detect existing installation when run interactively without CLI node flags
if ! $NON_INTERACTIVE && [[ -z "$DOMAIN" && -z "$NODE_NAME" && -z "$REMOTE_PORT" && -z "$HTTPS_PORT" && -z "$PUBKEY" ]]; then
  if [[ -d /etc/caddy/gemini-bridge.d || -x /usr/local/bin/gb-vps ]] || id "$TUNNEL_USER" >/dev/null 2>&1; then
    echo ""
    echo "=========================================================="
    echo " 检测到当前 VPS 已部署过 Gemini Bridge"
    echo "=========================================================="
    echo " 1. 进入管理面板（查看列表 / 修改域名或端口 / 新增 / 删除 / 公钥 / 检测）"
    echo " 2. 重新执行完整安装 / 环境修复"
    echo " 0. 退出"
    ENTRY_CHOICE=$(prompt_tty "请选择" "1")
    case "$ENTRY_CHOICE" in
      1)
        install_gb_tools
        exec /usr/local/bin/gb-vps --menu
        ;;
      2) ;;
      *) exit 0 ;;
    esac
  fi
fi

step "[1/5] 环境与端口预检"

if ! command -v curl >/dev/null 2>&1; then
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y && apt-get install -y curl
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y curl
  fi
fi

VPS_IP=$(curl -4 -fsSL --max-time 5 https://api.ipify.org 2>/dev/null || curl -4 -fsSL --max-time 5 https://ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')
echo "[OK] 检测到本机 IPv4: ${VPS_IP:-未知}"

DETECTED_CADDY_HTTPS=""
if [[ -f /etc/caddy/Caddyfile ]]; then
  DETECTED_CADDY_HTTPS=$(grep -E '^\s*https_port\s+[0-9]+' /etc/caddy/Caddyfile | awk '{print $2}' | head -n 1 || true)
fi

PORT443_PROC=""
if command -v ss >/dev/null 2>&1; then
  PORT443_PROC=$(ss -tulpn 2>/dev/null | grep -E '[:.]443\s' | head -n 1 || true)
fi

if [[ -n "$DETECTED_CADDY_HTTPS" ]]; then
  echo "[!] 检测到已有 Caddy 全局设置 https_port = $DETECTED_CADDY_HTTPS（保留现有站点）。"
  DEFAULT_HTTPS_PORT="$DETECTED_CADDY_HTTPS"
elif [[ -n "$PORT443_PROC" ]]; then
  echo "[!] 检测到 443 端口已被其他程序占用："
  echo "    $PORT443_PROC"
  echo "    建议改用 8443 等备用 HTTPS 端口，以免影响原有 443 服务。"
  DEFAULT_HTTPS_PORT="8443"
else
  echo "[OK] 443 端口当前空闲。"
  DEFAULT_HTTPS_PORT="443"
fi

if [[ -z "$HTTPS_PORT" ]]; then
  HTTPS_PORT=$(prompt_tty "请输入供 Gemini Bridge 使用的公网 HTTPS 端口" "$DEFAULT_HTTPS_PORT")
fi
if [[ ! "$HTTPS_PORT" =~ ^[0-9]+$ ]] || (( HTTPS_PORT < 1 || HTTPS_PORT > 65535 )); then
  echo "无效 HTTPS 端口: $HTTPS_PORT" >&2
  exit 1
fi
echo "[OK] 将使用 HTTPS 端口: $HTTPS_PORT（请确认云安全组/防火墙放行 TCP 80 和 $HTTPS_PORT）"

step "[2/5] 安装并配置 Caddy 反向代理"
if command -v caddy >/dev/null 2>&1; then
  echo "[OK] Caddy 已安装: $(caddy version)"
else
  echo "[*] 正在安装 Caddy..."
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y
    apt-get install -y debian-keyring debian-archive-keyring apt-transport-https curl gnupg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | tee /etc/apt/sources.list.d/caddy-stable.list >/dev/null
    apt-get update -y
    apt-get install -y caddy
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y 'dnf-command(copr)' || true
    dnf copr enable -y @caddy/caddy
    dnf install -y caddy
  elif command -v yum >/dev/null 2>&1; then
    yum install -y yum-plugin-copr || true
    yum copr enable -y @caddy/caddy
    yum install -y caddy
  else
    echo "暂不支持当前包管理器，请先手动安装 Caddy: https://caddyserver.com/docs/install" >&2
    exit 1
  fi
  systemctl enable --now caddy
fi

mkdir -p /etc/caddy/gemini-bridge.d
touch /etc/caddy/Caddyfile
if [[ ! -s /etc/caddy/Caddyfile ]] && [[ "$HTTPS_PORT" != "443" ]]; then
  cat > /etc/caddy/Caddyfile <<EOF
{
	http_port 80
	https_port $HTTPS_PORT
}
EOF
fi
IMPORT_LINE="import /etc/caddy/gemini-bridge.d/*.caddy"
if ! grep -Fq "$IMPORT_LINE" /etc/caddy/Caddyfile; then
  printf '\n%s\n' "$IMPORT_LINE" >> /etc/caddy/Caddyfile
fi
echo "[OK] Caddy 目录 /etc/caddy/gemini-bridge.d 已就绪。"

step "[3/5] 配置受限 SSH 反向隧道用户 ($TUNNEL_USER)"
if ! id "$TUNNEL_USER" >/dev/null 2>&1; then
  NOLOGIN_BIN="/usr/sbin/nologin"
  [[ -x "$NOLOGIN_BIN" ]] || NOLOGIN_BIN="/sbin/nologin"
  [[ -x "$NOLOGIN_BIN" ]] || NOLOGIN_BIN="/bin/false"
  useradd -m -s "$NOLOGIN_BIN" "$TUNNEL_USER"
  echo "[OK] 已创建受限隧道账号: $TUNNEL_USER（禁止 Shell 登录）"
else
  echo "[OK] 隧道账号已存在: $TUNNEL_USER"
fi

HOME_DIR=$(getent passwd "$TUNNEL_USER" | cut -d: -f6)
SSH_DIR="$HOME_DIR/.ssh"
AUTH_KEYS="$SSH_DIR/authorized_keys"
mkdir -p "$SSH_DIR"
touch "$AUTH_KEYS"
chmod 700 "$SSH_DIR"
chmod 600 "$AUTH_KEYS"
chown -R "$TUNNEL_USER:$TUNNEL_USER" "$SSH_DIR"

SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
RULE_BLOCK=$(cat <<EOF
Match User $TUNNEL_USER
    AllowTcpForwarding remote
    GatewayPorts no
    X11Forwarding no
    AllowAgentForwarding no
    PermitTTY no
EOF
)
if [[ -d "$SSHD_DROPIN_DIR" ]]; then
  printf '%s\n' "$RULE_BLOCK" > "$SSHD_DROPIN_DIR/90-gemini-bridge.conf"
elif ! grep -Fq "Match User $TUNNEL_USER" /etc/ssh/sshd_config; then
  printf '\n# Added by Gemini Bridge\n%s\n' "$RULE_BLOCK" >> /etc/ssh/sshd_config
fi
sshd -t
systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || true
echo "[OK] OpenSSH 反向转发策略校验并重载完成。"

step "[4/5] 安装 VPS 管理工具 gb-vps 与 gb-add-node"
install_gb_tools
echo "[OK] 已安装命令行管理工具：sudo gb-vps（查看/新增/修改/删除节点与公钥）"

step "[5/5] 添加节点并检测 DNS / HTTPS 连通性"
if [[ -z "$DOMAIN" ]] && ! $NON_INTERACTIVE; then
  DOMAIN=$(prompt_tty "请输入第 1 台电脑的子域名（如 pc1.gemini.100018.xyz，留空直接进入管理菜单）" "")
fi

if [[ -n "$DOMAIN" ]]; then
  DOMAIN="${DOMAIN#https://}"
  DOMAIN="${DOMAIN#http://}"
  DOMAIN="${DOMAIN%%/*}"
  if [[ "$DOMAIN" == *:* ]]; then
    HTTPS_PORT="${DOMAIN##*:}"
    DOMAIN="${DOMAIN%%:*}"
  fi
  if [[ -z "$NODE_NAME" ]]; then
    NODE_NAME=$(prompt_tty "请输入节点简称" "${DOMAIN%%.*}")
  fi
  if [[ -z "$REMOTE_PORT" ]]; then
    REMOTE_PORT=$(prompt_tty "请输入 VPS 转发端口" "48001")
  fi

  RESOLVED_IP=$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1; exit}' || true)
  if [[ -z "$RESOLVED_IP" ]]; then
    echo "[!] 警告：当前无法解析 $DOMAIN 的 IPv4 地址，请先确认 DNS A 记录已生效！"
  elif [[ -n "${VPS_IP:-}" ]] && [[ "$RESOLVED_IP" != "$VPS_IP" ]]; then
    echo "[!] 警告：$DOMAIN 解析到 $RESOLVED_IP，与本机 IP ($VPS_IP) 不一致！"
  else
    echo "[OK] DNS 解析正常：$DOMAIN -> $RESOLVED_IP"
  fi

  ADD_ARGS=(--name "$NODE_NAME" --domain "$DOMAIN" --port "$REMOTE_PORT" --https-port "$HTTPS_PORT" --tunnel-user "$TUNNEL_USER")
  [[ -n "$PUBKEY" ]] && ADD_ARGS+=(--pubkey "$PUBKEY")
  /usr/local/bin/gb-add-node "${ADD_ARGS[@]}"

  ORIGIN_URL="https://${DOMAIN}"
  [[ "$HTTPS_PORT" != "443" ]] && ORIGIN_URL="https://${DOMAIN}:${HTTPS_PORT}"

  echo "[*] 正在探测 HTTPS 证书与反代连通性 (${ORIGIN_URL}/healthz)..."
  TLS_OK=false
  for i in 1 2 3 4 5 6; do
    CODE=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 6 "${ORIGIN_URL}/healthz" 2>/dev/null || echo "000")
    if [[ "$CODE" == "502" || "$CODE" == "200" ]]; then
      echo "[OK] HTTPS 证书签发及 Caddy 反代探测成功！(HTTP $CODE — 客户端连上隧道后将变为 200)"
      TLS_OK=true
      break
    fi
    echo "    第 $i 次等待证书/端口就绪 (status=$CODE)..."
    sleep 3
  done
  if ! $TLS_OK; then
    echo "[!] HTTPS 暂未直接探测成功，请检查云安全组是否放行 TCP 80 与 $HTTPS_PORT，及 DNS 是否已指向本机。"
  fi

  echo ""
  echo "=========================================================="
  echo " 随时输入 sudo gb-vps 可查看/修改/新增/删除节点配置"
  echo "=========================================================="
  echo " 下一步在客户端运行离线安装脚本时，请填写："
  echo "   Origin       : $ORIGIN_URL"
  echo "   VpsHost      : ${VPS_IP:-你的VPS_IP}"
  echo "   VpsRemotePort: $REMOTE_PORT"
else
  if ! $NON_INTERACTIVE; then
    /usr/local/bin/gb-vps --menu
  else
    echo "[OK] VPS 基础环境安装完成。随时运行 sudo gb-vps 管理节点。"
  fi
fi

HTTPS_PORT=""
PUBKEY=""
NON_INTERACTIVE=false

usage() {
  cat <<'EOF'
Usage: sudo bash setup-vps.sh [options]
  --name <node_name>         Node identifier (e.g. pc1)
  --domain <fqdn>            HTTPS domain pointing to this VPS (e.g. pc1.example.com)
  --port <port>              Loopback port on VPS for this node (default: 48001)
  --https-port <port>        Public HTTPS port (auto-detected from Caddyfile, or 443/8443)
  --tunnel-user <username>   Restricted SSH user for reverse tunnels (default: gb-tunnel)
  --pubkey "<ssh-pubkey>"    Optional SSH public key to authorize immediately
  --non-interactive          Fail instead of prompting if required args missing
  --help                     Show this help
EOF
}

while (($# > 0)); do
  case "$1" in
    --name) NODE_NAME="${2:?}"; shift 2 ;;
    --domain) DOMAIN="${2:?}"; shift 2 ;;
    --port) REMOTE_PORT="${2:?}"; shift 2 ;;
    --https-port) HTTPS_PORT="${2:?}"; shift 2 ;;
    --tunnel-user) TUNNEL_USER="${2:?}"; shift 2 ;;
    --pubkey) PUBKEY="${2:?}"; shift 2 ;;
    --non-interactive) NON_INTERACTIVE=true; shift ;;
    --help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

prompt_tty() {
  local prompt="$1"
  local default_val="${2:-}"
  local reply=""
  if $NON_INTERACTIVE; then
    echo "$default_val"
    return
  fi
  if [[ -r /dev/tty ]]; then
    if [[ -n "$default_val" ]]; then
      read -r -p "$prompt [$default_val]: " reply </dev/tty || true
    else
      read -r -p "$prompt: " reply </dev/tty || true
    fi
  else
    if [[ -n "$default_val" ]]; then
      read -r -p "$prompt [$default_val]: " reply || true
    else
      read -r -p "$prompt: " reply || true
    fi
  fi
  echo "${reply:-$default_val}"
}

step() {
  echo ""
  echo "----------------------------------------------------------"
  echo " $1"
  echo "----------------------------------------------------------"
}

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "请使用 root 权限运行，例如：sudo bash setup-vps.sh" >&2
  exit 1
fi

step "[1/5] 环境与端口预检"

# Ensure basic tools
if ! command -v curl >/dev/null 2>&1; then
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y && apt-get install -y curl
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y curl
  fi
fi

# Detect public IP
VPS_IP=$(curl -4 -fsSL --max-time 5 https://api.ipify.org 2>/dev/null || curl -4 -fsSL --max-time 5 https://ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')
echo "[OK] 检测到本机 IPv4: ${VPS_IP:-未知}"

# Check existing Caddyfile https_port and port 443 occupancy
DETECTED_CADDY_HTTPS=""
if [[ -f /etc/caddy/Caddyfile ]]; then
  DETECTED_CADDY_HTTPS=$(grep -E '^\s*https_port\s+[0-9]+' /etc/caddy/Caddyfile | awk '{print $2}' | head -n 1 || true)
fi

PORT443_PROC=""
if command -v ss >/dev/null 2>&1; then
  PORT443_PROC=$(ss -tulpn 2>/dev/null | grep -E '[:.]443\s' | head -n 1 || true)
fi

if [[ -n "$DETECTED_CADDY_HTTPS" ]]; then
  echo "[!] 检测到已有 Caddy 全局设置 https_port = $DETECTED_CADDY_HTTPS（不冲突现有网站）。"
  DEFAULT_HTTPS_PORT="$DETECTED_CADDY_HTTPS"
elif [[ -n "$PORT443_PROC" ]]; then
  echo "[!] 检测到 443 端口已被其他程序占用："
  echo "    $PORT443_PROC"
  echo "    建议改用 8443 等备用 HTTPS 端口，以免影响原有 443 服务。"
  DEFAULT_HTTPS_PORT="8443"
else
  echo "[OK] 443 端口当前空闲。"
  DEFAULT_HTTPS_PORT="443"
fi

if [[ -z "$HTTPS_PORT" ]]; then
  if $NON_INTERACTIVE; then
    HTTPS_PORT="$DEFAULT_HTTPS_PORT"
  else
    HTTPS_PORT=$(prompt_tty "请输入供 Gemini Bridge 使用的公网 HTTPS 端口" "$DEFAULT_HTTPS_PORT")
  fi
fi
if [[ ! "$HTTPS_PORT" =~ ^[0-9]+$ ]] || (( HTTPS_PORT < 1 || HTTPS_PORT > 65535 )); then
  echo "无效 HTTPS 端口: $HTTPS_PORT" >&2
  exit 1
fi
echo "[OK] 将使用 HTTPS 端口: $HTTPS_PORT（注意在云厂商安全组/防火墙放行 TCP 80 和 $HTTPS_PORT）"

step "[2/5] 安装并配置 Caddy 反向代理"
if command -v caddy >/dev/null 2>&1; then
  echo "[OK] Caddy 已安装: $(caddy version)"
else
  echo "[*] 正在安装 Caddy..."
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y
    apt-get install -y debian-keyring debian-archive-keyring apt-transport-https curl gnupg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | tee /etc/apt/sources.list.d/caddy-stable.list >/dev/null
    apt-get update -y
    apt-get install -y caddy
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y 'dnf-command(copr)' || true
    dnf copr enable -y @caddy/caddy
    dnf install -y caddy
  elif command -v yum >/dev/null 2>&1; then
    yum install -y yum-plugin-copr || true
    yum copr enable -y @caddy/caddy
    yum install -y caddy
  else
    echo "暂不支持当前包管理器，请先手动安装 Caddy: https://caddyserver.com/docs/install" >&2
    exit 1
  fi
  systemctl enable --now caddy
fi

mkdir -p /etc/caddy/gemini-bridge.d
touch /etc/caddy/Caddyfile
if [[ ! -s /etc/caddy/Caddyfile ]] && [[ "$HTTPS_PORT" != "443" ]]; then
  cat > /etc/caddy/Caddyfile <<EOF
{
	http_port 80
	https_port $HTTPS_PORT
}
EOF
fi
IMPORT_LINE="import /etc/caddy/gemini-bridge.d/*.caddy"
if ! grep -Fq "$IMPORT_LINE" /etc/caddy/Caddyfile; then
  printf '\n%s\n' "$IMPORT_LINE" >> /etc/caddy/Caddyfile
fi
echo "[OK] Caddy 目录 /etc/caddy/gemini-bridge.d 已就绪。"

step "[3/5] 配置受限 SSH 反向隧道用户 ($TUNNEL_USER)"
if ! id "$TUNNEL_USER" >/dev/null 2>&1; then
  NOLOGIN_BIN="/usr/sbin/nologin"
  [[ -x "$NOLOGIN_BIN" ]] || NOLOGIN_BIN="/sbin/nologin"
  [[ -x "$NOLOGIN_BIN" ]] || NOLOGIN_BIN="/bin/false"
  useradd -m -s "$NOLOGIN_BIN" "$TUNNEL_USER"
  echo "[OK] 已创建受限隧道账号: $TUNNEL_USER（禁止 Shell 登录）"
else
  echo "[OK] 隧道账号已存在: $TUNNEL_USER"
fi

HOME_DIR=$(getent passwd "$TUNNEL_USER" | cut -d: -f6)
SSH_DIR="$HOME_DIR/.ssh"
AUTH_KEYS="$SSH_DIR/authorized_keys"
mkdir -p "$SSH_DIR"
touch "$AUTH_KEYS"
chmod 700 "$SSH_DIR"
chmod 600 "$AUTH_KEYS"
chown -R "$TUNNEL_USER:$TUNNEL_USER" "$SSH_DIR"

SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
RULE_BLOCK=$(cat <<EOF
Match User $TUNNEL_USER
    AllowTcpForwarding remote
    GatewayPorts no
    X11Forwarding no
    AllowAgentForwarding no
    PermitTTY no
EOF
)
if [[ -d "$SSHD_DROPIN_DIR" ]]; then
  printf '%s\n' "$RULE_BLOCK" > "$SSHD_DROPIN_DIR/90-gemini-bridge.conf"
elif ! grep -Fq "Match User $TUNNEL_USER" /etc/ssh/sshd_config; then
  printf '\n# Added by Gemini Bridge\n%s\n' "$RULE_BLOCK" >> /etc/ssh/sshd_config
fi
sshd -t
systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || true
echo "[OK] OpenSSH 反向转发策略校验并重载完成。"

step "[4/5] 安装节点管理工具 /usr/local/bin/gb-add-node"
cat > /usr/local/bin/gb-add-node <<'GB_ADD_EOF'
#!/usr/bin/env bash
set -euo pipefail

NODE_NAME=""
DOMAIN=""
REMOTE_PORT=""
HTTPS_PORT=""
TUNNEL_USER="gb-tunnel"
PUBKEY=""
LIST_ONLY=false
REMOVE_NAME=""
CADDY_DIR="/etc/caddy/gemini-bridge.d"

usage() {
  cat <<'EOF'
Usage:
  sudo gb-add-node --name <pc1> --domain <pc1.example.com> [--port <48001>] [--https-port <443|8443>] [--pubkey "<ssh-pubkey>"]
  sudo gb-add-node --list
  sudo gb-add-node --remove <pc1>
EOF
}

while (($# > 0)); do
  case "$1" in
    --name) NODE_NAME="${2:?}"; shift 2 ;;
    --domain) DOMAIN="${2:?}"; shift 2 ;;
    --port) REMOTE_PORT="${2:?}"; shift 2 ;;
    --https-port) HTTPS_PORT="${2:?}"; shift 2 ;;
    --tunnel-user) TUNNEL_USER="${2:?}"; shift 2 ;;
    --pubkey) PUBKEY="${2:?}"; shift 2 ;;
    --list) LIST_ONLY=true; shift ;;
    --remove) REMOVE_NAME="${2:?}"; shift 2 ;;
    --help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "请使用 root 运行，例如：sudo gb-add-node ..." >&2
  exit 1
fi

mkdir -p "$CADDY_DIR"

if $LIST_ONLY; then
  echo "=== 已配置节点 ($CADDY_DIR) ==="
  shopt -s nullglob
  for f in "$CADDY_DIR"/*.caddy; do
    echo "--- $(basename "$f" .caddy) ---"
    cat "$f"
  done
  exit 0
fi

if [[ -n "$REMOVE_NAME" ]]; then
  rm -f "$CADDY_DIR/${REMOVE_NAME}.caddy"
  caddy validate --config /etc/caddy/Caddyfile
  systemctl reload caddy
  echo "[OK] 已移除节点: $REMOVE_NAME"
  exit 0
fi

if [[ -z "$DOMAIN" ]]; then
  read -r -p "请输入节点域名 (如 pc2.gemini.100018.xyz): " DOMAIN </dev/tty
fi
DOMAIN="${DOMAIN#https://}"
DOMAIN="${DOMAIN#http://}"
DOMAIN="${DOMAIN%%/*}"
if [[ "$DOMAIN" == *:* ]]; then
  HTTPS_PORT="${HTTPS_PORT:-${DOMAIN##*:}}"
  DOMAIN="${DOMAIN%%:*}"
fi
[[ -n "$DOMAIN" ]] || { echo "域名不能为空。" >&2; exit 1; }

if [[ -z "$NODE_NAME" ]]; then
  NODE_NAME="${DOMAIN%%.*}"
fi
if [[ ! "$NODE_NAME" =~ ^[a-zA-Z0-9_-]{1,64}$ ]]; then
  echo "无效节点名称: $NODE_NAME" >&2
  exit 1
fi

if [[ -z "$HTTPS_PORT" ]] && [[ -f /etc/caddy/Caddyfile ]]; then
  HTTPS_PORT=$(grep -E '^\s*https_port\s+[0-9]+' /etc/caddy/Caddyfile | awk '{print $2}' | head -n 1 || true)
fi
HTTPS_PORT="${HTTPS_PORT:-443}"

if [[ -z "$REMOTE_PORT" ]]; then
  max_port=48000
  while IFS= read -r line; do
    if [[ "$line" =~ 127\.0\.0\.1:([0-9]+) ]]; then
      p="${BASH_REMATCH[1]}"
      (( p > max_port )) && max_port="$p"
    fi
  done < <(cat "$CADDY_DIR"/*.caddy 2>/dev/null || true)
  REMOTE_PORT=$((max_port + 1))
fi

SITE_ADDR="$DOMAIN"
TLS_BLOCK=""
if [[ "$HTTPS_PORT" != "443" ]]; then
  GLOBAL_HTTPS=""
  if [[ -f /etc/caddy/Caddyfile ]]; then
    GLOBAL_HTTPS=$(grep -E '^\s*https_port\s+[0-9]+' /etc/caddy/Caddyfile | awk '{print $2}' | head -n 1 || true)
  fi
  if [[ "$GLOBAL_HTTPS" != "$HTTPS_PORT" ]]; then
    SITE_ADDR="${DOMAIN}:${HTTPS_PORT}"
  fi
  TLS_BLOCK=$(cat <<'TLSEOF'
    tls {
        issuer acme {
            disable_tlsalpn_challenge
        }
    }
TLSEOF
)
fi

CONF_FILE="$CADDY_DIR/${NODE_NAME}.caddy"
cat > "$CONF_FILE" <<EOF
$SITE_ADDR {
$TLS_BLOCK
    reverse_proxy 127.0.0.1:$REMOTE_PORT {
        flush_interval -1
    }
}
EOF

caddy validate --config /etc/caddy/Caddyfile
systemctl reload caddy

if [[ -n "$PUBKEY" ]]; then
  home_dir=$(getent passwd "$TUNNEL_USER" | cut -d: -f6)
  auth_keys="$home_dir/.ssh/authorized_keys"
  mkdir -p "$home_dir/.ssh"
  touch "$auth_keys"
  chmod 700 "$home_dir/.ssh"
  chmod 600 "$auth_keys"
  chown -R "$TUNNEL_USER:$TUNNEL_USER" "$home_dir/.ssh"
  if ! grep -Fq "$PUBKEY" "$auth_keys"; then
    printf 'restrict,port-forwarding %s\n' "$PUBKEY" >> "$auth_keys"
    echo "[OK] 已写入 SSH 公钥至 $auth_keys"
  else
    echo "[OK] SSH 公钥已存在，跳过重复写入。"
  fi
fi

ORIGIN_URL="https://${DOMAIN}"
[[ "$HTTPS_PORT" != "443" ]] && ORIGIN_URL="https://${DOMAIN}:${HTTPS_PORT}"

echo ""
echo "=========================================================="
echo " VPS 节点就绪: $NODE_NAME"
echo "=========================================================="
echo " Caddy 配置     : $CONF_FILE"
echo " Origin URL     : $ORIGIN_URL"
echo " MCP Endpoint   : ${ORIGIN_URL}/mcp"
echo " VPS 回环端口   : 127.0.0.1:$REMOTE_PORT"
echo " 隧道账号       : $TUNNEL_USER"
echo "=========================================================="
GB_ADD_EOF
chmod 755 /usr/local/bin/gb-add-node
echo "[OK] 已安装命令行工具：gb-add-node"

step "[5/5] 添加第一个节点并检测 DNS / HTTPS 连通性"
if [[ -z "$DOMAIN" ]] && ! $NON_INTERACTIVE; then
  DOMAIN=$(prompt_tty "请输入第 1 台电脑的子域名（如 pc1.gemini.100018.xyz，留空稍后手动添加）" "")
fi

if [[ -n "$DOMAIN" ]]; then
  DOMAIN="${DOMAIN#https://}"
  DOMAIN="${DOMAIN#http://}"
  DOMAIN="${DOMAIN%%/*}"
  if [[ "$DOMAIN" == *:* ]]; then
    HTTPS_PORT="${DOMAIN##*:}"
    DOMAIN="${DOMAIN%%:*}"
  fi
  if [[ -z "$NODE_NAME" ]]; then
    NODE_NAME=$(prompt_tty "请输入节点简称" "${DOMAIN%%.*}")
  fi
  if [[ -z "$REMOTE_PORT" ]]; then
    REMOTE_PORT=$(prompt_tty "请输入 VPS 转发端口" "48001")
  fi

  # DNS pre-check
  RESOLVED_IP=$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1; exit}' || true)
  if [[ -z "$RESOLVED_IP" ]]; then
    echo "[!] 警告：当前无法解析 $DOMAIN 的 IPv4 地址，请先确认 DNS A 记录已生效！"
  elif [[ -n "${VPS_IP:-}" ]] && [[ "$RESOLVED_IP" != "$VPS_IP" ]]; then
    echo "[!] 警告：$DOMAIN 解析到 $RESOLVED_IP，与本机 IP ($VPS_IP) 不一致！"
  else
    echo "[OK] DNS 解析正常：$DOMAIN -> $RESOLVED_IP"
  fi

  ADD_ARGS=(--name "$NODE_NAME" --domain "$DOMAIN" --port "$REMOTE_PORT" --https-port "$HTTPS_PORT" --tunnel-user "$TUNNEL_USER")
  [[ -n "$PUBKEY" ]] && ADD_ARGS+=(--pubkey "$PUBKEY")
  /usr/local/bin/gb-add-node "${ADD_ARGS[@]}"

  ORIGIN_URL="https://${DOMAIN}"
  [[ "$HTTPS_PORT" != "443" ]] && ORIGIN_URL="https://${DOMAIN}:${HTTPS_PORT}"

  echo "[*] 正在探测 HTTPS 证书与反代连通性 (${ORIGIN_URL}/healthz)..."
  TLS_OK=false
  for i in 1 2 3 4 5 6; do
    CODE=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 6 "${ORIGIN_URL}/healthz" 2>/dev/null || echo "000")
    if [[ "$CODE" == "502" || "$CODE" == "200" ]]; then
      echo "[OK] HTTPS 证书签发及 Caddy 反代探测成功！(HTTP $CODE — 客户端连上隧道后将变为 200)"
      TLS_OK=true
      break
    fi
    echo "    第 $i 次等待证书/端口就绪 (status=$CODE)..."
    sleep 3
  done
  if ! $TLS_OK; then
    echo "[!] HTTPS 暂未直接探测成功，请检查云安全组是否放行 TCP 80 与 $HTTPS_PORT，及 DNS 是否已指向本机。"
  fi

  echo ""
  echo "下一步在客户端电脑运行离线安装脚本时，请填写："
  echo "  Origin       : $ORIGIN_URL"
  echo "  VpsHost      : ${VPS_IP:-你的VPS_IP}"
  echo "  VpsRemotePort: $REMOTE_PORT"
else
  echo "[OK] VPS 基础环境安装完成。稍后可随时运行：sudo gb-add-node --name pc1 --domain pc1.example.com --port 48001 --https-port $HTTPS_PORT"
fi
