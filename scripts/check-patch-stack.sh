#!/usr/bin/env bash
#
# 校验内核补丁链能否干净、完整地套用（不需要 swig / python3-setuptools，也不用编译）。
#
#   scripts/check-patch-stack.sh [target] [options]
#       target 默认 airoha
#
#   --max-offset N  报告阈值，默认 0（任何非 0 offset 都会列出来）
#   --strict        把 offset/fuzz 也当作错误（强制 0 offset / 0 fuzz）
#                   （默认只报告；diffstat 缺失对下游补丁默认是错误，
#                    对 generic/ 和带真实 upstream hash 的补丁只警告）
#   --keep          保留下载/解包目录，便于排查
#
# 做法：把 dl/ 里的 linux-<ver>.tar.xz 解到临时目录，按构建系统同样的顺序
# （generic/backport → generic/pending → generic/hack → <target>/patches）
# 用同样的参数套一遍，并额外检查：
#   - patch 文件结构（末尾换行、@@ 前空行）
#   - diffstat 头声明的文件是否真的出现在正文里（抓补丁被截断）
#   - 每个 @@ 是否都有对应的 "Hunk #N succeeded"（抓 patch(1) 静默丢 hunk）
#   - fuzz / offset（默认报告；--strict 时任何非 0 值都是错误）
#
# 为什么需要：上游和产品侧都在同一个内核上叠补丁。只检查 "patch -f -p1 返回 0"
# 不够：被截断的补丁、被静默丢 hunk 的补丁、带 offset 的补丁都可能返回 0。
#
# 退出码：0 = 没有硬错误；1 = 有失败/结构问题/diffstat 缺失（下游）/--strict 下的 offset/fuzz。

set -euo pipefail

cd "$(cd "$(dirname "$0")" && pwd)/.." || exit 1

target="${1:-airoha}"
[ $# -gt 0 ] && shift

max_offset=0
strict=0
keep=0
while [ $# -gt 0 ]; do
	case "$1" in
	--max-offset) max_offset=$2; shift 2 ;;
	--strict) strict=1; shift ;;
	--keep) keep=1; shift ;;
	-h|--help) sed -n '2,30p' "$0"; exit 0 ;;
	*) echo "unknown option: $1" >&2; exit 2 ;;
	esac
done

ver="$(sed -n 's/^LINUX_VERSION-\([0-9.]*\) *=.*/\1/p' "target/linux/generic/kernel-${KERNEL_PATCHVER:-6.18}" 2>/dev/null | head -n1)"
[ -n "$ver" ] || { echo "读不到内核版本（target/linux/generic/kernel-*）" >&2; exit 1; }
suffix="$(sed -n "s/^LINUX_VERSION-${ver} *= *//p" "target/linux/generic/kernel-${ver}" 2>/dev/null | head -n1)"

tarball="$(ls -1 dl/linux-${ver}${suffix}*.tar.* 2>/dev/null | head -n1)"
[ -n "$tarball" ] || { echo "dl/ 里没有 linux-${ver}${suffix}*.tar.* ：请先 make download 或放入 tarball" >&2; exit 1; }

tmp="$(mktemp -d /tmp/opencode/check-patch-stack.XXXXXX)"
cleanup() { [ "$keep" -eq 1 ] || rm -rf "$tmp"; }
trap cleanup EXIT INT TERM

patch_bin="staging_dir/host/bin/patch"
[ -x "$patch_bin" ] || patch_bin="$(command -v patch)"

echo "内核版本: ${ver}${suffix}"
echo "tarball : $tarball"
echo "target  : $target"
echo "patch   : $patch_bin ($("$patch_bin" --version 2>/dev/null | head -n1))"
echo "offset  : 最多 ${max_offset} 行（0 = 必须精确命中）"
echo "解包到  : $tmp/src"

mkdir -p "$tmp/src"
tar -xf "$tarball" -C "$tmp/src" --strip-components=1

# 构建系统在套补丁之前会先把 files/ 与 files-<ver>/ 覆盖进内核树（Kernel/Patch/Default）
for fdir in "target/linux/generic/files" "target/linux/generic/files-${ver}" \
            "target/linux/${target}/files" "target/linux/${target}/files-${ver}"; do
	[ -d "$fdir" ] || continue
	echo "覆盖 overlay: $fdir"
	cp -a "$fdir"/. "$tmp/src"/
done

failed=0
applied=0
lint_failed=0
hunk_failed=0
offset_failed=0
offset_warned=0
fuzz_failed=0
fuzz_warned=0
stat_failed=0
stat_warned=0
log_warned=0

is_downstream_patch() { # 产品/下游补丁：target 目录下且没有真实 upstream commit hash
	case "$1" in
	*/target/linux/generic/*|target/linux/generic/*) return 1 ;;
	esac
	local first
	first="$(head -n1 "$1")"
	case "$first" in
	"From 0000000000000000000000000000000000000000 "*) return 0 ;;
	"From "*) return 1 ;;
	esac
	return 0
}

lint_patch() { # 结构检查：末尾换行、@@ 前空行
	local p=$1 bad=0
	if [ -n "$(tail -c 1 "$p" 2>/dev/null)" ]; then
		echo "  LINT $(basename "$p"): 缺少末尾换行（patch(1) 可能丢最后一个 hunk）"
		bad=1
	fi
	if awk 'prev=="" && /^@@/{found=1} {prev=$0} END{exit !found}' "$p"; then
		echo "  LINT $(basename "$p"): @@ 前有空行（patch(1) 可能静默丢 hunk）"
		bad=1
	fi
	return $bad
}

account_hunks() { # 已应用 hunk 数 vs 声明的 @@ 数
	local p=$1 log=$2 declared applied
	declared=$(grep -c '^@@' "$p" || true)
	applied=$(grep -cE '^Hunk #[0-9]+ succeeded' "$log" || true)
	if [ "$declared" -gt 0 ] && [ "$declared" -ne "$applied" ]; then
		echo "  HUNK $(basename "$p"): 声明 ${declared} 个，实际应用 ${applied} 个（patch(1) 静默丢 hunk）"
		return 1
	fi
	return 0
}

scan_log() { # 失败/结构/offset/fuzz；返回 1 表示下游补丁确实有问题
	local p=$1 log=$2 fatal=0 downstream=0 off abs
	is_downstream_patch "$p" && downstream=1

	if grep -qiE 'unexpectedly ends in middle of line|trailing garbage|Hunk #[0-9]+ FAILED|out of [0-9]+ hunk|can.t find file to patch|Skipping patch' "$log"; then
		if [ "$strict" -eq 1 ]; then
			echo "  LOG  $(basename "$p"): patch(1) 报告结构损坏："
			grep -inE 'unexpectedly ends in middle of line|trailing garbage|Hunk #[0-9]+ FAILED|out of [0-9]+ hunk|can.t find file to patch|Skipping patch' "$log" | sed 's/^/       /'
			fatal=1
		else
			echo "  LOG  $(basename "$p"): [警告] patch(1) 报告结构损坏（hunk 数一致时通常只是 patch 文件不整洁）："
			grep -inE 'unexpectedly ends in middle of line|trailing garbage|Hunk #[0-9]+ FAILED|out of [0-9]+ hunk|can.t find file to patch|Skipping patch' "$log" | sed 's/^/       /'
			log_warned=$((log_warned + 1))
		fi
	fi

	if grep -q ' with fuzz ' "$log"; then
		if [ "$strict" -eq 1 ]; then
			echo "  FUZZ $(basename "$p"): $(grep -oE 'with fuzz [0-9]+' "$log" | tr '\n' ' ')"
			fuzz_failed=$((fuzz_failed + 1))
			fatal=1
		else
			echo "  FUZZ $(basename "$p"): [警告] $(grep -oE 'with fuzz [0-9]+' "$log" | tr '\n' ' ')"
			fuzz_warned=$((fuzz_warned + 1))
		fi
	fi

	for off in $(grep -oE '\(offset -?[0-9]+ lines?\)' "$log" | grep -oE '\-?[0-9]+' || true); do
		abs=${off#-}
		if [ "$abs" -gt "$max_offset" ]; then
			if [ "$strict" -eq 1 ]; then
				echo "  OFFSET $(basename "$p"): ${off} 行（允许 ${max_offset}）"
				offset_failed=$((offset_failed + 1))
				fatal=1
			else
				echo "  OFFSET $(basename "$p"): [警告] ${off} 行（允许 ${max_offset}）"
				offset_warned=$((offset_warned + 1))
			fi
		fi
	done
	return $fatal
}

dirs=(
	"target/linux/generic/backport-${ver}"
	"target/linux/generic/pending-${ver}"
	"target/linux/generic/hack-${ver}"
	"target/linux/${target}/patches-${ver}"
)

abort_chain=0
for d in "${dirs[@]}"; do
	[ -d "$d" ] || { echo "跳过不存在的 $d"; continue; }
	n=0
	f=0
	while IFS= read -r p; do
		n=$((n + 1))
		applied=$((applied + 1))
		bad=0

		if ! lint_patch "$p"; then
			lint_failed=$((lint_failed + 1))
			bad=1
		fi

		if ! python3 scripts/check-patch-stat.py "$p" >"$tmp/stat" 2>&1; then
			if [ "$strict" -eq 1 ] || is_downstream_patch "$p"; then
				echo "  STAT $(basename "$p"): diffstat 声明了正文里不存在的文件："
				sed 's/^/       /' "$tmp/stat"
				stat_failed=$((stat_failed + 1))
				bad=1
			else
				echo "  STAT $(basename "$p"): [上游补丁，警告] diffstat 与正文不一致："
				sed 's/^/       /' "$tmp/stat"
				stat_warned=$((stat_warned + 1))
			fi
		fi

		# 用构建系统的默认 fuzz（2）套用，这样上游补丁的 fuzz 能被记录下来
		# 而不是直接失败；是否允许由 scan_log 按补丁归属判断。
		if ! LC_ALL=C "$patch_bin" -f -p1 --fuzz=2 --verbose --no-backup-if-mismatch \
				-d "$tmp/src" -i "$p" >"$tmp/out" 2>&1; then
			f=$((f + 1))
			failed=$((failed + 1))
			echo "  ✗ $(basename "$p")"
			grep -E 'FAILED|saving rejects|unexpectedly ends|Skipping patch' "$tmp/out" | head -5 | sed 's/^/      /'
			bad=1
			# 后续补丁依赖当前树状态，继续套没有意义
			abort_chain=1
			break
		fi

		if ! account_hunks "$p" "$tmp/out"; then
			hunk_failed=$((hunk_failed + 1))
			bad=1
		fi
		if ! scan_log "$p" "$tmp/out"; then
			bad=1
		fi
		if [ "$bad" -eq 0 ]; then
			echo "  ✓ $(basename "$p")"
		fi
	done < <(find "$PWD/$d" -maxdepth 1 -name '*.patch' -print | LC_ALL=C sort)
	printf '%-42s 应用 %3d，失败 %d\n' "$d" "$n" "$f"
	[ "$abort_chain" -eq 1 ] && break
done

echo
echo "汇总: 补丁 ${applied}，失败 ${failed}，lint ${lint_failed}，hunk ${hunk_failed}，"
echo "      offset 错误 ${offset_failed} / 警告 ${offset_warned}，fuzz 错误 ${fuzz_failed} / 警告 ${fuzz_warned}，"
echo "      stat 错误 ${stat_failed} / 警告 ${stat_warned}，结构警告 ${log_warned}"
if [ "$failed" -eq 0 ] && [ "$lint_failed" -eq 0 ] && [ "$hunk_failed" -eq 0 ] \
	&& [ "$offset_failed" -eq 0 ] && [ "$fuzz_failed" -eq 0 ] && [ "$stat_failed" -eq 0 ]; then
	echo "✓ 补丁链没有硬错误：hunk 数一致，下游 diffstat 完整"
	if [ "$offset_warned" -gt 0 ] || [ "$fuzz_warned" -gt 0 ]; then
		echo "  注意：有 ${offset_warned} 条 offset 警告、${fuzz_warned} 条 fuzz 警告；"
		echo "        需要强制 0 offset / 0 fuzz 时加 --strict"
	fi
	exit 0
fi
echo "✗ 补丁链存在问题，见上面的 STAT/LINT/HUNK/OFFSET/FUZZ 行"
exit 1
