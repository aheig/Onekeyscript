cat <<'EOF' > /tmp/install_node_exporter_agent.sh
#!/usr/bin/env bash
set -euo pipefail

VERSION="1.13.1"
PROMETHEUS_IP="10.0.0.8"
LISTEN_PORT="9100"
SERVICE_USER="node_exporter"
INSTALL_BIN="/usr/local/bin/node_exporter"
SERVICE_FILE="/etc/systemd/system/node_exporter.service"

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 root 或 sudo 运行此脚本" >&2
  exit 1
fi

ARCH_RAW="$(uname -m)"
case "${ARCH_RAW}" in
  x86_64|amd64)
    ARCH="amd64"
    ;;
  aarch64|arm64)
    ARCH="arm64"
    ;;
  *)
    echo "不支持的系统架构: ${ARCH_RAW}" >&2
    exit 1
    ;;
esac

# 自动获取本机首个非回环 IPv4 地址作为监听 IP，获取不到则回退到 0.0.0.0
LOCAL_IP="$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)"
if [[ -z "${LOCAL_IP}" ]]; then
  LOCAL_IP="0.0.0.0"
fi
LISTEN_ADDR="${LOCAL_IP}:${LISTEN_PORT}"

WORKDIR="$(mktemp -d /tmp/node_exporter.XXXXXX)"
cleanup() {
  rm -rf "${WORKDIR}"
}
trap cleanup EXIT

TARBALL="node_exporter-${VERSION}.linux-${ARCH}.tar.gz"
DOWNLOAD_URL="https://github.com/prometheus/node_exporter/releases/download/v${VERSION}/${TARBALL}"

echo "[1/5] 下载 node_exporter v${VERSION} (${ARCH})..."
curl -fsSL "${DOWNLOAD_URL}" -o "${WORKDIR}/${TARBALL}"
tar -xzf "${WORKDIR}/${TARBALL}" -C "${WORKDIR}"

echo "[2/5] 创建运行用户并安装二进制文件..."
if ! id -u "${SERVICE_USER}" >/dev/null 2>&1; then
  useradd --no-create-home --shell /sbin/nologin --system "${SERVICE_USER}"
fi

if systemctl is-active --quiet node_exporter 2>/dev/null; then
  systemctl stop node_exporter
fi

cp "${WORKDIR}/node_exporter-${VERSION}.linux-${ARCH}/node_exporter" "${INSTALL_BIN}"
chown "${SERVICE_USER}:${SERVICE_USER}" "${INSTALL_BIN}"
chmod 0755 "${INSTALL_BIN}"

echo "[3/5] 写入 systemd 服务并绑定 ${LISTEN_ADDR}..."
cat <<UNIT > "${SERVICE_FILE}"
[Unit]
Description=Prometheus Node Exporter
Wants=network-online.target
After=network-online.target

[Service]
User=${SERVICE_USER}
Group=${SERVICE_USER}
Type=simple
Restart=on-failure
RestartSec=5
ExecStart=${INSTALL_BIN} --web.listen-address=${LISTEN_ADDR}

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now node_exporter

echo "[4/5] 检查 UFW 防火墙策略（仅放行 Prometheus ${PROMETHEUS_IP} 访问 ${LISTEN_PORT}）..."
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow from "${PROMETHEUS_IP}" to any port "${LISTEN_PORT}" proto tcp comment "Allow Prometheus node_exporter"
  echo "已添加 UFW 放行规则: from ${PROMETHEUS_IP} to any port ${LISTEN_PORT} proto tcp"
else
  echo "UFW 未启用或未安装，请视情况检查主机防火墙/安全组对 ${PROMETHEUS_IP} 的 ${LISTEN_PORT} 端口放行情况。"
fi

echo "[5/5] 验证服务与指标接口..."
systemctl is-active --quiet node_exporter
echo "服务状态: active（监听地址: ${LISTEN_ADDR}）"
ss -tulpn | grep ":${LISTEN_PORT}" || true
curl -fsS "http://127.0.0.1:${LISTEN_PORT}/metrics" | grep -E "^node_cpu_seconds_total" | head -n 2
echo "安装完成"
EOF

chmod +x /tmp/install_node_exporter_agent.sh
sudo /tmp/install_node_exporter_agent.sh
rm -f /tmp/install_node_exporter_agent.sh