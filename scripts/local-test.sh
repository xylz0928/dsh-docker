#!/usr/bin/env bash
# 本地升级验证（不触碰正式环境）：
#   用 local-test 镜像起独立容器 dsh-test —— 独立卷（dsh-*，由正式卷复制而来）、
#   独立端口（宿主 127.0.0.1:13081，正式环境用 3080/3081）、独立工作目录，
#   正式容器 dsh 与它的卷在整个过程中只读不写。
#
# 用法（在有 docker 的宿主 dhost 上，或本机经 local.env 的 DHOST 远程执行）：
#   ./scripts/local-test.sh build     # 本地构建 local-test / <pack>-dsh<ver> 镜像
#   ./scripts/local-test.sh up        # 建测试卷（首次从正式卷复制）并起 dsh-test
#   ./scripts/local-test.sh verify    # 功能断言（注入代理/围栏/版本信息/插件/数据）
#   ./scripts/local-test.sh logs      # dsh-test 日志尾部
#   ./scripts/local-test.sh down      # 停并删 dsh-test 容器（保留测试卷）
#   ./scripts/local-test.sh purge     # 再删测试卷（仅测试数据，需显式执行）
set -euo pipefail
cd "$(dirname "$0")/.."

# 本机私有配置（gitignored）：DHOST 等
if [[ -f ./local.env ]]; then set -a; source ./local.env; set +a; fi

CONTAINER="${TEST_CONTAINER:-dsh-test}"
BASE="${TEST_BASE:-http://127.0.0.1:13081}"
VOLUMES=(dsh-test-config dsh-test-data dsh-test-plugins dsh-test-skills agent-ssh-test)
# 正式卷 → 测试卷（首次 up 时复制，之后测试卷自用，不再同步）
declare -A SRC=(
  [dsh-test-config]=dsh-config
  [dsh-test-data]=dsh-data
  [dsh-test-plugins]=dsh-plugins
  [dsh-test-skills]=dsh-skills
  [agent-ssh-test]=agent-ssh
)
WORKDIR_TEST=/mnt/docker-files/dsh/workspace-test
# 远程执行（无本地 docker）时，仓库在宿主上的同一份工作区路径
REPO_ON_HOST="${REPO_ON_HOST:-/mnt/docker-files/dsh/workspace/docker/dsh-docker}"

# 有 docker 就地执行，否则经 DHOST 远程执行（本容器内无 docker CLI）
if command -v docker >/dev/null 2>&1; then
  run() { bash -c "$*"; }
else
  : "${DHOST:?local.env 缺少 DHOST}"
  run() { ssh -o BatchMode=yes -o ServerAliveInterval=30 "$DHOST" "$*"; }
fi

pack() { tr -d '[:space:]' < VERSION; }
dshv() { tr -d '[:space:]' < dsh-version; }
tag()  { echo "ghcr.io/xylz0928/dsh-docker:$(pack)-dsh$(dshv)"; }

case "${1:-}" in
build)
  REV="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
  # 有 docker 就地构建；否则在宿主上构建（宿主侧用 REPO_ON_HOST 路径，本地路径它不认识）
  REPO_DIR="$PWD"
  command -v docker >/dev/null 2>&1 || REPO_DIR="$REPO_ON_HOST"
  run "cd '$REPO_DIR' && docker build \
    --build-arg DSH_VERSION=$(dshv) \
    --build-arg DSH_IMAGE_VERSION=$(pack) \
    --build-arg DSH_GIT_REV=$REV \
    -t $(tag) -t ghcr.io/xylz0928/dsh-docker:local-test ."
  echo "built: $(tag) (pack=$(pack) dsh=$(dshv) rev=$REV)"
  ;;

up)
  run "docker rm -f $CONTAINER 2>/dev/null || true"
  # 测试卷：首次从正式卷复制（正式卷只读），已存在则直接复用
  for v in "${VOLUMES[@]}"; do
    if run "docker volume inspect $v >/dev/null 2>&1"; then
      echo "卷 $v 已存在，复用"
    else
      echo "卷 $v 不存在，从 ${SRC[$v]} 复制"
      run "docker volume create $v >/dev/null && \
           docker run --rm -v ${SRC[$v]}:/src:ro -v $v:/dst alpine cp -a /src/. /dst/"
    fi
  done
  run "mkdir -p $WORKDIR_TEST"
  # 独立端口：宿主只绑 127.0.0.1:13081（注入代理）；容器内 web 3080 / 注入 3081 与正式同号但
  # 网络命名空间隔离（bridge），与正式宿主端口无冲突。
  run "docker run -d --name $CONTAINER \
    --restart no \
    -p 127.0.0.1:13081:3081 \
    -e TZ=Asia/Shanghai \
    -e DSH_PUBLIC_URL=$BASE/ \
    -e DSH_TRUSTED_HOSTS=127.0.0.1:13081,localhost:13081 \
    -e DSH_WEB_PORT=3080 \
    -e DSH_INJECTOR_PORT=3081 \
    -e DSH_PUBLISHED_BIND=127.0.0.1:13081 \
    -e DSH_REMOTE_WEBRTC_BACKEND=werift \
    -v dsh-test-config:/home/dsh \
    -v dsh-test-data:/home/dsh/.dsh \
    -v dsh-test-plugins:/home/dsh/.dsh/plugins \
    -v dsh-test-skills:/home/dsh/.dsh/skills \
    -v agent-ssh-test:/home/dsh/.ssh \
    -v $WORKDIR_TEST:/home/dsh/coding \
    $(tag)"
  echo "已启动 $CONTAINER（镜像 $(tag)）；日志: ./scripts/local-test.sh logs"
  ;;

verify)
  # 断言与 scripts/verify.sh 同源，但目标是 dsh-test / $BASE，且版本字段按本次打包校验
  JAR="$(mktemp)"; trap 'rm -f "$JAR"' EXIT
  fail=0
  ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; }
  bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=1; }
  echo "== 1. 容器 =="
  if run "docker ps --format '{{.Names}}\t{{.Status}}\t{{.Image}}' | grep -q '^$CONTAINER[[:space:]]'"; then
    ok "$(run "docker ps --format '{{.Names}} {{.Status}} {{.Image}}' --filter name=^$CONTAINER$")"
  else
    bad "$CONTAINER 未运行"
    run "docker ps -a --filter name=^$CONTAINER$ --format '{{.Names}} {{.Status}} {{.Image}}'" || true
  fi

  echo "== 2. 正式环境未受影响 =="
  if run "docker ps --format '{{.Names}}\t{{.Status}}' | grep -q '^dsh[[:space:]]'"; then
    ok "正式容器 dsh 仍在运行: $(run "docker ps --format '{{.Status}}' --filter name=^dsh$")"
  else
    bad "正式容器 dsh 不在运行（严重）"
  fi

  echo "== 3. 注入代理（launch token 换 cookie）=="
  code="$(curl -sS -o /dev/null -w '%{http_code}' -c "$JAR" "$BASE/" || echo 000)"
  [[ "$code" == "303" || "$code" == "200" ]] && ok "GET / -> $code" || bad "GET / -> $code（期望303/200）"
  code="$(curl -sS -o /dev/null -w '%{http_code}' -b "$JAR" -c "$JAR" -L --max-redirs 5 "$BASE/" || echo 000)"
  [[ "$code" == "200" ]] && ok "带 cookie 跟随重定向 -> 200" || bad "带 cookie 跟随 -> $code"

  echo "== 4. 受信 Host 围栏 =="
  code="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Host: 127.0.0.1:13081' "$BASE/api" || echo 000)"
  [[ "$code" == "401" ]] && ok "受信 Host(127.0.0.1:13081) -> 401" || bad "受信 Host -> $code（期望401）"
  code="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Host: evil.example.com' "$BASE/api" || echo 000)"
  [[ "$code" == "403" ]] && ok "未受信 Host -> 403" || bad "未受信 Host -> $code（期望403）"

  echo "== 4b. WorkBuddy 卡片路由（插件独立 trustedHosts）=="
  code="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Host: 127.0.0.1:13081' -H "Origin: $BASE" "$BASE/plugins/dsh-connect-workbuddy/usage?action=get" || echo 000)"
  [[ "$code" == "200" ]] && ok "插件卡片 Host(127.0.0.1:13081) -> 200" || bad "插件卡片 -> $code（期望200，检查 trustedHosts 同步）"

  echo "== 5. 版本信息 =="
  info="$(curl -sS -b "$JAR" "$BASE/docker-dsh/info" || true)"
  if echo "$info" | grep -q "\"packVersion\":\"$(pack)\"" && \
     echo "$info" | grep -q "\"officialVersion\":\"$(dshv)\"" && \
     echo "$info" | grep -q "\"runningVersion\":\"$(dshv)\""; then
    ok "/docker-dsh/info -> pack=$(pack) official=$(dshv) running=$(dshv)"
  else
    bad "/docker-dsh/info -> ${info:0:300}"
  fi
  latest="$(curl -sS -b "$JAR" "$BASE/docker-dsh/latest" || true)"
  echo "$latest" | grep -q '"version"' && ok "/docker-dsh/latest -> $latest" || bad "/docker-dsh/latest -> ${latest:0:200}"

  echo "== 6. 插件与启动日志 =="
  if run "docker exec $CONTAINER node -p \"require('/home/dsh/.dsh/profiles/web/node_modules/dsh-docker/package.json').version\"" >/dev/null 2>&1; then
    ok "dsh-docker 插件已装入 profile"
  else
    bad "dsh-docker 插件未装入 profile"
  fi
  logs="$(run "docker logs $CONTAINER 2>&1" || true)"
  for pat in 'dsh-docker plugin' 'trustedHosts' 'injector'; do
    if printf '%s\n' "$logs" | grep -F -- "$pat" >/dev/null; then ok "日志含 [$pat]"; else bad "日志缺 [$pat]"; fi
  done
  if echo "$logs" | grep -qiE 'error|FATAL' | grep -vq 'error-code\|no error'; then
    echo "  NOTE 日志中含 error 行："
    echo "$logs" | grep -iE 'error|FATAL' | tail -n 5 | sed 's/^/        /'
  fi

  echo "== 7. 真实数据路径（正式卷复制件）=="
  sess="$(run "docker exec $CONTAINER sh -c 'ls /home/dsh/.dsh/sessions 2>/dev/null | wc -l'")"
  [[ "${sess:-0}" -gt 0 ]] && ok "会话目录 $sess 个（数据卷复制件已挂载）" || bad "会话目录为空"
  api="$(curl -sS -b "$JAR" "$BASE/api" -o /dev/null -w '%{http_code}' || true)"
  echo "  NOTE /api -> $api（401=围栏放行待认证，正常）"

  echo
  [[ $fail -eq 0 ]] && echo "全部通过。" || echo "存在失败项。"
  exit $fail
  ;;

logs)   run "docker logs --tail 120 $CONTAINER" ;;
status) run "docker ps -a --filter name=^$CONTAINER$ --format '{{.Names}} {{.Status}} {{.Image}}'" ;;
down)   run "docker rm -f $CONTAINER" ;;
purge)  run "docker volume rm ${VOLUMES[@]} && rm -rf $WORKDIR_TEST" && echo "测试卷与测试工作目录已删除" ;;
*)      sed -n 2,14p "$0"; exit 1 ;;
esac
