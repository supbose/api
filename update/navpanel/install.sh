#!/usr/bin/env bash
# 打包时注入：源码包默认地址（仍可用 NAVPANEL_ARCHIVE_URL 或 --archive 覆盖）
export NAVPANEL_ARCHIVE_URL="${NAVPANEL_ARCHIVE_URL:-https://qsw.us.ci/update/navpanel/navpanel.tar.gz}"
# 打包时注入：源码包 SHA256（默认校验；--sha256 覆盖，--no-sha256 显式跳过）
export NAVPANEL_ARCHIVE_SHA256="${NAVPANEL_ARCHIVE_SHA256:-5853b29860a12951b7cac42fae0cd61b010ca054e11c354c5ecf1b823d053911}"
# NavPanel 一键安装 / 升级脚本（HTML 版生产部署）
#
# 两种用法：
#   1) 仓库内执行（会拷贝当前源码）
#        sudo bash deploy/install.sh                      # 默认装到 /opt/navpanel
#        sudo bash deploy/install.sh --port 8080          # 换监听端口
#        sudo bash deploy/install.sh --data-dir /data/nav # 换数据目录（默认 /var/lib/navpanel）
#   2) 一行命令远程安装（脚本被单独下载时自动拉源码）
#        curl -fsSL <install.sh 地址> -o install.sh && bash install.sh <管理员口令>
#        curl -fsSL <install.sh 地址> | bash -s -- <管理员口令>
#        curl -fsSL <install.sh 地址> | bash        # 全默认安装，口令随机生成并写入 .env（不在终端回显）
#     源码包地址：打包时注入的 export NAVPANEL_ARCHIVE_URL（可用 --archive 覆盖）
#     没有地址就直接报错退出，不回退仓库直链、也不 git clone
#
# 已安装过再次执行 = 升级：代码覆盖、依赖更新、前端重建、服务重启；.env 与数据目录不动
# （除非显式 --force 重建 .env）。
#
# 安全默认：随机生成 SECRET_KEY 与管理员口令、.env 权限 600、系统默认只读 +
# 仅数据目录可写；访客模式默认关闭，登录后可在「⚙ 面板设置 → 站点信息」里开启。

set -euo pipefail

SERVICE_NAME="navpanel"
INSTALL_DIR="${INSTALL_DIR:-/opt/navpanel}"
DATA_DIR="${DATA_DIR:-/var/lib/navpanel}"
PORT="${PORT:-8000}"
RUN_USER="${RUN_USER:-navpanel}"
ADMIN_USERNAME="${ADMIN_USERNAME:-admin}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
PIP_INDEX="${PIP_INDEX:-}"
CREATE_USER=1
AUTO_APT=1
CHECK_DEPS=0
PYTHON_BIN_OVERRIDE="${PYTHON_BIN:-}"
PYTHON_MIN_MAJOR=3
PYTHON_MIN_MINOR=11
INSTALL_SERVICE=1
INSTALL_DEPS=1
START_SERVICE=1
FORCE_ENV=0

SCRIPT_PATH="${BASH_SOURCE[0]:-}"
if [[ -n "$SCRIPT_PATH" && -f "$SCRIPT_PATH" ]]; then
  SOURCE_DIR="$(cd "$(dirname "$SCRIPT_PATH")/.." && pwd)"
else
  SOURCE_DIR=""   # 通过管道执行（curl | bash），没有脚本文件路径
fi
ARCHIVE_URL="${NAVPANEL_ARCHIVE_URL:-}"
TMP_SOURCE=""
POSITIONAL_PASSWORD=0
# 发布包会在第 3 行注入 NAVPANEL_ARCHIVE_SHA256：下载源码包后默认校验，
# 不依赖用户手工抄 SHA256SUMS。--sha256 覆盖，--no-sha256 显式跳过。
SHA256_EXPECT="${NAVPANEL_ARCHIVE_SHA256:-}"
SHA256_EXPLICIT=0
ARCHIVE_URL_EXPLICIT=0
# 升级快照：只覆盖代码 / .env / systemd 单元，数据目录与 venv 保持不动
SNAPSHOT_ROOT="${NAVPANEL_UPGRADE_BACKUP_DIR:-/var/backups/navpanel}"
KEEP_SNAPSHOTS=3
ROLLBACK_DIR=""
UPGRADE_ACTIVE=0
UNIT_PATH="/etc/systemd/system/${SERVICE_NAME}.service"
BACKUP_UNIT_PATH="/etc/systemd/system/${SERVICE_NAME}-backup.service"
BACKUP_TIMER_PATH="/etc/systemd/system/${SERVICE_NAME}-backup.timer"
SYSTEMCTL_BIN=""

# 安装向导入口：显式 --wizard；或在交互终端里无参数执行（且向导脚本就位）。
# 管道 / CI（stdin 不是 TTY）保持原有静默安装，不会被向导拦住。
if [[ -n "${SOURCE_DIR:-}" && -f "$SOURCE_DIR/deploy/install-wizard.sh" ]]; then
  if [[ "${1:-}" == "--wizard" ]]; then
    shift
    exec bash "$SOURCE_DIR/deploy/install-wizard.sh" "$@"
  fi
  if [[ $# -eq 0 && -t 0 ]]; then
    exec bash "$SOURCE_DIR/deploy/install-wizard.sh"
  fi
fi

log() { printf '\033[32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[警告]\033[0m %s\n' "$*"; }
die() { printf '\033[31m[失败]\033[0m %s\n' "$*" >&2; exit 1; }

# 统一的退出清理：临时源码目录始终删除；升级中途失败则回滚代码与配置。
on_exit() {
  local status=$?
  trap - EXIT
  if [[ -n "$TMP_SOURCE" && -d "$TMP_SOURCE" ]]; then
    rm -rf -- "$TMP_SOURCE" || true
  fi
  if [[ $status -ne 0 && $UPGRADE_ACTIVE -eq 1 && -n "$ROLLBACK_DIR" ]]; then
    warn "升级失败（退出码 $status），正在从快照回滚代码与配置…"
    if rollback_upgrade; then
      warn "已回滚到升级前状态：$ROLLBACK_DIR（数据目录与 venv 未改动）"
    else
      warn "自动回滚失败，请手动从 $ROLLBACK_DIR 恢复"
    fi
  fi
  exit "$status"
}
trap on_exit EXIT

snapshot_upgrade() {
  # 首次安装没有旧代码，不需要快照；原地升级同样会先存一份。
  [[ -f "$INSTALL_DIR/app/main.py" ]] || return 0
  mkdir -p "$SNAPSHOT_ROOT" || die "无法创建升级备份目录：$SNAPSHOT_ROOT"
  local stamp dir
  stamp="$(date +%Y%m%d-%H%M%S)-$$"
  dir="$SNAPSHOT_ROOT/upgrade-$stamp"
  mkdir -p "$dir" || die "无法创建升级快照目录：$dir"
  tar -C "$INSTALL_DIR" -cf "$dir/code.tar" \
    --exclude=.git --exclude=.venv --exclude=data --exclude=dist/release \
    --exclude=dist/publish --exclude=__pycache__ --exclude=.pytest_cache \
    --exclude=frontend/node_modules --exclude=frontend/dist --exclude='*.zip' . \
    || die "升级快照失败：$dir/code.tar"
  # 记录升级前顶层条目，回滚时据此删掉新版本多出来的文件
  ( cd "$INSTALL_DIR" && find . -mindepth 1 -maxdepth 1 ! -name .venv ! -name data -printf '%f\n' ) \
    > "$dir/toplevel.txt" || die "升级快照清单生成失败：$dir/toplevel.txt"
  if [[ -f "$UNIT_PATH" ]]; then
    cp -p "$UNIT_PATH" "$dir/unit" || die "升级快照失败：$UNIT_PATH"
  fi
  if [[ -f "$BACKUP_UNIT_PATH" ]]; then
    cp -p "$BACKUP_UNIT_PATH" "$dir/backup-unit" || die "升级快照失败：$BACKUP_UNIT_PATH"
  fi
  if [[ -f "$BACKUP_TIMER_PATH" ]]; then
    cp -p "$BACKUP_TIMER_PATH" "$dir/backup-timer" || die "升级快照失败：$BACKUP_TIMER_PATH"
  fi
  ROLLBACK_DIR="$dir"
  UPGRADE_ACTIVE=1
  log "升级前快照：$dir（代码 / .env / systemd 单元；数据与 venv 不动）"
  # 只保留最近 N 份快照，避免长期占用磁盘
  local old
  while IFS= read -r old; do
    if [[ -n "$old" && "$old" == "$SNAPSHOT_ROOT"/upgrade-* ]]; then
      rm -rf -- "$old"
    fi
  done < <(ls -1dt "$SNAPSHOT_ROOT"/upgrade-* 2>/dev/null | tail -n +$((KEEP_SNAPSHOTS + 1)))
}

rollback_upgrade() {
  local snap="$ROLLBACK_DIR" work name current
  [[ -d "$snap" && -f "$snap/code.tar" ]] || return 1
  work="$(mktemp -d 2>/dev/null)" || return 1
  tar -C "$work" -xf "$snap/code.tar" || { rm -rf -- "$work"; return 1; }
  # 删除新版本引入的顶层文件；.venv 与 data 不参与回滚
  while IFS= read -r name; do
    if [[ "$name" == .venv || "$name" == data ]]; then
      continue
    fi
    current="$INSTALL_DIR/$name"
    [[ -e "$current" ]] || continue
    grep -Fxq -- "$name" "$snap/toplevel.txt" || rm -rf -- "$current"
  done < <(cd "$INSTALL_DIR" && find . -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null)
  tar -C "$work" -cf - . | tar -C "$INSTALL_DIR" -xf - || { rm -rf -- "$work"; return 1; }
  rm -rf -- "$work"
  if [[ -f "$snap/unit" ]]; then
    cp -p "$snap/unit" "$UNIT_PATH" || return 1
    [[ -n "$SYSTEMCTL_BIN" ]] && "$SYSTEMCTL_BIN" daemon-reload >/dev/null 2>&1 || true
  fi
  if [[ -f "$snap/backup-unit" ]]; then
    cp -p "$snap/backup-unit" "$BACKUP_UNIT_PATH" || return 1
  fi
  if [[ -f "$snap/backup-timer" ]]; then
    cp -p "$snap/backup-timer" "$BACKUP_TIMER_PATH" || return 1
  fi
  if [[ -n "$SYSTEMCTL_BIN" && $INSTALL_SERVICE -eq 1 && $START_SERVICE -eq 1 ]]; then
    "$SYSTEMCTL_BIN" restart "$SERVICE_NAME" >/dev/null 2>&1 \
      || warn "回滚后服务重启失败，请手动执行：systemctl restart $SERVICE_NAME"
  fi
  return 0
}

# 有些环境（systemd 精简 PATH、cron、容器）里 /usr/sbin 不在 PATH，先找 PATH 再找常见绝对路径
detect_cmd() { # detect_cmd 名称 [候选绝对路径...] → 输出可执行路径
  local name="$1" candidate
  shift
  if command -v "$name" >/dev/null 2>&1; then command -v "$name"; return 0; fi
  for candidate in "$@"; do
    [[ -x "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
  done
  return 1
}

# ------- Python 版本探测（requirements 要求 3.11+） -------
python_ok() { # python_ok <解释器> → 版本是否达到下限
  "$1" -c 'import sys; raise SystemExit(0 if sys.version_info[:2] >= (3, 11) else 1)' >/dev/null 2>&1
}

detect_python() {
  local explicit="${PYTHON_BIN_OVERRIDE:-}" c p
  if [[ -n "$explicit" ]]; then
    python_ok "$explicit" && { printf '%s' "$explicit"; return 0; }
    return 1
  fi
  for c in python3.13 python3.12 python3.11 python3; do
    p="$(detect_cmd "$c" "/usr/bin/$c" "/usr/local/bin/$c" "/opt/$c/bin/$c" 2>/dev/null || true)"
    [[ -n "$p" ]] || continue
    python_ok "$p" && { printf '%s' "$p"; return 0; }
  done
  return 1
}

# 各发行版里 Python 3.11+ 的包名（源里没有的包由 install_pkgs 逐个跳过）
python_pkg_candidates() { # python_pkg_candidates <包管理器> → 每行一个包名
  case "$1" in
    apt-get)        printf '%s\n' python3.12-venv python3.11-venv ;;
    dnf|yum|zypper) printf '%s\n' python3.12 python3.11 ;;
    apk)            printf '%s\n' python3 ;;
  esac
}

os_release_pretty() { # 发行版名称；报错时用来说明这台机器能装什么
  local name=""
  if [[ -r /etc/os-release ]]; then
    name="$(. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-${NAME:-}}")"
  fi
  printf '%s' "${name:-未知发行版}"
}

ensure_python() { # 系统里没有 3.11+ 时用包管理器补一个，成功则回填 PYTHON_BIN
  local mgr cand=()
  if [[ -n "${PYTHON_BIN:-}" ]] && python_ok "$PYTHON_BIN"; then return 0; fi
  if [[ -n "$PYTHON_BIN_OVERRIDE" ]]; then
    warn "PYTHON_BIN 指定的解释器版本不达标：$("$PYTHON_BIN_OVERRIDE" -V 2>&1)，不做自动替换"
    return 1
  fi
  mgr="$(detect_pkg_mgr || true)"
  if [[ -z "$mgr" ]]; then
    warn "未识别包管理器（apt-get/dnf/yum/apk/zypper），无法自动安装 Python ${PYTHON_MIN_MAJOR}.${PYTHON_MIN_MINOR}+"
    return 1
  fi
  if [[ $AUTO_APT -eq 0 ]]; then
    warn "已禁用自动安装（--no-auto-deps），不自动安装 Python ${PYTHON_MIN_MAJOR}.${PYTHON_MIN_MINOR}+"
    return 1
  fi
  mapfile -t cand < <(python_pkg_candidates "$mgr")
  if [[ ${#cand[@]} -eq 0 ]]; then return 1; fi
  log "系统里没有 Python ${PYTHON_MIN_MAJOR}.${PYTHON_MIN_MINOR}+，用 $mgr 尝试安装：${cand[*]}"
  install_pkgs "$mgr" "${cand[@]}" || warn "候选包没装全，继续复查解释器"
  PYTHON_BIN="$(detect_python || true)"
  if [[ -n "$PYTHON_BIN" ]]; then
    log "已装好 Python ${PYTHON_MIN_MAJOR}.${PYTHON_MIN_MINOR}+：$PYTHON_BIN（$("$PYTHON_BIN" -V 2>&1)）"
    return 0
  fi
  return 1
}

# ------- 依赖自检与按需安装（缺什么装什么） -------
dep_have() { detect_cmd "$@" >/dev/null 2>&1; }

detect_pkg_mgr() {
  local m
  for m in apt-get dnf yum apk zypper; do
    command -v "$m" >/dev/null 2>&1 && { printf '%s' "$m"; return 0; }
  done
  return 1
}

pkg_name_for() { # pkg_name_for <依赖> <包管理器> → 包名（空串表示该系统没有对应包）
  case "$1:$2" in
    python3:*)                                        printf 'python3' ;;
    venv:apt-get)                                     printf 'python3-venv' ;;
    venv:dnf|venv:yum|venv:zypper)                    printf 'python3-pip' ;;
    venv:apk)                                         printf 'py3-pip' ;;
    useradd:apt-get)                                  printf 'passwd' ;;
    useradd:dnf|useradd:yum)                          printf 'shadow-utils' ;;
    useradd:zypper)                                   printf 'shadow' ;;
    useradd:apk)                                      printf 'shadow' ;;
    systemctl:apt-get|systemctl:dnf|systemctl:yum|systemctl:zypper) printf 'systemd' ;;
    systemctl:apk)                                    printf '' ;;
    curl:*)                                           printf 'curl' ;;
    tar:*)                                            printf 'tar' ;;
    sha256sum:apt-get|sha256sum:dnf|sha256sum:yum|sha256sum:zypper|sha256sum:apk) printf 'coreutils' ;;
    *)                                                printf '' ;;
  esac
}

pkg_install_many() { # pkg_install_many <包管理器> <包...>（一次装多个，失败返回非零）
  local mgr="$1"
  shift
  [[ $# -gt 0 ]] || return 0
  case "$mgr" in
    apt-get) DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null 2>&1 ;;
    dnf)     dnf install -y -q "$@" >/dev/null 2>&1 ;;
    yum)     yum install -y -q "$@" >/dev/null 2>&1 ;;
    apk)     apk add --no-cache "$@" >/dev/null 2>&1 ;;
    zypper)  zypper --non-interactive install "$@" >/dev/null 2>&1 ;;
    *)       return 1 ;;
  esac
}

install_pkgs() { # install_pkgs <包管理器> <包...>（批量失败就逐个装，能装的照装）
  local mgr="$1" p rc=0
  shift
  [[ $# -gt 0 ]] || return 0
  if [[ -z "$mgr" ]]; then warn "未识别包管理器，无法自动安装：$*"; return 1; fi
  if [[ "$mgr" == "apt-get" ]]; then
    apt-get update -qq >/dev/null 2>&1 || warn "apt-get update 失败，继续尝试安装"
  fi
  if pkg_install_many "$mgr" "$@"; then
    log "已安装：$*"
    return 0
  fi
  # 候选清单里可能有不存在的包（如 22.04 没有 python3.12），逐个装，能装的照装
  for p in "$@"; do
    if pkg_install_many "$mgr" "$p"; then
      log "已安装：$p"
    else
      warn "安装 $p 失败（跳过）"
      rc=1
    fi
  done
  return $rc
}

ensure_deps() { # 检查运行依赖，缺什么装什么；--check-deps 只查，--no-auto-deps 只提示
  local mgr missing=() pkgs=() uniq=() p pkg ver exists
  mgr="$(detect_pkg_mgr || true)"

  [[ -n "${PYTHON_BIN:-}" ]] || missing+=("python3")
  if [[ -n "${PYTHON_BIN:-}" ]] && ! "$PYTHON_BIN" -c 'import ensurepip' >/dev/null 2>&1; then
    missing+=("venv")
  fi
  dep_have curl || missing+=("curl")
  dep_have tar || missing+=("tar")
  if [[ -n "$SHA256_EXPECT" ]] && ! dep_have sha256sum; then
    missing+=("sha256sum")
  fi
  if [[ $CREATE_USER -eq 1 ]] && ! dep_have useradd /usr/sbin/useradd /sbin/useradd; then
    missing+=("useradd")
  fi
  if [[ $INSTALL_SERVICE -eq 1 ]] && ! dep_have systemctl /usr/bin/systemctl /bin/systemctl; then
    missing+=("systemctl")
  fi

  if [[ ${#missing[@]} -eq 0 ]]; then
    log "依赖检查通过：python3 + venv、curl、tar 以及运行所需命令都已就绪"
    if [[ $CHECK_DEPS -eq 1 ]]; then exit 0; fi
    return 0
  fi

  log "缺少依赖：${missing[*]}"
  if [[ $CHECK_DEPS -eq 1 ]]; then
    warn "--check-deps：只做检查，未安装任何包（包管理器：${mgr:-未识别}）"
    return 1
  fi

  for p in "${missing[@]}"; do
    pkg="$(pkg_name_for "$p" "$mgr")"
    [[ -n "$pkg" ]] && pkgs+=("$pkg")
  done
  if [[ "$mgr" == "apt-get" && -n "${PYTHON_BIN:-}" && " ${missing[*]} " == *" venv "* ]]; then
    ver="$("$PYTHON_BIN" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
    [[ -n "$ver" ]] && pkgs+=("python${ver}-venv")
  fi
  for p in "${pkgs[@]}"; do
    exists=0
    for pkg in "${uniq[@]}"; do [[ "$pkg" == "$p" ]] && { exists=1; break; }; done
    [[ $exists -eq 0 ]] && uniq+=("$p")
  done
  pkgs=("${uniq[@]}")

  if [[ $AUTO_APT -eq 0 ]]; then
    die "已禁用自动安装（--no-auto-deps）：请先手动安装 ${missing[*]}（例：${mgr:-apt-get} install -y ${pkgs[*]:-${missing[*]}}）再重跑"
  fi
  [[ -n "$mgr" ]] || die "未识别包管理器（apt-get/dnf/yum/apk/zypper），请手动安装：${missing[*]}"
  log "使用 $mgr 安装：${pkgs[*]}"
  install_pkgs "$mgr" "${pkgs[@]}" || warn "部分包安装失败，继续按现有能力尝试"

  [[ -n "${PYTHON_BIN:-}" ]] || PYTHON_BIN="$(detect_cmd python3 /usr/bin/python3 /usr/local/bin/python3 || true)"
  [[ -n "${PYTHON_BIN:-}" ]] || die "python3 仍未就绪：请手动安装 python3 后重跑"
  if ! "$PYTHON_BIN" -c 'import ensurepip' >/dev/null 2>&1; then
    "$PYTHON_BIN" -m ensurepip --upgrade >/dev/null 2>&1 || true
  fi
  "$PYTHON_BIN" -c 'import ensurepip' >/dev/null 2>&1 \
    || die "venv 缺 ensurepip：手动执行 ${mgr} install -y python3-venv（或 python3.X-venv）后重跑"
  dep_have curl || dep_have wget || die "仍然没有 curl 或 wget：手动安装后重跑"
  log "依赖补齐完成"
}

fetch_to() { # fetch_to URL DEST
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 2 --connect-timeout 10 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -T 15 -O "$2" "$1"
  else
    return 1
  fi
}

fetch_source() {
  TMP_SOURCE="$(mktemp -d 2>/dev/null)" || die "无法创建临时目录（检查 TMPDIR=${TMPDIR:-/tmp} 是否存在且可写）"
  # 清理统一交给 on_exit，避免两处 EXIT trap 互相覆盖
  local tgz="$TMP_SOURCE/src.tar.gz" actual

  # 只认源码包地址：打包产物第 3 行注入，或命令行 --archive 覆盖。
  # 不回退仓库直链、也不 git clone：私有仓库拉不到，只会多绕几圈、把真实原因盖住。
  if [[ -z "$ARCHIVE_URL" ]]; then
    warn "这份 install.sh 里没有源码包地址（缺第 3 行 export NAVPANEL_ARCHIVE_URL）：多半是把仓库的 deploy/install.sh 原样传上了服务器"
    die "缺源码包地址：请上传打包生成的 install.sh（dist/publish/install.sh），或显式指定 bash install.sh --archive https://qsw.us.ci/update/navpanel/navpanel.tar.gz"
  fi

  log "下载源码包：$ARCHIVE_URL"
  fetch_to "$ARCHIVE_URL" "$tgz" 2>/dev/null || die "源码包下载失败：$ARCHIVE_URL（检查地址、权限与网络）"
  tar -tzf "$tgz" >/dev/null 2>&1 || die "下载到的不是有效的 tar.gz：$ARCHIVE_URL（可能是站点兜底页或文件损坏）"

  if [[ -n "$SHA256_EXPECT" ]]; then
    command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum，无法校验下载包"
    actual="$(sha256sum "$tgz" | cut -d' ' -f1)"
    [[ "$actual" == "$SHA256_EXPECT" ]] \
      || die "源码包校验失败：期望 $SHA256_EXPECT，实际 $actual（镜像未更新或文件被替换）"
    log "校验通过：sha256 $actual"
  elif [[ $ARCHIVE_URL_EXPLICIT -eq 1 && $SHA256_EXPLICIT -eq 0 ]]; then
    # 换地址就必须换校验值：否则内置 hash 对应官方包，形同虚设。
    die "用 --archive 指定了自定义源码包地址，但内置校验值对应的是默认包；请用 --sha256 给出该包的 SHA256，或 --no-sha256 明确跳过校验"
  else
    warn "这份 install.sh 未内置源码包校验值，无法验证下载内容完整性（请用打包生成的 install.sh，或显式传 --sha256）"
  fi

  tar -xzf "$tgz" -C "$TMP_SOURCE" || die "解包失败：$ARCHIVE_URL"
  SOURCE_DIR="$(find "$TMP_SOURCE" -mindepth 1 -maxdepth 1 -type d | head -1)"
  [[ -f "$SOURCE_DIR/app/main.py" ]] || die "取到的源码不完整（缺 app/main.py）：$SOURCE_DIR"
  log "源码就绪：$SOURCE_DIR"
}
usage() {
  cat <<'EOF'
NavPanel 一键安装 / 升级脚本（HTML 版生产部署）

两种用法：
  仓库内：  sudo bash deploy/install.sh [参数]
  一行命令：curl -fsSL <install.sh 地址> | bash -s -- [参数] [管理员口令]

脚本被单独下载执行时（当前目录没有 app/main.py、frontend/index.html），
会下载第 3 行内置的源码包地址（export NAVPANEL_ARCHIVE_URL），可用 --archive 覆盖。

没有源码包地址就直接报错退出（不回退仓库直链、也不 git clone）；
把仓库里的 deploy/install.sh 直接传上服务器时必须配 --archive 才能用。

打包生成的 install.sh 会在第 3 行内置源码包地址（export NAVPANEL_ARCHIVE_URL）；
直接把仓库里的 deploy/install.sh 传上服务器没有这一行，需用 --archive 指定。

Python 要求 3.11+（requirements.txt 固定版本）；默认依次找 python3.13/3.12/3.11/python3，
也可以用环境变量指定：PYTHON_BIN=/usr/bin/python3.11 bash install.sh

可选参数：
  --install-dir DIR     代码安装目录，默认 /opt/navpanel
  --data-dir DIR        数据目录（SQLite/图标/背景图），默认 /var/lib/navpanel
  --port PORT           HTTP 监听端口，默认 8000（只监听 127.0.0.1，对外请走反向代理）
  --admin-username NAME 管理员账号名，默认 admin（仅首次创建库时生效）
  --admin-password PWD  管理员口令（兼容旧用法；会进 shell history，不推荐）
  --run-user USER       运行用户，默认 navpanel（--no-user 时不改）
  --pip-index URL       pip 镜像源，例如 https://pypi.tuna.tsinghua.edu.cn/simple
  --archive URL         直接指定源码 tar.gz 地址（换地址须同时给 --sha256 或 --no-sha256）
  --sha256 HEX          校验源码包 SHA256，覆盖打包内置值；不匹配则拒绝安装
  --no-sha256           显式跳过源码包校验（仅用于自建镜像等另有完整性保障的场景）
  --wizard              进入交互式安装向导（安装/卸载、域名与 SSL、镜像源）
  --no-user             不创建系统用户（已自备用户时用）
  --no-systemd          不安装 systemd 单元（只装代码与产物，例如容器内手动启动）
  --no-deps             跳过 pip 安装（离线/已预装依赖）
  --no-auto-apt         等价 --no-auto-deps：缺依赖时只提示，不自动安装
  --no-auto-deps        缺依赖（python3-venv/useradd/curl/tar 等）时只提示，不自动安装
  --check-deps          只检查运行依赖是否齐全并退出（不装包、不改系统）
  --no-start            装完不启动服务
  --force               已存在 .env 时也重建（会重新生成密钥与口令）
  -h, --help            显示本帮助

管理员口令（按推荐顺序）：
  1) 交互终端不带口令参数运行：read -s 提示输入（不回显、不进 history），留空则随机生成
  2) 自动化：sudo env ADMIN_PASSWORD="$ADMIN_PASSWORD" bash install.sh
  3) --admin-password / 位置参数：兼容旧用法，但口令会进 shell history，不推荐

口令只写入 600 权限的 .env，安装结束不回显；需要时用
  grep '^NAVPANEL_ADMIN_PASSWORD=' /opt/navpanel/.env | cut -d= -f2-
读取。
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install-dir) INSTALL_DIR="${2:?缺目录}"; shift 2 ;;
    --data-dir) DATA_DIR="${2:?缺目录}"; shift 2 ;;
    --port) PORT="${2:?缺端口}"; shift 2 ;;
    --admin-username) ADMIN_USERNAME="${2:?缺账号}"; shift 2 ;;
    --admin-password) ADMIN_PASSWORD="${2:?缺口令}"; shift 2 ;;
    --run-user) RUN_USER="${2:?缺用户}"; shift 2 ;;
    --pip-index) PIP_INDEX="${2:?缺地址}"; shift 2 ;;
    --no-user) CREATE_USER=0; shift ;;
    --no-systemd) INSTALL_SERVICE=0; shift ;;
    --no-deps) INSTALL_DEPS=0; shift ;;
    --no-auto-apt|--no-auto-deps) AUTO_APT=0; shift ;;
    --check-deps) CHECK_DEPS=1; shift ;;
    --no-start) START_SERVICE=0; shift ;;
    --force) FORCE_ENV=1; shift ;;
    --archive) ARCHIVE_URL="${2:?缺地址}"; ARCHIVE_URL_EXPLICIT=1; shift 2 ;;
    --sha256) SHA256_EXPECT="${2:?缺校验值}"; SHA256_EXPLICIT=1; shift 2 ;;
    --no-sha256) SHA256_EXPECT=""; SHA256_EXPLICIT=1; shift ;;
    --wizard) : ; shift ;;  # 已在前面 exec，这里兜底
    -h|--help) usage; exit 0 ;;
    -*) die "未知参数：$1（用 --help 看用法）" ;;
    *)
      # 唯一的位置参数当作管理员口令，方便一行命令写成 bash install.sh <口令>
      if [[ $POSITIONAL_PASSWORD -eq 1 || -n "$ADMIN_PASSWORD" ]]; then
        die "多余的位置参数：$1"
      fi
      ADMIN_PASSWORD="$1"
      POSITIONAL_PASSWORD=1
      shift
      ;;
  esac
done

# 换源码包地址就必须换校验值：清掉打包时注入的默认值，强制显式 --sha256 / --no-sha256。
if [[ $ARCHIVE_URL_EXPLICIT -eq 1 && $SHA256_EXPLICIT -eq 0 ]]; then
  SHA256_EXPECT=""
fi

# ---------- 0. 前置检查与依赖 ----------
[[ $CHECK_DEPS -eq 1 || ${EUID:-$(id -u)} -eq 0 ]] || die "需要 root 权限执行（sudo bash deploy/install.sh）"
[[ "$PORT" =~ ^[0-9]+$ ]] || die "端口必须是数字：$PORT"
PYTHON_BIN="$(detect_python || true)"
if [[ -z "$PYTHON_BIN" ]]; then
  ensure_python || true
fi
if [[ -z "$PYTHON_BIN" ]]; then
  CURRENT_PY="$(detect_cmd python3 /usr/bin/python3 /usr/local/bin/python3 || true)"
  if [[ -n "$CURRENT_PY" ]]; then
    warn "本机解释器：$("$CURRENT_PY" -V 2>&1)（$CURRENT_PY），低于 requirements 要求"
  else
    warn "系统里没有 python3"
  fi
  warn "当前系统：$(os_release_pretty)"
  die "需要 Python ${PYTHON_MIN_MAJOR}.${PYTHON_MIN_MINOR}+，自动安装没成功。可按系统任选一条：① Debian/Ubuntu：apt install -y python3.11 python3.11-venv（22.04 自带 3.10，不够用；24.04 自带 3.12）；② RHEL 8+ / 阿里云 Linux 3 / OpenCloudOS：dnf install -y python3.11；③ CentOS 7 源里没有 3.11+（已 EOL）：用 pyenv 装 3.12 后 PYTHON_BIN=~/.pyenv/versions/3.12.*/bin/python3 bash install.sh，或直接用仓库的 Dockerfile 部署（docker compose up -d）。装好再重跑本脚本"
fi
log "使用解释器：$PYTHON_BIN（$("$PYTHON_BIN" -V 2>&1)）"
if ! ensure_deps; then
  if [[ $CHECK_DEPS -eq 1 ]]; then
    warn "依赖检查未通过"
    exit 1
  fi
fi
if [[ -z "$SOURCE_DIR" || ! -f "$SOURCE_DIR/app/main.py" ]]; then
  fetch_source
fi

for item in app/main.py deploy/navpanel.service scripts/serve_html.py requirements.txt; do
  [[ -e "$SOURCE_DIR/$item" ]] || die "源码不完整，缺少 $item；请在仓库根目录执行本脚本"
done
# 前端产物：安装包必须自带本地构建好的 dist/html（服务器与镜像都不做现场编译）
if [[ ! -e "$SOURCE_DIR/dist/html/index.html" ]]; then
  die "源码不完整：缺少 dist/html 产物；请先 npm install && npm run build:html 再打包"
fi

# 运行用户与组
if [[ $CREATE_USER -eq 1 ]]; then
  if ! id -u "$RUN_USER" >/dev/null 2>&1; then
    USERADD_BIN="$(detect_cmd useradd /usr/sbin/useradd /sbin/useradd)" \
      || die "缺少 useradd（Debian/Ubuntu 装 passwd 包；或加 --no-user 跳过用户创建）"
    log "创建系统用户 $RUN_USER"
    "$USERADD_BIN" --system --home-dir "$INSTALL_DIR" --shell /usr/sbin/nologin "$RUN_USER" \
      || die "创建用户失败"
  else
    log "用户 $RUN_USER 已存在，跳过创建"
  fi
  RUN_GROUP="$(id -gn "$RUN_USER")"
else
  RUN_USER="${SUDO_USER:-root}"
  RUN_GROUP="$(id -gn "$RUN_USER")"
  warn "--no-user：以现有用户 $RUN_USER:$RUN_GROUP 运行，systemd 单元保持原 User 设置"
fi

# ---------- 1. 代码就位 ----------
# 升级前留快照：后续任一阶段（复制、pip、配置、systemd、启动自检）失败都会自动回滚
snapshot_upgrade
if [[ "$SOURCE_DIR" == "$(readlink -f "$INSTALL_DIR")" ]]; then
  log "源码已在 $INSTALL_DIR，跳过复制（原地升级）"
else
  log "复制代码到 $INSTALL_DIR"
  mkdir -p "$INSTALL_DIR"
  if RSYNC_BIN="$(detect_cmd rsync /usr/bin/rsync /usr/local/bin/rsync)"; then
    "$RSYNC_BIN" -a --delete \
      --exclude '.git' --exclude '.env' --exclude 'data/' \
      --exclude 'dist/release/' --exclude 'dist/publish/' \
      --exclude '.venv/' --exclude '*.zip' \
      --exclude '__pycache__/' --exclude '.pytest_cache/' \
      --exclude 'frontend/node_modules/' --exclude 'frontend/dist/' \
      "$SOURCE_DIR"/ "$INSTALL_DIR"/
  else
    tar -C "$SOURCE_DIR" -cf - \
      --exclude=.git --exclude=.env --exclude=data --exclude=.venv \
      --exclude=dist/release --exclude=dist/publish \
      --exclude=__pycache__ --exclude=.pytest_cache \
      --exclude=frontend/node_modules --exclude=frontend/dist . \
      | tar -C "$INSTALL_DIR" -xf -
  fi
fi

# ---------- 2. 虚拟环境与依赖 ----------
VENV_DIR="$INSTALL_DIR/.venv"
venv_has_pip() { [[ -x "$VENV_DIR/bin/python" ]] && "$VENV_DIR/bin/python" -m pip --version >/dev/null 2>&1; }
venv_python_ok() { [[ -x "$VENV_DIR/bin/python" ]] && python_ok "$VENV_DIR/bin/python"; }
venv_ok() { venv_has_pip && venv_python_ok; }

# 旧版脚本在 ensurepip 缺失时只建出“有 python、没 pip”的半成品 venv；
# 复用它在 pip 阶段必炸，所以先验 pip，不可用就删掉重建
if [[ -e "$VENV_DIR" ]] && ! venv_ok; then
  if ! venv_python_ok; then
    warn "已有虚拟环境解释器版本不达标（$("$VENV_DIR/bin/python" -V 2>&1)，需要 ${PYTHON_MIN_MAJOR}.${PYTHON_MIN_MINOR}+），删除后重建：$VENV_DIR"
  else
    warn "已有虚拟环境不可用（缺 pip），删除后重建：$VENV_DIR"
  fi
  rm -rf -- "$VENV_DIR" || die "无法删除旧的虚拟环境：$VENV_DIR（请手动删除后重跑）"
fi
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
  log "创建虚拟环境 $VENV_DIR"
  "$PYTHON_BIN" -m venv "$VENV_DIR" || die "创建 venv 失败（Debian/Ubuntu 需先 apt install python3-venv）"
fi
if ! venv_has_pip; then
  log "venv 里没有 pip，用 ensurepip 引导"
  "$VENV_DIR/bin/python" -m ensurepip --upgrade >/dev/null 2>&1 || true
  "$VENV_DIR/bin/python" -m ensurepip --default-pip >/dev/null 2>&1 || true
fi
venv_has_pip || die "venv 里装不出 pip：删除 $VENV_DIR 后重跑，或先 apt install -y python3-venv"

if [[ $INSTALL_DEPS -eq 1 ]]; then
  log "升级 venv 内的 pip / setuptools / wheel（旧 pip 会解析不了新包的元数据）"
  PIP_BOOT=(install -q -U pip setuptools wheel)
  if [[ -n "$PIP_INDEX" ]]; then PIP_BOOT+=(--index-url "$PIP_INDEX"); fi
  "$VENV_DIR/bin/python" -m pip "${PIP_BOOT[@]}" >/dev/null 2>&1 \
    || warn "pip 自升级失败，继续用现有版本装依赖"

  log "安装运行依赖"
  PIP_ARGS=(install -q -c "$INSTALL_DIR/constraints.txt" -r "$INSTALL_DIR/requirements.txt")
  if [[ -n "$PIP_INDEX" ]]; then PIP_ARGS+=(--index-url "$PIP_INDEX"); fi
  if ! "$VENV_DIR/bin/python" -m pip "${PIP_ARGS[@]}"; then
    warn "诊断：python=$("$VENV_DIR/bin/python" -V 2>&1)  pip=$("$VENV_DIR/bin/python" -m pip -V 2>&1 | head -1)  index=${PIP_INDEX:-默认 PyPI}"
    die "pip 安装依赖失败（venv=$VENV_DIR）：上面是 pip 原始报错。若报 no matching distribution，通常是解释器低于 requirements 要求（3.11+），或镜像源不同步；换解释器用 PYTHON_BIN=/path/to/python3.x，换源用 --pip-index"
  fi
else
  warn "--no-deps：跳过依赖安装，启动前请确保 venv 里已有依赖"
fi

# ---------- 3. 配置 .env ----------
ENV_FILE="$INSTALL_DIR/.env"
gen_secret() {
  "$INSTALL_DIR/.venv/bin/python" -c 'import secrets; print(secrets.token_urlsafe(32))'
}
set_env() { # set_env KEY VALUE
  local key="$1" value="$2"
  if grep -qE "^[#[:space:]]*${key}=" "$ENV_FILE"; then
    # 同时处理注释行，避免出现两份定义
    "$INSTALL_DIR/.venv/bin/python" - "$ENV_FILE" "$key" "$value" <<'PY'
import sys
from pathlib import Path
path, key, value = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
lines, done = [], False
for line in path.read_text(encoding="utf-8").splitlines():
    stripped = line.lstrip("# ").strip()
    if stripped.startswith(f"{key}="):
        if not done:
            lines.append(f"{key}={value}")
            done = True
        continue
    lines.append(line)
if not done:
    lines.append(f"{key}={value}")
path.write_text("\n".join(lines).rstrip("\n") + "\n", encoding="utf-8")
PY
  else
    printf '%s=%s\n' "$key" "$value" >> "$ENV_FILE"
  fi
}

# 未提供口令且这次确实要生成 .env 时：交互终端用 read -s 输入，不回显、不进 shell history。
# 管道 / CI 的 stdin 不是 TTY，保持原来的随机生成行为（口令写入 .env，不在终端打印）。
if [[ -z "$ADMIN_PASSWORD" && -t 0 && ( ! -f "$ENV_FILE" || $FORCE_ENV -eq 1 ) ]]; then
  printf '管理员口令（留空则随机生成，输入不显示）: ' >&2
  IFS= read -r -s ADMIN_PASSWORD || ADMIN_PASSWORD=""
  printf '\n' >&2
fi

if [[ -f "$ENV_FILE" && $FORCE_ENV -eq 0 ]]; then
  log ".env 已存在，保留原配置（密钥与口令不覆盖）"
else
  log "生成 $ENV_FILE"
  cp "$INSTALL_DIR/.env.example" "$ENV_FILE"
  set_env NAVPANEL_DATA_DIR "$DATA_DIR"
  set_env NAVPANEL_WEB_DIR "$INSTALL_DIR/dist/html"
  # 不写 NAVPANEL_PUBLIC_MODE：留空时由数据库站点设置决定（默认关闭，设置面板可开）
  set_env NAVPANEL_ADMIN_USERNAME "$ADMIN_USERNAME"
  set_env NAVPANEL_SECRET_KEY "$(gen_secret)"
  if [[ -n "$ADMIN_PASSWORD" ]]; then
    set_env NAVPANEL_ADMIN_PASSWORD "$ADMIN_PASSWORD"
  else
    ADMIN_PASSWORD="$(gen_secret | cut -c1-20)"
    set_env NAVPANEL_ADMIN_PASSWORD "$ADMIN_PASSWORD"
  fi
fi
chown "$RUN_USER:$RUN_GROUP" "$ENV_FILE" 2>/dev/null || true
chmod 600 "$ENV_FILE"

# ---------- 4. 目录与权限 ----------
log "准备数据目录 $DATA_DIR"
mkdir -p "$DATA_DIR"
chown -R "$RUN_USER:$RUN_GROUP" "$DATA_DIR" 2>/dev/null || true
chmod 750 "$DATA_DIR"
chown -R "$RUN_USER:$RUN_GROUP" "$INSTALL_DIR" 2>/dev/null || true

# ---------- 5. HTML 版前端产物（包内自带，不做现场编译） ----------
if [[ ! -f "$INSTALL_DIR/dist/html/index.html" ]]; then
  die "安装包缺少 dist/html 前端产物，包不完整（重新下载发布包）"
fi
log "使用包内前端产物（dist/html）"
( cd "$INSTALL_DIR" && "$INSTALL_DIR/.venv/bin/python" scripts/check_frontend.py ) \
  || die "前端产物校验失败（产物与 frontend/ 源不同步，请重新构建后打包）"

chown -R "$RUN_USER:$RUN_GROUP" "$INSTALL_DIR/dist" 2>/dev/null || true

# ---------- 6. systemd 单元 ----------
if [[ $INSTALL_SERVICE -eq 1 ]]; then
  SYSTEMCTL_BIN="$(detect_cmd systemctl /usr/bin/systemctl /bin/systemctl)" \
    || die "缺少 systemctl（可用 --no-systemd 只装代码）"
  UNIT_PATH="/etc/systemd/system/${SERVICE_NAME}.service"
  log "生成 $UNIT_PATH"
  sed \
    -e "s#/opt/navpanel#$INSTALL_DIR#g" \
    -e "s#--port 8000#--port $PORT#g" \
    "$INSTALL_DIR/deploy/navpanel.service" > "$UNIT_PATH"

  # 数据目录不是 /var/lib/navpanel 时，StateDirectory 管不到，改用 ReadWritePaths
  if [[ "$DATA_DIR" != "/var/lib/navpanel" ]]; then
    sed -i -e '/^StateDirectory=/d' -e '/^StateDirectoryMode=/d' \
           -e "s#^ReadWritePaths=.*#ReadWritePaths=$DATA_DIR#" "$UNIT_PATH"
  fi
  if [[ $CREATE_USER -eq 0 ]]; then
    sed -i -e "s#^User=.*#User=$RUN_USER#" -e "s#^Group=.*#Group=$RUN_GROUP#" "$UNIT_PATH"
  fi
  chmod 0644 "$UNIT_PATH"

  # 自动备份：service + timer，安装后立即启用；保留份数由模板里的 --keep 控制
  BACKUP_SERVICE_PATH="/etc/systemd/system/${SERVICE_NAME}-backup.service"
  BACKUP_TIMER_PATH="/etc/systemd/system/${SERVICE_NAME}-backup.timer"
  sed -e "s#/opt/navpanel#$INSTALL_DIR#g" \
      "$INSTALL_DIR/deploy/navpanel-backup.service" > "$BACKUP_SERVICE_PATH"
  if [[ "$DATA_DIR" != "/var/lib/navpanel" ]]; then
    sed -i -e '/^StateDirectory=/d' -e '/^StateDirectoryMode=/d' \
           -e "s#^ReadWritePaths=.*#ReadWritePaths=$DATA_DIR#" "$BACKUP_SERVICE_PATH"
  fi
  if [[ $CREATE_USER -eq 0 ]]; then
    sed -i -e "s#^User=.*#User=$RUN_USER#" -e "s#^Group=.*#Group=$RUN_GROUP#" "$BACKUP_SERVICE_PATH"
  fi
  chmod 0644 "$BACKUP_SERVICE_PATH"
  sed -e "s#navpanel-backup#${SERVICE_NAME}-backup#g" \
      "$INSTALL_DIR/deploy/navpanel-backup.timer" > "$BACKUP_TIMER_PATH"
  chmod 0644 "$BACKUP_TIMER_PATH"
  "$SYSTEMCTL_BIN" daemon-reload
  "$SYSTEMCTL_BIN" enable --now "${SERVICE_NAME}-backup.timer" >/dev/null 2>&1 \
    || warn "自动备份 timer 启用失败：systemctl enable --now ${SERVICE_NAME}-backup.timer"
fi

# ---------- 7. 启动与自检 ----------
if [[ $INSTALL_SERVICE -eq 1 && $START_SERVICE -eq 1 ]]; then
  log "启动服务 $SERVICE_NAME"
  "$SYSTEMCTL_BIN" enable "$SERVICE_NAME" >/dev/null 2>&1 || warn "enable 失败，可稍后手动 systemctl enable $SERVICE_NAME"
  "$SYSTEMCTL_BIN" restart "$SERVICE_NAME" || die "启动失败：journalctl -u $SERVICE_NAME -n 50 查看原因"

  HEALTH="http://127.0.0.1:${PORT}/api/health"
  HEALTHY=0
  for _ in $(seq 1 30); do
    if curl -fsS --max-time 2 "$HEALTH" >/dev/null 2>&1; then
      HEALTHY=1
      log "自检通过：$HEALTH"
      curl -fsS "$HEALTH" && echo
      break
    fi
    sleep 1
  done
  "$SYSTEMCTL_BIN" is-active --quiet "$SERVICE_NAME" \
    || die "服务未处于 active：journalctl -u $SERVICE_NAME -n 50"
  # 服务 active 但接口不通也算失败，必须触发回滚，不能留下「装好了却打不开」的状态
  [[ $HEALTHY -eq 1 ]] \
    || die "接口自检失败：$HEALTH（30 秒内未返回 200）；journalctl -u $SERVICE_NAME -n 50"
fi

# ---------- 8. 结果摘要 ----------
cat <<EOF

$(log "安装完成")
  安装目录：$INSTALL_DIR
  数据目录：$DATA_DIR
  配置文件：$ENV_FILE （600，含 SECRET_KEY 与管理员口令）
  前端产物：$INSTALL_DIR/dist/html
  运行用户：$RUN_USER:$RUN_GROUP
EOF
if [[ $INSTALL_SERVICE -eq 1 ]]; then
  cat <<EOF
  systemd：/etc/systemd/system/${SERVICE_NAME}.service
  自动备份：${SERVICE_NAME}-backup.timer（每天 03:17，保留最近 14 份）
  监听：   http://127.0.0.1:$PORT （对外请配反向代理 + TLS）
  常用命令：systemctl {status,restart,logs} $SERVICE_NAME
EOF
fi
if [[ -f "$ENV_FILE" ]] && grep -q '^NAVPANEL_ADMIN_PASSWORD=.\+' "$ENV_FILE"; then
  cat <<EOF
  管理员账号：$(grep '^NAVPANEL_ADMIN_USERNAME=' "$ENV_FILE" | cut -d= -f2)
  管理员口令：已写入 $ENV_FILE（600），本终端不回显
  读取命令：  grep '^NAVPANEL_ADMIN_PASSWORD=' $ENV_FILE | cut -d= -f2-
  首次登录后请改密，并妥善保管 $ENV_FILE
EOF
else
  cat <<EOF
  管理员口令未预设：首次启动生成在 $DATA_DIR/initial_admin_password.txt（登录后请改密并删除该文件）
EOF
fi