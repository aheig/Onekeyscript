#!/usr/bin/env bash
# Prometheus + Grafana + Node Exporter + Alertmanager 一键部署脚本
# 适用：已安装 Docker Engine 和 Docker Compose Plugin 的 Linux 服务器
# 部署目录：/opt/monitoring

set -Eeuo pipefail

INSTALL_DIR="/opt/monitoring"
BACKUP_DIR="${INSTALL_DIR}/backups"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"

log()  { printf '\033[1;32m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

on_error() {
  local line="${1:-unknown}"
  die "脚本在第 ${line} 行执行失败。请检查上方错误信息。"
}
trap 'on_error "$LINENO"' ERR

if [[ "${EUID}" -ne 0 ]]; then
  die "请使用 root 用户或 sudo 执行：sudo bash \"$0\""
fi

command -v docker >/dev/null 2>&1 || die "未检测到 Docker，请先安装并启动 Docker。"
docker compose version >/dev/null 2>&1 || die "未检测到 Docker Compose Plugin，请先安装 Docker Compose。"

mkdir -p \
  "${INSTALL_DIR}/prometheus" \
  "${INSTALL_DIR}/alertmanager" \
  "${INSTALL_DIR}/grafana/provisioning/datasources" \
  "${BACKUP_DIR}"

# 备份将被覆盖的已有配置。
backup_if_exists() {
  local file="$1"
  if [[ -f "${file}" ]]; then
    cp -a "${file}" "${BACKUP_DIR}/$(basename "${file}").${TIMESTAMP}.bak"
    warn "已备份旧配置：${file}"
  fi
}

# 优先使用环境变量，其次沿用已有 .env 密码，否则生成随机密码。
GRAFANA_PASSWORD="${GRAFANA_ADMIN_PASSWORD:-}"
ENV_FILE="${INSTALL_DIR}/.env"

if [[ -z "${GRAFANA_PASSWORD}" && -f "${ENV_FILE}" ]]; then
  GRAFANA_PASSWORD="$(sed -n 's/^GRAFANA_ADMIN_PASSWORD=//p' "${ENV_FILE}" | tail -n 1)"
fi

if [[ -z "${GRAFANA_PASSWORD}" ]]; then
  if command -v openssl >/dev/null 2>&1; then
    GRAFANA_PASSWORD="$(openssl rand -hex 16)"
  else
    GRAFANA_PASSWORD="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  fi
  log "已自动生成 Grafana 初始密码。"
fi

# 本脚本生成的密码仅包含安全字符，避免 .env 转义问题。
[[ "${GRAFANA_PASSWORD}" =~ ^[a-zA-Z0-9._-]+$ ]] || die "Grafana 密码仅允许字母、数字、点、下划线和连字符。"

backup_if_exists "${ENV_FILE}"
printf 'GRAFANA_ADMIN_PASSWORD=%s\n' "${GRAFANA_PASSWORD}" > "${ENV_FILE}"
chmod 600 "${ENV_FILE}"

COMPOSE_FILE="${INSTALL_DIR}/docker-compose.yml"
PROMETHEUS_FILE="${INSTALL_DIR}/prometheus/prometheus.yml"
ALERTMANAGER_FILE="${INSTALL_DIR}/alertmanager/alertmanager.yml"
GRAFANA_DS_FILE="${INSTALL_DIR}/grafana/provisioning/datasources/prometheus.yml"

for file in "${COMPOSE_FILE}" "${PROMETHEUS_FILE}" "${ALERTMANAGER_FILE}" "${GRAFANA_DS_FILE}"; do
  backup_if_exists "${file}"
done

log "正在生成 Docker Compose 配置..."
cat > "${COMPOSE_FILE}" <<'YAML'
services:
  prometheus:
    image: prom/prometheus:latest
    container_name: prometheus
    restart: unless-stopped
    ports:
      - "10.0.0.8:9090:9090"  # 按需更改IP地址
    volumes:
      - ./prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - prometheus_data:/prometheus
    command:
      - "--config.file=/etc/prometheus/prometheus.yml"
      - "--storage.tsdb.retention.time=30d"
      - "--web.enable-lifecycle"
    depends_on:
      - alertmanager
      - node-exporter

  grafana:
    image: grafana/grafana:latest
    container_name: grafana
    restart: unless-stopped
    ports:
      - "10.0.0.8:3000:3000"  # 按需更改IP地址
    environment:
      - GF_SECURITY_ADMIN_USER=admin
      - GF_SECURITY_ADMIN_PASSWORD=${GRAFANA_ADMIN_PASSWORD}
    volumes:
      - grafana_data:/var/lib/grafana
      - ./grafana/provisioning:/etc/grafana/provisioning:ro

  alertmanager:
    image: prom/alertmanager:latest
    container_name: alertmanager
    restart: unless-stopped
    ports:
      - "10.0.0.8:9093:9093"  # 按需更改IP地址
    volumes:
      - ./alertmanager/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro
      - alertmanager_data:/alertmanager
    command:
      - "--config.file=/etc/alertmanager/alertmanager.yml"

  node-exporter:
    image: prom/node-exporter:latest
    container_name: node-exporter
    restart: unless-stopped
    pid: host
    volumes:
      - /proc:/host/proc:ro
      - /sys:/host/sys:ro
      - /:/rootfs:ro
    command:
      - "--path.procfs=/host/proc"
      - "--path.sysfs=/host/sys"
      - "--path.rootfs=/rootfs"
      - "--collector.filesystem.mount-points-exclude=^/(sys|proc|dev|host|etc)($$|/)"
    ports:
      - "10.0.0.8:9100:9100"  # 按需更改IP地址

volumes:
  prometheus_data:
  grafana_data:
  alertmanager_data:
YAML

log "正在生成 Prometheus 配置..."
cat > "${PROMETHEUS_FILE}" <<'YAML'
global:
  scrape_interval: 15s
  evaluation_interval: 15s

alerting:
  alertmanagers:
    - static_configs:
        - targets:
            - alertmanager:9093

scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets:
          - prometheus:9090

  - job_name: node
    static_configs:
      - targets:
          - node-exporter:9100
YAML

log "正在生成 Alertmanager 配置..."
cat > "${ALERTMANAGER_FILE}" <<'YAML'
global:
  resolve_timeout: 5m

route:
  receiver: default
  group_wait: 30s
  group_interval: 5m
  repeat_interval: 4h

receivers:
  - name: default
YAML

log "正在生成 Grafana 数据源配置..."
cat > "${GRAFANA_DS_FILE}" <<'YAML'
apiVersion: 1

datasources:
  - name: Prometheus
    type: prometheus
    access: proxy
    url: http://prometheus:9090
    isDefault: true
    editable: true
YAML

cd "${INSTALL_DIR}"

log "正在检查 Docker Compose 配置..."
docker compose config --quiet

log "正在拉取镜像..."
docker compose pull

log "正在启动监控服务..."
docker compose up -d

log "正在检查容器状态..."
docker compose ps

# 尽可能获取一个非回环 IPv4 地址用于访问提示。
SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
SERVER_IP="${SERVER_IP:-服务器IP}"

printf '\n'
printf '%s\n' "============================================================"
printf '%s\n' " Prometheus + Grafana + Node Exporter + Alertmanager 部署完成"
printf '%s\n' "============================================================"
printf '部署目录：%s\n' "${INSTALL_DIR}"
printf 'Grafana：     http://%s:3000\n' "${SERVER_IP}"
printf 'Prometheus：  http://%s:9090\n' "${SERVER_IP}"
printf 'Alertmanager：http://%s:9093\n' "${SERVER_IP}"
printf 'Node Exporter：http://%s:9100/metrics\n' "${SERVER_IP}"
printf '\n'
printf 'Grafana 用户名：admin\n'
printf 'Grafana 初始密码：%s\n' "${GRAFANA_PASSWORD}"
printf '密码文件：%s\n' "${ENV_FILE}"
printf '\n'
printf '%s\n' "常用管理命令："
printf '查看状态：cd %s && docker compose ps\n' "${INSTALL_DIR}"
printf '查看日志：cd %s && docker compose logs -f\n' "${INSTALL_DIR}"
printf '停止服务：cd %s && docker compose down\n' "${INSTALL_DIR}"
printf '启动服务：cd %s && docker compose up -d\n' "${INSTALL_DIR}"
printf '\n'
warn "请通过防火墙限制 3000、9090、9093、9100 端口的访问来源，不建议直接暴露到公网。"
warn "Alertmanager 当前使用空接收器，尚未配置实际告警通知渠道和告警规则。"
warn "Grafana 登录后建议立即修改密码；生产环境建议将镜像 latest 固定为明确版本。"
printf '%s\n' "============================================================"
