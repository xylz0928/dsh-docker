#!/usr/bin/env bash
# dsh 共享 .ssh 切换 —— agent-ssh 卷改挂 ~/.ssh（repo commit ecaf411）
# 独立于 dsh 容器运行（setsid nohup）；容器重建不中断本脚本；结果落日志与报告。
set -u
# 本机环境数据在 gitignored 的 local.env
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [[ -f "$SCRIPT_DIR/../local.env" ]]; then set -a; source "$SCRIPT_DIR/../local.env"; set +a; fi
: "${TEST_NODE:?local.env 缺少 TEST_NODE}"
: "${DHOST:?local.env 缺少 DHOST}"
LOG=/home/zz/dsh-shared-ssh.log
RPT=/mnt/docker-files/dsh/workspace/dsh-shared-ssh-report.txt
say() { echo "[$(date -Is)] $*" | tee -a "$LOG" "$RPT"; }
fail() { say "FAIL: $*"; say "—— 中止。诊断/回滚见报告尾部。"; exit 1; }

say "==== shared-.ssh switch START (dsh commit ecaf411; hermes 已切换并验证通过) ===="
say "[0] 预检：local-mig 镜像"
docker image inspect ghcr.io/xylz0928/dsh-docker:local-mig >/dev/null 2>&1 || fail "local-mig 镜像缺失"
say "[1] 交接窗口 45s（发射会话完成输出后执行；该会话将中断）"
sleep 45
say "[2] 部署 DSH_IMAGE_TAG=local-mig（compose 挂载变更 → 重建容器）"
cd /mnt/docker-files/dsh/workspace/docker/dsh-docker || fail "cd repo"
DSH_IMAGE_TAG=local-mig ./scripts/portainer-deploy.sh > /tmp/ss-deploy.out 2>&1
rc=$?
tail -3 /tmp/ss-deploy.out | tee -a "$LOG" "$RPT" >/dev/null
[ $rc -eq 0 ] || fail "deploy rc=$rc"
say "[3] 等待新容器（镜像 local-mig + 编排完成）"
ok=0
for i in $(seq 1 80); do
  img=$(docker inspect -f '{{.Config.Image}}' dsh 2>/dev/null || true)
  st=$(docker inspect -f '{{.State.Status}}' dsh 2>/dev/null || true)
  if [ "$img" = "ghcr.io/xylz0928/dsh-docker:local-mig" ] && [ "$st" = running ] \
     && docker logs dsh 2>&1 | grep -q "injector :"; then
    say "UP_OK 耗时 $((i*3))s"; ok=1; break
  fi
  sleep 3
done
if [ $ok -ne 1 ]; then
  say "未就绪（最后 img=$img st=$st），日志尾部："
  docker logs dsh 2>&1 | tail -30 | tee -a "$LOG" "$RPT" >/dev/null
  fail "新容器未在 240s 内就绪"
fi

say "[4] 验证"
V() { say "  $1 = $2"; }
V uid           "$(docker exec dsh id -u 2>&1)"
V mount         "$(docker inspect -f '{{range .Mounts}}{{.Destination}} {{end}}' dsh 2>&1 | grep -o '/home/dsh/.ssh' || echo MISSING)"
V identity      "$(docker exec dsh ssh -G $TEST_NODE 2>/dev/null | grep -i '^identityfile' | head -1)"
V known_hosts   "$(docker exec dsh sh -c 'wc -l < /home/dsh/.ssh/known_hosts' 2>&1) 条（合并种子83+）"
V live_ssh      "$(docker exec dsh ssh -o BatchMode=yes -o ConnectTimeout=6 $TEST_NODE echo DSH_SHARED_SSH_OK 2>&1 | tail -1)"
V configless    "$(docker exec dsh ssh -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes $TEST_NODE echo DSH_CONFIGLESS_OK 2>&1 | tail -1)"
V dhost_channel "$(docker exec dsh ssh -o BatchMode=yes -o ConnectTimeout=6 $DHOST echo DHOST_OK 2>&1 | tail -1)"
V web_3080      "$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1:3080/ || echo 000)"
V credentials   "$(docker exec dsh sh -c 'head -c 4 /home/dsh/.dsh/.credentials.yaml >/dev/null 2>&1 && echo READABLE_OK || echo FAIL')"
docker exec dsh sh -c 'echo shared-ssh-ok > /home/dsh/.dsh/skills/.ss-test' 2>/dev/null
V hermes_reads_dsh_file "$(docker exec -u hermes hermes sh -c 'cat /opt/data/skills/shared/.ss-test 2>/dev/null || echo FAIL')"
docker exec dsh rm -f /home/dsh/.dsh/skills/.ss-test 2>/dev/null
V hermes_up      "$(docker inspect -f '{{.State.Status}}' hermes 2>&1)"

say "==== shared-.ssh switch DONE ===="
say "轮换单点：替换 agent-ssh 卷内 id_rsa{,.pub}（+ 宿主源 /home/zz/.ssh/id_agent）后重跑 trust-agent-key.sh"
say "回滚：dsh 侧 git revert ecaf411 并回退 hermes compose 挂载行，双栈重部署（原 .ssh 在各自数据卷内完好未删）"
