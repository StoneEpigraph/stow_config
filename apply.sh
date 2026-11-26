#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# apply.sh —— 把本仓库（stow 包集合）合并到当前系统
#
#   ~/stow_config/<pkg>/...  --stow-->  $HOME/...
#
# 用法：
#   ./apply.sh               # 预演（dry-run），只打印会做什么，不动文件
#   ./apply.sh --go          # 真正执行；冲突的实体文件先备份到 ~/.stow_backup-<时间戳>/
#   ./apply.sh --go --adopt  # 执行前，先把系统上更新的实体文件反向收进仓库
#   ./apply.sh --go --prune  # 顺带清理指向本仓库的孤儿软链（断链 + 手工重复链）
#   ./apply.sh --go --restow # 用 stow -R 重新收拢目录链接（会重建已有链，谨慎）
#
# 包集合：仓库根下每个目录都是一个 stow 包，自动发现（EXCLUDE_PACKAGES 可排除）。
# 所以「把当前所有配置应用到系统」就是跑本脚本，新增包不用再记得改脚本。
#
# 设计要点：
#   1. stow 自己没有「重新应用所有包」的开关：`stow -R -t ~ */` 看似可以，但遇到
#      实体文件冲突会整体中止（不做备份），还会把已有目录链重新折叠、顺手带走
#      手工放进去的 .bak/.old。所以这件事交给本脚本。
#   2. 冲突目标不写死：先跑一遍 `stow -n`，从输出里解析「over existing target」的
#      路径再备份让位。新机器上多出来的实体文件（~/.zshrc 这类）不会因为漏写一行
#      就让整次应用静默中止。
#   3. 幂等：已正确链接的项会被 stow 跳过，重复执行安全。
#   4. 默认只做「仓库 -> 系统」的链接；反向吸收必须显式 --adopt。
#
# 回滚：把备份目录里的文件拷回原位，再删掉对应软链即可。
# ---------------------------------------------------------------------------
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="${HOME}"
# stow 的包名参数是相对 cwd 的；固定到仓库根，从任何目录调用都成立
cd "$REPO"

# 不算包的目录（目前没有；以后仓库里要放辅助目录时写这里）
EXCLUDE_PACKAGES=()

# 不要链出去的东西：在包目录里跑过 python 就会生成 __pycache__/*.pyc，
# 链到 $HOME 既没用又会让 diff 变脏
STOW_IGNORES=(--ignore='__pycache__' --ignore='\.pyc')

# --prune 时扫描 $HOME 的最大深度（只往软链可能出现的常见层级里找）
PRUNE_SCAN_DEPTH=4

# --adopt 时「系统 -> 仓库」的映射表： 相对$HOME路径 : 相对仓库路径
ADOPT_MAP=(
  ".config/gitui/key_bindings.ron:gitui/.config/gitui/key_bindings.ron"
  ".config/zed/settings.json:zed/.config/zed/settings.json"
  ".config/zed/keymap.json:zed/.config/zed/keymap.json"
)

GO=0; ADOPT=0; PRUNE=0; RESTOW=0
for a in "$@"; do
  case "$a" in
    --go)     GO=1 ;;
    --adopt)  ADOPT=1 ;;
    --prune)  PRUNE=1 ;;
    --restow) RESTOW=1 ;;
    -h|--help) awk 'NR > 1 && /^#/ { print; next } NR > 1 { exit }' "$0"; exit 0 ;;
    *) echo "未知参数: $a" >&2; exit 2 ;;
  esac
done

log()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
item() { printf '      %s\n' "$*"; }

# 目标是否已被本仓库的软链接管（含通过目录软链间接接管的情况）
managed_by_repo() {
  local resolved
  resolved="$(readlink -f "$1" 2>/dev/null || true)"
  case "$resolved" in "$REPO"/*) return 0 ;; *) return 1 ;; esac
}

command -v stow >/dev/null || { echo "未安装 GNU stow，请先: sudo pacman -S stow" >&2; exit 1; }

# -R 只能显式开：不能写成 ${RESTOW:+-R} —— RESTOW 默认就是 0（已设置但非空），
# 那种写法会把 -R 无条件展开，日常 --go 会不知不觉一直重构所有目录链。
STOW_ARGS=(); RFLAG=""
if [ "$RESTOW" = 1 ]; then STOW_ARGS+=(-R); RFLAG=" -R"; fi

# 包 = 仓库根下的每个目录（stow 的约定），排除 EXCLUDE_PACKAGES
PACKAGES=()
for d in "$REPO"/*/; do
  name="$(basename "$d")"
  case " ${EXCLUDE_PACKAGES[*]-} " in *" $name "*) continue ;; esac
  PACKAGES+=("$name")
done
[ ${#PACKAGES[@]} -gt 0 ] || { echo "仓库里没有找到任何包: $REPO" >&2; exit 1; }

log "仓库: $REPO   目标: $TARGET   包 ${#PACKAGES[@]} 个: ${PACKAGES[*]}"

STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="$HOME/.stow_backup-$STAMP"

# --- 1) 找出需要让位的实体文件 --------------------------------------------
# 不维护冲突清单，直接问 stow：`stow -n` 会把所有冲突一次性列出来
# （形如 `cannot stow <包>/<路径> over existing target <目标> since neither a link
# nor a directory`），照着备份即可。这样新机器上的 ~/.zshrc 之类不会漏。
detect_conflicts() {
  # 只认「目标是实体文件/目录」这一类；其他失败（权限、路径过长）让 stow 自己报
  stow -n -v "${STOW_ARGS[@]}" "${STOW_IGNORES[@]}" -t "$TARGET" "${PACKAGES[@]}" 2>&1 \
    | sed -n 's/.*over existing target \(.*\) since neither a link nor a directory.*/\1/p' \
    | sort -u || true
}

need_backup=()
while IFS= read -r t; do
  [ -n "$t" ] || continue
  p="$TARGET/$t"
  managed_by_repo "$p" && continue
  if [ -e "$p" ] && [ ! -L "$p" ]; then need_backup+=("$t"); fi
done < <(detect_conflicts)

if [ ${#need_backup[@]} -gt 0 ]; then
  log "以下目标当前是实体文件，需要先备份再让位给软链："
  for t in "${need_backup[@]}"; do item "$TARGET/$t"; done
  if [ "$GO" = 1 ]; then
    for t in "${need_backup[@]}"; do
      mkdir -p "$BACKUP/$(dirname "$t")"
      cp -a "$TARGET/$t" "$BACKUP/$t"
    done
    BACKED_UP=1
    log "已备份 -> $BACKUP"
  else
    item "（预演模式，未实际备份 / 删除）"
  fi
fi

# --- 2) 可选：反向吸收系统上更新的实体文件 --------------------------------
if [ "$ADOPT" = 1 ]; then
  log "--adopt：把系统上的实体文件先收进仓库"
  for m in "${ADOPT_MAP[@]}"; do
    src="$TARGET/${m%%:*}"; dst="$REPO/${m##*:}"
    managed_by_repo "$src" && continue
    if [ -f "$src" ] && [ ! -L "$src" ]; then
      mkdir -p "$(dirname "$dst")"
      if [ "$GO" = 1 ]; then cp -a "$src" "$dst"; fi
      item "$([ "$GO" = 1 ] && echo 已吸收 || echo '(预演) ') $src -> $dst"
    fi
  done
fi

# --- 3) 让位：移除将被软链替换的实体文件 ----------------------------------
if [ "$GO" = 1 ] && [ ${#need_backup[@]} -gt 0 ]; then
  log "移除已备份的实体文件，让位给软链"
  for t in "${need_backup[@]}"; do
    p="$TARGET/$t"
    if [ -d "$p" ] && [ ! -L "$p" ]; then rmdir "$p" 2>/dev/null || rm -rf "$p"
    else rm -f "$p"; fi
    item "已让位: $p"
  done
fi

# --- 4) stow --------------------------------------------------------------
if [ "$GO" = 1 ]; then
  log "执行 stow${RFLAG}（${#PACKAGES[@]} 个包）"
  if ! stow -v "${STOW_ARGS[@]}" "${STOW_IGNORES[@]}" -t "$TARGET" "${PACKAGES[@]}"; then
    echo >&2
    echo "stow 没有全部成功。上面 'cannot stow ... over existing target ...' 里的路径" >&2
    echo "需要先处理（移走，或者确认可以覆盖后重跑本脚本让它备份让位）。" >&2
    exit 1
  fi
else
  log "预演 stow${RFLAG}（模拟，未改文件系统）"
  stow -n -v "${STOW_ARGS[@]}" "${STOW_IGNORES[@]}" -t "$TARGET" "${PACKAGES[@]}" || true
  echo
  if [ ${#need_backup[@]} -gt 0 ]; then
    log "预演里有 ${#need_backup[@]} 个实体文件冲突；--go 会先备份到 $BACKUP"
  fi
  log "确认无误后执行:  ./apply.sh --go"
fi

# 该相对路径是否是某个包里的正式条目？
# 是的话说明这条软链就是 stow 建的正规链，必须保留。
is_package_entry() {
  local rel="$1" p
  for p in "${PACKAGES[@]}"; do
    if [ -e "$REPO/$p/$rel" ] || [ -L "$REPO/$p/$rel" ]; then return 0; fi
  done
  return 1
}

# --- 5) 可选：清理孤儿软链 -------------------------------------------------
# 指向本仓库、但「不属于任何包」的软链，分两类：
#   a) 断链   —— 链接目标已不存在（包被删掉后留下的）
#   b) 重复链 —— 目标还在，但该路径不是任何包的条目
#                （典型：手工 ln -s 出来的 xxx.bak / xxx.old / .zshrc.pre-xxx）
# 两者都不携带信息：前者目标已无，后者的内容要么等同于正式条目、
# 要么本来就在 git 历史里。删之前仍会逐条打印，且默认是预演。
if [ "$PRUNE" = 1 ]; then
  log "--prune：清理指向本仓库的孤儿软链"
  REPO_BASE="$(basename "$REPO")"
  scan="$(mktemp)"
  find "$TARGET" -maxdepth "$PRUNE_SCAN_DEPTH" -type l 2>/dev/null > "$scan" || true
  found=0
  while IFS= read -r link; do
    tgt="$(readlink "$link" 2>/dev/null || true)"
    case "$tgt" in
      *"$REPO_BASE"/*) ;;      # 指向本仓库
      *) continue ;;
    esac
    rel="${link#$TARGET/}"
    is_package_entry "$rel" && continue
    if [ -e "$link" ]; then why="重复链"; else why="断链"; fi
    found=1
    if [ "$GO" = 1 ]; then rm -f "$link"; item "已删除($why): $rel"; else item "(预演) 将删除($why): $rel"; fi
  done < "$scan"
  rm -f "$scan"
  [ "$found" = 0 ] && item "没有发现孤儿软链"
fi

if [ "${BACKED_UP:-0}" = 1 ]; then
  log "完成。回滚：把 $BACKUP 里的文件拷回原位并删掉对应软链。"
elif [ "$GO" = 1 ]; then
  log "完成（没有需要备份的冲突文件）。"
else
  log "预演结束，未改动任何文件。"
fi
