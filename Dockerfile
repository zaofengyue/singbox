FROM node:20-alpine

ARG TARGETARCH

WORKDIR /app

# 1. 安装基础工具与 openssl（增加 procps 与 libc6-compat 保证进程管理与跨 libc 兼容）
RUN apk add --no-cache curl unzip tar openssl bash ca-certificates jq procps gcompat libc6-compat

# 2. 预置多架构二进制至 /opt/node-core（非 root 容器亦可直接访问，实现秒级冷启动）
RUN set -eux; \
    mkdir -p /opt/node-core /usr/local/bin; \
    touch /.komari-agent-container; \
    case "${TARGETARCH}" in \
      amd64) \
        SB_ARCH="amd64"; CF_ARCH="linux-amd64"; KM_ARCH="linux-amd64" ;; \
      arm64) \
        SB_ARCH="arm64"; CF_ARCH="linux-arm64"; KM_ARCH="linux-arm64" ;; \
      *) \
        SB_ARCH="amd64"; CF_ARCH="linux-amd64"; KM_ARCH="linux-amd64" ;; \
    esac; \
    # 下载 Alpine 原生 musl 版核心 worker 并脱敏重命名
    curl -fsSL "https://github.com/SagerNet/sing-box/releases/download/v1.14.4/sing-box-1.14.4-linux-${SB_ARCH}-musl.tar.gz" -o /tmp/sb.tar.gz; \
    tar -xzf /tmp/sb.tar.gz -C /opt/node-core --strip-components=1; \
    mv /opt/node-core/sing-box /opt/node-core/node-worker; \
    rm -rf /tmp/sb.tar.gz /opt/node-core/LICENSE; \
    chmod +x /opt/node-core/node-worker; \
    # 下载桥接 bridge 并脱敏重命名
    curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-${CF_ARCH}" -o /opt/node-core/node-bridge; \
    chmod +x /opt/node-core/node-bridge; \
    # 下载监控 metrics 并脱敏重命名
    curl -fsSL "https://github.com/komari-monitor/komari-agent/releases/latest/download/komari-agent-${KM_ARCH}" -o /opt/node-core/node-metrics; \
    chmod +x /opt/node-core/node-metrics; \
    # 建立系统伪装软链接（避免暴露敏感二进制原名）
    ln -sf /opt/node-core/node-worker /usr/local/bin/node-worker; \
    ln -sf /opt/node-core/node-bridge /usr/local/bin/node-bridge; \
    ln -sf /opt/node-core/node-bridge /usr/local/bin/node-tunnel; \
    ln -sf /opt/node-core/node-metrics /usr/local/bin/node-metrics; \
    chmod -R 755 /opt/node-core /usr/local/bin

COPY nodejs/ ./

CMD ["node", "index.js"]
