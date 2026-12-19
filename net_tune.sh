#!/usr/bin/env bash
set -euo pipefail

BACKUP_DIR="/var/backups/net-tune/$(date +%Y%m%d_%H%M%S)"
SYSCTL_FILE="/etc/sysctl.d/99-network-tune.conf"
SYSTEMD_NOFILE_FILE="/etc/systemd/system.conf.d/99-nofile.conf"
LIMITS_FILE="/etc/security/limits.conf"
MARKER="# --- NET-TUNE-NOFILE ---"

rollback() {
  local latest
  latest="$(find /var/backups/net-tune -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | tail -n 1 || true)"
  if [[ -z "${latest}" ]]; then
    echo "未找到备份目录，无法回滚" >&2
    exit 1
  fi
  [[ -f "${latest}/99-network-tune.conf" ]] && cp -f "${latest}/99-network-tune.conf" "${SYSCTL_FILE}" || rm -f "${SYSCTL_FILE}"
  [[ -f "${latest}/limits.conf" ]] && cp -f "${latest}/limits.conf" "${LIMITS_FILE}"
  if [[ -f "${latest}/99-nofile.conf" ]]; then
    mkdir -p /etc/systemd/system.conf.d
    cp -f "${latest}/99-nofile.conf" "${SYSTEMD_NOFILE_FILE}"
  else
    rm -f "${SYSTEMD_NOFILE_FILE}"
  fi
  sysctl --system >/dev/null
  systemctl daemon-reexec >/dev/null
  echo "已从 ${latest} 回滚完成"
  exit 0
}

if [[ "${1:-}" == "--rollback" ]]; then
  rollback
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 root 运行此脚本" >&2
  exit 1
fi

KVER="$(uname -r)"
KMAJOR="$(echo "${KVER}" | awk -F. '{print $1}')"
KMINOR="$(echo "${KVER}" | awk -F. '{print $2}')"
echo "当前内核: ${KVER}"
if (( KMAJOR < 4 || (KMAJOR == 4 && KMINOR < 9) )); then
  echo "内核低于 4.9，不支持原生 BBR，跳过 BBR 切换" >&2
fi

mkdir -p "${BACKUP_DIR}" /etc/sysctl.d /etc/systemd/system.conf.d
[[ -f "${SYSCTL_FILE}" ]] && cp -f "${SYSCTL_FILE}" "${BACKUP_DIR}/99-network-tune.conf"
[[ -f "${LIMITS_FILE}" ]] && cp -f "${LIMITS_FILE}" "${BACKUP_DIR}/limits.conf"
[[ -f "${SYSTEMD_NOFILE_FILE}" ]] && cp -f "${SYSTEMD_NOFILE_FILE}" "${BACKUP_DIR}/99-nofile.conf"

cat > "${SYSCTL_FILE}" << 'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192
net.ipv4.tcp_mem = 786432 1048576 26777216
net.ipv4.udp_mem = 65536 131072 262144
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_syn_retries = 2
net.ipv4.tcp_max_tw_buckets = 262144
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 3
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
EOF

modprobe tcp_bbr 2>/dev/null || true
sysctl --system >/dev/null

if ! grep -qF "${MARKER}" "${LIMITS_FILE}" 2>/dev/null; then
  cat >> "${LIMITS_FILE}" << EOF

${MARKER}
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF
fi

cat > "${SYSTEMD_NOFILE_FILE}" << 'EOF'
[Manager]
DefaultLimitNOFILE=1048576
EOF

if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  systemctl daemon-reexec >/dev/null || true
fi

echo "=== 校验结果 ==="
sysctl net.ipv4.tcp_available_congestion_control net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv4.tcp_rmem net.ipv4.tcp_slow_start_after_idle
DEV="$(ip route show default 2>/dev/null | awk '/default/ {print $5}' | head -n1 || true)"
if [[ -n "${DEV}" ]]; then
  echo "主网卡 (${DEV}) qdisc:"
  tc qdisc show dev "${DEV}" | head -n 5
fi
echo "当前会话 ulimit -n: $(ulimit -n)"
if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  systemctl show --property=DefaultLimitNOFILE
fi
echo "备份目录: ${BACKUP_DIR}"
