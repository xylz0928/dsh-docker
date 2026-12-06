#!/usr/bin/env bash
# 把 shared volume 里的 agent 专用公钥（dsh-skills 卷 .agent-ssh/id_agent.pub）
# 幂等推送到各已知目的地的 authorized_keys，并用私钥回连验证。
#
# 背景：dsh 与 hermes 共用这一把专用密钥（属主 1000，双容器 uid1000 直接可读）；
# 宿主 /root/.ssh 的 root key 不再挂载给任何容器（凭据属主不为迁就消费者改属主）。
# key 轮换：替换卷内 .agent-ssh/id_agent{,.pub}（及宿主 /home/zz/.ssh/id_agent）
# 后重跑本脚本即可全网重推。
#
# 用法：
#   ./scripts/trust-agent-key.sh              # 推送全部"无特殊红线"目标 + 已单独授权目标
#   ./scripts/trust-agent-key.sh <name>...    # 只推指定目标（name 见 TARGETS）
# 红线：PVE1/PVE2/红线6 隔离终端/云节点 的授权状态见 dsh-openwrt-zed skill 主文件；
#       本脚本默认不含 PVE2 与云节点，PVE1 与红线6 隔离终端须用户当次明确授权后以参数点名。
set -uo pipefail
cd "$(dirname "$0")/.."
# 本机环境数据（节点清单等）在 gitignored 的 local.env，不入库
if [[ -f ./local.env ]]; then set -a; source ./local.env; set +a; fi
declare -p TARGETS >/dev/null 2>&1 || { echo "FATAL: local.env 未提供 TARGETS 节点清单"; exit 1; }

AK="/home/dsh/.dsh/skills/.agent-ssh/id_agent"
[[ -f "$AK.pub" ]] || { echo "FATAL: $AK.pub 不存在"; exit 1; }
PUB="$(cat "$AK.pub")"

# 万能钥匙通道（宿主 root key，容器内挂载）；仅用于"追加新公钥"这一被授权动作
MASTER=(-i /root/.ssh/id_rsa -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=6)
# OpenWrt/dropbear：host key 频繁变化（固件重置），按 nodes.md 约定绕过
OW=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
# dhost：绕过其损坏的 ssh_config.d（nodes.md §7）
DH=(-F /dev/null -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=6)

# 节点清单（含各目标地址）属本机环境数据，由 local.env 提供 TARGETS 数组。

# 默认白名单（仅无特殊红线的目标）；PVE1/PVE2/红线6 隔离终端/云节点须显式点名
DEFAULT_OK=("compile" "b1-1" "b1-2" "b1-3" "b1-12" "b1-13" "b1-14" "b1-102" "b1-103"
            "b1-ya" "b1-ya4" "b2-248" "b2-249" "b2-254" "b2-253" "pve-ya" "nas" "dhost")

append_cmd() { # $1=class  → 远端幂等追加命令
  case "$1" in
    ow) printf '%s' "mkdir -p /root/.ssh; grep -qF dsh-hermes-agent /root/.ssh/authorized_keys 2>/dev/null || echo '$PUB' >> /root/.ssh/authorized_keys; if [ -d /etc/dropbear ]; then grep -qF dsh-hermes-agent /etc/dropbear/authorized_keys 2>/dev/null || echo '$PUB' >> /etc/dropbear/authorized_keys; fi; echo APPEND_OK" ;;
    zz|dhost) printf '%s' "grep -qF dsh-hermes-agent /home/zz/.ssh/authorized_keys 2>/dev/null || echo '$PUB' >> /home/zz/.ssh/authorized_keys; echo APPEND_OK" ;;
    *)  printf '%s' "mkdir -p /root/.ssh; grep -qF dsh-hermes-agent /root/.ssh/authorized_keys 2>/dev/null || echo '$PUB' >> /root/.ssh/authorized_keys; echo APPEND_OK" ;;
  esac
}

# 选择目标
declare -a PICK=()
if [[ $# -gt 0 ]]; then PICK=("$@"); else PICK=("${DEFAULT_OK[@]}"); fi

printf '%-8s %-6s %-20s %-8s %s\n' NAME USER HOST APPEND VERIFY
fail=0
for row in "${TARGETS[@]}"; do
  IFS='|' read -r name user host port class <<<"$row"
  keep=0
  for p in "${PICK[@]}"; do [[ "$p" == "$name" ]] && keep=1; done
  [[ $keep == 1 ]] || continue

  po=(); [[ -n "$port" ]] && po=(-p "$port")
  case "$class" in
    ow)   mopt=("${MASTER[@]}" "${OW[@]}") ;;
    dhost)mopt=("${DH[@]}") ;;
    *)    mopt=("${MASTER[@]}") ;;
  esac

  ap="$(ssh "${mopt[@]}" "${po[@]}" "$user@$host" "$(append_cmd "$class")" 2>&1)"
  aps=$?
  if [[ $aps -eq 0 && "$ap" == *APPEND_OK* ]]; then aps=OK; else aps="FAIL(${ap//$'\n'/ } )"; fail=1; fi

  case "$class" in
    ow)   vopt=("${OW[@]}") ;;
    dhost)vopt=("${DH[@]}") ;;
    *)    vopt=() ;;
  esac
  vr="$(ssh -i "$AK" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=6 "${vopt[@]}" "${po[@]}" "$user@$host" 'echo AGENT_KEY_OK' 2>&1)"
  vrs=$?
  if [[ $vrs -eq 0 && "$vr" == *AGENT_KEY_OK* ]]; then vrs=OK; else vrs="FAIL(${vr//$'\n'/ } )"; fail=1; fi

  printf '%-8s %-6s %-20s %-8s %s\n' "$name" "$user" "$host$([[ -n $port ]] && echo ":$port")" "$aps" "$vrs"
done
exit $fail
