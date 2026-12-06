#!/usr/bin/env bash
# dsh 迁移切换脚本 —— uid1000 + local-mig 镜像（commit 8ad1d79）
#
# 设计要点：本脚本在宿主 dhost 上以 setsid nohup 独立运行，**不依赖 dsh 容器**，
# 容器重建（会话中断）不会杀死本脚本；所有提权操作经 docker run(容器root) 完成
# （宿主 zz 无 sudo）。结果同时写日志与报告文件。
#
# 用法（由发射会话启动，或手动）：
#   nohup setsid bash /mnt/docker-files/dsh/workspace/docker/dsh-docker/scripts/dsh-cutover.sh \
#     </dev/null >/dev/null 2>&1 &
set -u
# 本机环境数据在 gitignored 的 local.env
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [[ -f "$SCRIPT_DIR/../local.env" ]]; then set -a; source "$SCRIPT_DIR/../local.env"; set +a; fi
: "${TEST_NODE:?local.env 缺少 TEST_NODE}"
LOG=/home/zz/dsh-mig-cutover.log
RPT=/mnt/docker-files/dsh/workspace/dsh-mig-cutover-report.txt
say() { echo "[$(date -Is)] $*" | tee -a "$LOG" "$RPT"; }
fail() { say "FAIL: $*"; say "—— 中止。诊断与回滚见本报告尾部。"; exit 1; }

say "==== dsh cutover START (repo commit 8ad1d79; 旧镜像 1.0.7-dsh0.2.2-rc.5=66ddcf45) ===="

say "[0] 预检"
docker image inspect ghcr.io/xylz0928/dsh-docker:local-mig >/dev/null 2>&1 || fail "local-mig 镜像缺失"
docker image inspect ghcr.io/xylz0928/dsh-docker:1.0.7-dsh0.2.2-rc.5 >/dev/null 2>&1 \
  || say "WARN: 回滚镜像 1.0.7 不在本地（回滚时需重新拉取）"
say "预检通过"

say "[1] 数据终扫归一 1000（清掉旧会话最后残留）"
docker run --rm -v dsh-config:/v alpine chown -R 1000:1000 /v || fail "chown dsh-config"
docker run --rm -v dsh-data:/v alpine chown -R 1000:1000 /v || fail "chown dsh-data"
docker run --rm -v dsh-skills:/v alpine chown -R 1000:1000 /v || fail "chown dsh-skills"
say "root 残留: config=$(docker run --rm -v dsh-config:/v alpine sh -c 'find /v -user root | wc -l') \
data=$(docker run --rm -v dsh-data:/v alpine sh -c 'find /v -user root | wc -l') \
skills=$(docker run --rm -v dsh-skills:/v alpine sh -c 'find /v -user root | wc -l')"

say "[2] 交接窗口 30s（让发射会话完成输出；随后执行切换，该会话将中断）"
sleep 30

say "[3] Portainer 部署 DSH_IMAGE_TAG=local-mig"
cd /mnt/docker-files/dsh/workspace/docker/dsh-docker || fail "cd repo"
DSH_IMAGE_TAG=local-mig ./scripts/portainer-deploy.sh > /tmp/cutover-deploy.out 2>&1
rc=$?
tail -5 /tmp/cutover-deploy.out | tee -a "$LOG" "$RPT" >/dev/null
[ $rc -eq 0 ] || fail "deploy.sh 退出码 $rc"
say "deploy 已提交，等待新容器落定..."

say "[4] 等待新容器（镜像=local-mig 且编排完成）"
ok=0 st="" img=""
for i in $(seq 1 80); do
  img=$(docker inspect -f '{{.Config.Image}}' dsh 2>/dev/null || true)
  st=$(docker inspect -f '{{.State.Status}}' dsh 2>/dev/null || true)
  if [ "$img" = "ghcr.io/xylz0928/dsh-docker:local-mig" ] && [ "$st" = running ] \
     && docker logs dsh 2>&1 | grep -q "injector :"; then
    say "UP_OK image=$img 耗时 $((i*3))s"; ok=1; break
  fi
  sleep 3
done
if [ $ok -ne 1 ]; then
  say "未落定（最后 status=$st img=$img），容器日志尾部："
  docker logs dsh 2>&1 | tail -30 | tee -a "$LOG" "$RPT" >/dev/null
  fail "新容器未在 240s 内就绪"
fi

say "[5] 切换后终扫（新容器已停写 root 文件，此扫为最后一次）"
docker run --rm -v dsh-config:/v alpine chown -R 1000:1000 /v
docker run --rm -v dsh-data:/v alpine chown -R 1000:1000 /v
say "root 残留(终): config=$(docker run --rm -v dsh-config:/v alpine sh -c 'find /v -user root | wc -l') \
data=$(docker run --rm -v dsh-data:/v alpine sh -c 'find /v -user root | wc -l')"

say "[6] 验证"
V() { say "  $1 = $2"; }
V image        "$(docker inspect -f '{{.Config.Image}}' dsh 2>&1)"
V image_id     "$(docker inspect -f '{{.Image}}' dsh 2>&1)"
V uid          "$(docker exec dsh id -u 2>&1)"
V web_3080     "$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1:3080/ || echo 000)"
V injector_3081 "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:3081/ || echo 000)"
V credentials  "$(docker exec dsh sh -c 'head -c 4 /home/dsh/.dsh/.credentials.yaml >/dev/null 2>&1 && echo READABLE_OK || echo FAIL')"
V ssh_identity "$(docker exec dsh ssh -o BatchMode=yes -o ConnectTimeout=6 $TEST_NODE echo CUTOVER_SSH_OK 2>&1 | tail -1)"
V git_clean    "$(docker exec dsh git -C /home/dsh/coding/docker/dsh-docker status --short 2>&1 | wc -l) 个未提交变更(应为0)"
V plugin_ver   "$(docker exec dsh node -p "require('/home/dsh/.dsh/profiles/web/node_modules/dsh-docker/package.json').version" 2>&1)"

# 原目的终验：双向 skill 共享
docker exec dsh sh -c 'echo cutover-ok > /home/dsh/.dsh/skills/.cutover-test' 2>/dev/null
V hermes_reads_dsh_new_file "$(docker exec -u hermes hermes sh -c 'cat /opt/data/skills/shared/.cutover-test 2>/dev/null || echo FAIL')"
docker exec dsh rm -f /home/dsh/.dsh/skills/.cutover-test 2>/dev/null
docker exec -u hermes hermes sh -c 'echo hermes-ok > /opt/data/skills/shared/.cutover-test2' 2>/dev/null
V dsh_reads_hermes_file "$(docker exec dsh sh -c 'cat /home/dsh/.dsh/skills/.cutover-test2 2>/dev/null || echo FAIL')"
docker exec -u hermes hermes sh -c 'rm -f /opt/data/skills/shared/.cutover-test2' 2>/dev/null

V hermes_up    "$(docker inspect -f '{{.State.Status}}' hermes 2>&1) / dashboard $(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:9119/ || echo 000)"

say "==== dsh cutover DONE ===="
say "回滚（如需）：cd docker/dsh-docker && git revert 8ad1d79 && DSH_IMAGE_TAG=1.0.7-dsh0.2.2-rc.5 ./scripts/portainer-deploy.sh"
say "（属主无需回滚：root 进程读写 1000 属主文件无障碍）"
