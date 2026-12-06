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
REMOTE_PORT=""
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
