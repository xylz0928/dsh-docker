# syntax=docker/dockerfile:1
# dsh-docker — 官方 @deepseek-ai/dsh 的容器化打包。
# 双版本号：DSH_IMAGE_VERSION（本仓库打包版本）与 DSH_VERSION（所打包的官方 dsh 版本），
# 两者同时写进镜像 tag（见 .github/workflows/build.yml）与 OCI 标签。
# 层序注意：写入版本信息的 RUN 与 LABEL 放在 COPY 之后 —— 只改 DSH_GIT_REV 的
# 重建只重算末尾几层，apt/npm 缓存保持命中。
ARG NODE_IMAGE=node:24-bookworm-slim
FROM ${NODE_IMAGE}

# 官方 dsh 版本，取自仓库根 dsh-version 文件；打包版本取自 VERSION。
ARG DSH_VERSION=0.3.0-rc.5
ARG DSH_IMAGE_VERSION=1.2.4
ARG DSH_GIT_REV=unknown

ENV DEBIAN_FRONTEND=noninteractive \
    TZ=Asia/Shanghai \
    HOME=/home/dsh

# 运行期依赖：
#   bubblewrap    dsh 的文件沙箱（dsh-sandbox-local 的 Linux runner，容器内回落 landlock）
#   git/openssh   会话内 git 操作与 GitHub 远端
#   gh/glab       GitHub / GitLab CLI；gh 支持运行时传入 GH_TOKEN
#   iproute2      启动时探测容器 IP（dsh 拒绝绑定通配地址）
#   python3       entrypoint 生成受信 authority 覆盖层
#   tini          PID 1，信号转发
# 开发工具集：按近一周容器内实际调用中的缺失报错取证补齐：
#   jq/rsync/wget/file/zstd/xxd/ping/dnsutils  缺失命令高频报错（command not found）
#   python3-venv/python3-pip/python3-yaml      venv ensurepip 缺失、pip 缺失、YAML 解析
#   tree/zip/unzip/patch/less/nc/bzip2/xz/bc/sqlite3  通用基础命令补齐
RUN apt-get update && apt-get install -y --no-install-recommends \
      bc \
      bind9-dnsutils \
      bubblewrap \
      bzip2 \
      ca-certificates \
      curl \
      file \
      gh \
      git \
      iproute2 \
      iputils-ping \
      jq \
      less \
      netcat-openbsd \
      openssh-client \
      patch \
      procps \
      python3 \
      python3-pip \
      python3-venv \
      python3-yaml \
      rsync \
      sqlite3 \
      tini \
      tree \
      tzdata \
      unzip \
      wget \
      xxd \
      xz-utils \
      zip \
      zstd \
    && rm -rf /var/lib/apt/lists/*

# Bookworm 不提供 glab：安装上游固定版本并验证归档摘要。
RUN set -eu; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) sha=122d79b077a23cebe169e9fc529b2fb94dcb7591babf9dfd6ece0ef32ef12b3c ;; \
      arm64) sha=1ba946e3599f9a32ffde4726c11aa9a24e7640ae80c6933a03e754e5600767b5 ;; \
      *) echo "Unsupported glab architecture: $arch" >&2; exit 1 ;; \
    esac; \
    archive="$(mktemp)"; \
    curl -fsSL --retry 3 -o "$archive" "https://gitlab.com/gitlab-org/cli/-/releases/v1.140.0/downloads/glab_1.140.0_linux_${arch}.tar.gz"; \
    printf '%s  %s\n' "$sha" "$archive" | sha256sum -c -; \
    tar -xzf "$archive" -C /usr/local/bin --strip-components=1 bin/glab; \
    rm -f "$archive"

# pnpm：`dsh plugin --profile web add` 会把参数原样转发给 pnpm（缺了会报
# "pnpm was not found"），版本对齐原主机（12.21.0 / lockfileVersion 9.0）。
RUN npm install -g \
      --allow-scripts=pnpm,@deepseek-ai/dsh-subprocess-local,koffi,node-pty,protobufjs \
      "@deepseek-ai/dsh@${DSH_VERSION}" pnpm@12.21.0 --no-audit --no-fund \
    && npm cache clean --force

# 数据目录骨架：/home/dsh 由 compose 的具名卷与挂载覆盖，这里只保证挂载点存在。
# 以 uid1000(node) 运行：与 hermes 同 uid → 共享 skills / agent-ssh 卷属主直配；
# 宿主 root key 不再挂载（ssh 走 agent-ssh 卷专用 key）。passwd home 对齐 /home/dsh，
# ssh 的 ~ 展开（认 passwd 不认 $HOME）才与 $HOME 一致。
RUN mkdir -p /home/dsh/.dsh/plugins /home/dsh/.ssh /workspace \
    && usermod -d /home/dsh node \
    && chown -R 1000:1000 /home/dsh /workspace

COPY payload/ /opt/dsh-docker/
COPY plugin/ /opt/dsh-docker/plugin/
RUN chmod 755 /opt/dsh-docker/entrypoint.sh && \
    chmod 644 /opt/dsh-docker/token-injector.js

# 镜像版本信息，供设置页「Docker DSH」区块读取（含构建提交号）。
RUN mkdir -p /etc/dsh && \
    printf 'DSH_PACK_VERSION=%s\nDSH_OFFICIAL_VERSION=%s\nDSH_GIT_REV=%s\n' \
      "${DSH_IMAGE_VERSION}" "${DSH_VERSION}" "${DSH_GIT_REV}" > /etc/dsh/image-info

LABEL org.opencontainers.image.title="dsh-docker" \
      org.opencontainers.image.description="DeepSeek Harness (dsh) web GUI, packaged for Docker" \
      org.opencontainers.image.version="${DSH_IMAGE_VERSION}" \
      org.opencontainers.image.revision="${DSH_GIT_REV}" \
      org.opencontainers.image.source="https://github.com/xylz0928/dsh-docker" \
      io.dsh.official-version="${DSH_VERSION}" \
      io.dsh.pack-version="${DSH_IMAGE_VERSION}"

WORKDIR /workspace

# 3081 = 注入代理（反代指向的端口）；3080 = dsh web 本体（仅容器内可达）
EXPOSE 3080 3081

# 健康探测走不存在的路径：injector→dsh 全链路存活时 dsh 返回 404，
# 与首页 GET / 不同，该路径不会触发设备凭据签发，探测本身不产生副作用
# （首页探测每 30s 签发一条凭据，会持续膨胀 .credentials.yaml）。
# 判定：拿到 2xx–4xx 即健康；5xx（injector 上游不可达返回 502）或
# 连不上 injector（000）即不健康。
HEALTHCHECK --interval=30s --timeout=6s --start-period=45s --retries=3 \
  CMD sh -c 'c=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "http://127.0.0.1:${DSH_INJECTOR_PORT:-3081}/healthz-nonexistent"); [ "$c" -ge 200 ] && [ "$c" -lt 500 ]'

# 以 uid1000(node) 运行（2026-06 迁移）：entrypoint 的 root 专属块已移除，
# 全部数据面卷属主已归一 1000；docker exec 默认用户也随之为 1000。
USER node

ENTRYPOINT ["/usr/bin/tini", "--", "/opt/dsh-docker/entrypoint.sh"]
