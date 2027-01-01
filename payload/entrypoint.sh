#!/usr/bin/env bash
# dsh-docker entrypoint — 组装容器内的 dsh web 运行环境：
#   1. 探测容器 IP（dsh 拒绝绑定通配地址，必须给一个本机接口的具体 IP）
#   2. 由 DSH_PUBLIC_URL / DSH_TRUSTED_HOSTS 生成 cordis --patch 覆盖层
#      （受信反代、监听地址；覆盖层在 cordis.patch.yml 之后应用）
#   3. 启动 dsh web + token 注入代理，捕获 launch token 供注入代理使用
#   4. 任一子进程退出即整体退出，交给容器 restart 策略拉起
set -euo pipefail

# 透传：docker run <image> <cmd> 时直接执行命令（排障/一次性任务用），不进启动编排。
if [[ $# -gt 0 ]]; then
  exec "$@"
fi

log() { printf '[entrypoint] %s\n' "$*"; }

: "${HOME:=/home/dsh}"
: "${DSH_WEB_PORT:=3080}"
: "${DSH_INJECTOR_PORT:=3081}"
: "${DSH_PUBLIC_URL:=}"        # 例：https://dsh.mydomain.com:20443/ —— 用户自己的反代链接
: "${DSH_TRUSTED_HOSTS:=}"     # 额外受信 authority，逗号或空格分隔
: "${DSH_WEB_HOST:=}"          # 留空 = 自动探测容器 IP
: "${TZ:=Asia/Shanghai}"

URL_FILE="${DSH_URL_FILE:-/tmp/dsh-launch-url}"
LOG_FILE="/tmp/dsh-web.log"
OVERLAY="/tmp/cordis.docker.patch.yml"

# ---------------------------------------------------------------- 1. 监听地址
# 优先取默认路由网卡的地址：host 网络模式下 scope global 还包含 docker0/br-*
# 等172.x 桥接地址，盲目取第一个会把 dsh 绑到桥接 IP 导致局域网不可达。
if [[ -z "$DSH_WEB_HOST" ]]; then
  DEV="$(ip -4 route show default 2>/dev/null \
    | awk '{ for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit } }')"
  if [[ -n "$DEV" ]]; then
    DSH_WEB_HOST="$(ip -4 -o addr show dev "$DEV" scope global 2>/dev/null \
      | awk '{ split($4, a, "/"); print a[1] }' | head -n1 || true)"
  fi
fi
if [[ -z "$DSH_WEB_HOST" ]]; then
  DSH_WEB_HOST="$(ip -4 -o addr show scope global 2>/dev/null \
    | awk '{ split($4, a, "/"); print a[1] }' | head -n1 || true)"
fi
if [[ -z "$DSH_WEB_HOST" ]]; then
  log "FATAL: 探测不到容器 IP，请显式设置 DSH_WEB_HOST"
  exit 1
fi
log "web bind: ${DSH_WEB_HOST}:${DSH_WEB_PORT}  tz=${TZ}"

# ---------------------------------------------------------------- 2. 受信 authority
mapfile -t TRUSTED < <(python3 - "$DSH_PUBLIC_URL" "$DSH_TRUSTED_HOSTS" "$DSH_WEB_HOST" <<'PY'
import os
import sys
from urllib.parse import urlsplit

pub, extra, ip = sys.argv[1], sys.argv[2], sys.argv[3]
out = []

def add(value):
    value = (value or "").strip()
    if value and value not in out:
        out.append(value)

if pub:
    try:
        parts = urlsplit(pub)
        if parts.hostname:
            add(parts.hostname)
            if parts.port:
                add(f"{parts.hostname}:{parts.port}")
    except Exception:
        pass
add(ip)
add("127.0.0.1")
add("localhost")
add(os.uname().nodename)
for token in extra.replace(",", " ").split():
    add(token)
print("\n".join(out))
PY
)

{
  echo "# 由 dsh-docker entrypoint 生成：容器环境覆盖层（cordis.patch.yml 之后应用）"
  echo "# 设置页「Docker DSH」分区（插件 dsh-docker，安装校验见下）"
  echo "- insert:"
  echo "    - id: docker-dsh"
  echo "      name: 'dsh-docker'"
  echo "- id: webserver"
  echo "  config:"
  echo "    host: '${DSH_WEB_HOST}'"
  echo "    port: ${DSH_WEB_PORT}"
  echo "- id: connection"
  echo "  config:"
  echo "    trustedHosts:"
  for host in "${TRUSTED[@]}"; do
    echo "      - '${host}'"
  done
  echo "    cookieMaxAgeDays: 3650"
} > "$OVERLAY"
log "trustedHosts: ${TRUSTED[*]}"

# ---------------------------------------------------------------- 2b. 同步插件自身的 trustedHosts
# dsh-connect-workbuddy 的卡片路由有独立 Host/Origin 门禁（issue #261），不读宿主的
# connection.trustedHosts：反代部署下 DSH 主页面正常，但卡片所有 /plugins/... 请求
# 返回 403 {"error":"host-not-trusted"}，导致「网页登录 / 扫码登录」按钮不出现。
# 这里把同一份受信 authority 幂等合并进插件 config，用户只需维护 DSH_PUBLIC_URL /
# DSH_TRUSTED_HOSTS 一处。patch 的 config 是整对象覆盖，因此只定点改插件那一段，
# 保留用户其余插件配置与注释。
python3 - "$HOME/.dsh/profiles/web/cordis.patch.yml" "${TRUSTED[@]}" <<'PY'
import os, re, stat, sys
from urllib.parse import urlsplit

path = sys.argv[1]
profile = os.path.dirname(path)

def canonical(entry):
    """只保留插件 assertTrustedAuthority 接受的裸 host[:port] authority。"""
    v = entry.strip()
    if not v or any(c.isspace() for c in v) or "://" in v or "/" in v or "@" in v:
        return None
    if v.lower() in ("0.0.0.0", "[::]"):
        return None
    try:
        p = urlsplit("http://" + v)
        if not p.hostname or p.path not in ("", "/") or p.query or p.fragment:
            return None
    except ValueError:
        return None
    return v

want = [e for e in (canonical(x) for x in sys.argv[2:]) if e]
try:
    with open(path, encoding="utf-8") as f:
        original = f.read()
except FileNotFoundError:
    original = None

lines = original.splitlines(keepends=True) if original is not None else []
start = next((i for i, l in enumerate(lines) if l.strip() == "- id: dsh-connect-workbuddy"), None)
if start is not None:
    cfg = next((i for i in range(start, min(start + 5, len(lines))) if lines[i].rstrip() == "  config:"), None)
    if cfg is None:
        print("[entrypoint] plugin trustedHosts sync: config block missing, skipped")
        raise SystemExit(0)
    end = next((i for i in range(cfg + 1, len(lines)) if lines[i].startswith("- id: ")), len(lines))
    block = lines[cfg + 1:end]
    t_idx = next((i for i, l in enumerate(block) if l.rstrip() == "    trustedHosts:"), None)
    old = []
    if t_idx is not None:
        j = t_idx + 1
        while j < len(block) and re.match(r"^      - ", block[j]):
            old.append(block[j].strip()[2:].strip())
            j += 1
        del_end = j
    else:
        del_end = 0
    out = list(old)
    for e in want:
        if e not in out:
            out.append(e)
    head = block[:t_idx] if t_idx is not None else []
    tail = block[del_end:] if t_idx is not None else block
    new_lines = lines[:cfg + 1] + head + ["    trustedHosts:\n"] + [f"      - {e}\n" for e in out] + tail + lines[end:]
elif os.path.isdir(os.path.join(profile, "node_modules", "dsh-connect-workbuddy")):
    # 插件已安装但 patch 里还没有它的配置段：补一个只含 trustedHosts 的段。
    new_lines = lines + (["\n"] if lines and not lines[-1].endswith("\n") else [])
    new_lines += ["- id: dsh-connect-workbuddy\n", "  name: dsh-connect-workbuddy\n", "  config:\n", "    trustedHosts:\n"]
    new_lines += [f"      - {e}\n" for e in want]
    out = list(want)
else:
    print("[entrypoint] plugin trustedHosts sync: plugin not installed, skipped")
    raise SystemExit(0)

updated = "".join(new_lines)
if original is not None and updated == original:
    print("[entrypoint] plugin trustedHosts: up to date")
    raise SystemExit(0)

st = os.stat(path)
tmp = path + ".tmp-entrysync"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(updated)
os.chown(tmp, st.st_uid, st.st_gid)
os.chmod(tmp, stat.S_IMODE(st.st_mode))
os.replace(tmp, path)
print(f"[entrypoint] plugin trustedHosts synced ({len(out)} authorities)")
PY

# 环境快照：设置页「Docker DSH」区块经 /docker-dsh/info 展示
export DSH_WEB_HOST
export DSH_TRUSTED_HOSTS_EFFECTIVE="${TRUSTED[*]}"
# 运行中 dsh 版本（dsh -V 只打印版本即退出，不初始化 profile）
export DSH_RUNNING_VERSION="$(dsh -V 2>/dev/null | tail -n 1 || true)"

# ---------------------------------------------------------------- 3. ssh 客户端骨架
# ssh 客户端骨架：配置与数据全部落 $HOME/.ssh（通常由数据卷挂载提供；缺失时按
# 下述兜底模板初始化；known_hosts 缺失时由 ssh 首次连接 accept-new 学习）。
SSH_DIR="$HOME/.ssh"
mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"
if [[ ! -f "$SSH_DIR/config" ]]; then
  cat > "$SSH_DIR/config" <<'EOF'
# 容器默认 ssh 客户端配置（兜底模板；运行时真配置由 agent-ssh 卷挂载提供）。
# 身份=卷内 id_rsa（agent 专用）。环境特定内容（终端 host key 绕过等）属本机
# 数据，存放于卷内 config，不随镜像分发。
Host *
    IdentityFile ~/.ssh/id_rsa
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
    UserKnownHostsFile ~/.ssh/known_hosts
    ServerAliveInterval 30
EOF
  chmod 600 "$SSH_DIR/config"
fi

# ---------------------------------------------------------------- 4. git 全局配置
# bind 挂载的仓库属主可能与容器内进程不一致，放行 dubious ownership。
if [[ -z "$(git config --global --get-all safe.directory 2>/dev/null || true)" ]]; then
  git config --global safe.directory '*'
fi

# ---------------------------------------------------------------- 5. 设置页「Docker DSH」插件
PLUGIN_DIR="/opt/dsh-docker/plugin"
want="$(node -p "require('${PLUGIN_DIR}/package.json').version" 2>/dev/null || true)"
have="$(node -p "require('${HOME}/.dsh/profiles/web/node_modules/dsh-docker/package.json').version" 2>/dev/null || true)"
install_plugin() {
  # 版本不一致时先移除再装：file: 依赖仅凭 spec 无法保证内容刷新
  dsh plugin --profile web remove dsh-docker >/dev/null 2>&1 || true
  dsh plugin --profile web add "file:${PLUGIN_DIR}"
}
if [[ -z "$want" ]]; then
  log "WARN: 找不到插件包 ${PLUGIN_DIR}，设置页 Docker DSH 分区将缺失"
elif [[ "$have" != "$want" ]]; then
  log "dsh-docker plugin: ${have:-not installed} -> ${want}"
  if ! install_plugin; then
    # 卷内 node_modules 可能记录着另一环境的 store 绝对路径 → ERR_PNPM_UNEXPECTED_STORE：
    # 按 lockfile 在容器内重建链接（pnpm install）后重试一次。
    log "首次安装失败，pnpm install 重链后重试（store 路径差异）"
    if dsh plugin --profile web install && install_plugin; then
      log "dsh-docker plugin installed after store relink"
    else
      log "WARN: 插件安装失败（设置页 Docker DSH 分区将缺失），不阻断启动"
    fi
  fi
else
  log "dsh-docker plugin: ${have} (up to date)"
fi

# ---------------------------------------------------------------- 6. 清理上次异常退出留下的锁
# 容器被停止时进程可能正持锁刷新凭据，SIGKILL 令 finally 清理来不及执行，
# 数据卷里会残留 .lock / .holder-* 文件。上游按记录的 PID 判活，而容器每次
# 启动的 PID 分配相同，残留记录的 PID 恰好会被新进程复用 → 锁永远判为
# "他人持有"，凭据插件激活失败（launch token 缺失、控制连接 SERVER_CREDENTIALS_BUSY）。
# 此处执行时本容器内尚无其它实例，满足上游"所有实例停止后再删"的前置条件。
stale_locks=0
for f in "$HOME/.dsh/.credentials.yaml.lock" \
         "$HOME/.dsh/.ds-harness-remote-migration"/credential-refresh-gate.holder-* \
         "$HOME/.dsh/ds-harness-remote"/servers/*/*/*.holder-*; do
  # glob 未命中时字面量不等于存在，-e 兜底；marker 文件（gate/refresh-lock 本体）不在匹配范围内
  if [[ -e "$f" ]]; then rm -f "$f" && stale_locks=$((stale_locks + 1)); fi
done
log "stale locks cleaned: ${stale_locks}"

# ---------------------------------------------------------------- 7. 组装并启动 dsh
# --patch 必须紧跟 profile 名（root 解析器在遇到第一个未知选项后把剩余参数全部
# 透传给 web 应用，应用不认识 --patch → "unknown option"）。
ARGS=(web --patch "$OVERLAY" --no-open --host "$DSH_WEB_HOST" --port "$DSH_WEB_PORT")
[[ -n "$DSH_PUBLIC_URL" ]] && ARGS+=(--public-url "$DSH_PUBLIC_URL")
for host in "${TRUSTED[@]}"; do ARGS+=(--trusted-host "$host"); done

rm -f "$URL_FILE"
: > "$LOG_FILE"
dsh "${ARGS[@]}" > "$LOG_FILE" 2>&1 &
DSH_PID=$!

# 落盘启动 URL（含 launch token）→ 注入代理的 token 来源；只写 0600 文件，不打印 token。
(
  for _ in $(seq 1 120); do
    # http 与 https 都收：launch token 行的 scheme 跟随 --public-url / 监听协议，
    # 无 TLS 的部署（纯 http 反代或本地测试）下只有 http 形式可捕获。
    tok="$(grep -oE 'https?://[^[:space:]]*token=[A-Za-z0-9_-]+' "$LOG_FILE" 2>/dev/null | tail -n 1 || true)"
    if [[ -n "$tok" ]]; then
      umask 077
      printf '%s\n' "$tok" > "$URL_FILE.tmp.$$" && mv -f "$URL_FILE.tmp.$$" "$URL_FILE"
      log "launch url captured"
      exit 0
    fi
    sleep 1
  done
  log "WARN: 120s 内未捕获 launch token"
) &
CAP_PID=$!

# dsh 日志同时镜像到容器 stdout，便于 docker logs / Portainer 查看
tail -n +1 -f "$LOG_FILE" &
TAIL_PID=$!

# ---------------------------------------------------------------- 8. 注入代理
DSH_URL_FILE="$URL_FILE" \
DSH_UPSTREAM_HOST="$DSH_WEB_HOST" \
DSH_UPSTREAM_PORT="$DSH_WEB_PORT" \
DSH_LISTEN_HOST="${DSH_INJECTOR_HOST:-0.0.0.0}" \
DSH_LISTEN_PORT="$DSH_INJECTOR_PORT" \
node /opt/dsh-docker/token-injector.js &
INJ_PID=$!

log "dsh=$DSH_PID injector=$INJ_PID (injector :${DSH_INJECTOR_PORT} -> ${DSH_WEB_HOST}:${DSH_WEB_PORT})"

terminate() {
  kill "$DSH_PID" "$INJ_PID" "$CAP_PID" "$TAIL_PID" 2>/dev/null || true
}
trap terminate TERM INT

# 任一常驻子进程退出即整体退出 → docker restart 策略拉起全新一套
wait -n "$DSH_PID" "$INJ_PID" "$TAIL_PID" || true
log "a supervised process exited; shutting down"
terminate
wait || true
exit 1
