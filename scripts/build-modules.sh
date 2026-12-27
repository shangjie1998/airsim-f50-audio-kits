#!/bin/bash
# 拿 kit 编 25 个音频模块（口径照抄 mu300-audio 的 kernel/mainline/build-in.sh，不再走 docker）。
#
#   scripts/build-modules.sh 6.18.54 [--audio <mu300-audio 目录>] [--kit out/kit-6.18.54] [--tag <TAG>]
#
# 产物：out/modules-<KREL>/  25 个 .ko + KERNEL（KEY/KREL/CONFIG/TAG）
set -euo pipefail
TOP=$(cd "$(dirname "$0")/.." && pwd)
KREL=${1:?用法: scripts/build-modules.sh <KREL>}
shift
AUDIO=${AUDIO_DIR:-}
KIT=""
TAG=""
JOBS=${JOBS:-$(nproc)}
OUT_ROOT=${OUT_ROOT:-$TOP/out}

while [ $# -gt 0 ]; do
	case $1 in
		--audio) AUDIO=$2; shift 2 ;;
		--kit) KIT=$2; shift 2 ;;
		--tag) TAG=$2; shift 2 ;;
		--jobs) JOBS=$2; shift 2 ;;
		*) echo "不认识参数 $1" >&2; exit 2 ;;
	esac
done

die() { echo "build-modules: $*" >&2; exit 1; }
line=$(awk -v k="$KREL" '$1 == k' "$TOP/kits.lock")
[ -n "$line" ] || die "kits.lock 里没有 $KREL"
set -- $line
CONFIG_SHA=$3 AUDIO_SHA=$5
[ -n "$TAG" ] || TAG="kit-${KREL}"

[ -n "$KIT" ] || KIT=$OUT_ROOT/kit-$KREL
[ -d "$KIT/build" ] || die "没有 $KIT/build，先跑 scripts/build-kit.sh $KREL"
grep -qx "KREL=$KREL" "$KIT/KIT" || die "$KIT 不是 $KREL 的 kit"
grep -qx "CONFIG=$CONFIG_SHA" "$KIT/KIT" || die "$KIT 的 config 与 kits.lock 不符"
# 预检：这四样缺任何一个，后面都会以很难读的方式失败
for need in ext/sprd_modem/kinclude ext/sprd_modem/Module.symvers ext/sound/soc ext/sound/core ext/sound/drivers ext/dma/virt-dma.c; do
	[ -e "$KIT/$need" ] || die "kit 缺 $need（回看 scripts/build-kit.sh 的 ext 组装段）"
done
[ -f "$TOP/local/sound-core/Kbuild" ] || die "缺 local/sound-core/Kbuild（ALSA 基础层编排）"
[ -f "$KIT/build/sound/sound_core.c" ] || die "kit 缺 build/sound/sound_core.c（soundcore 层）"

if [ -z "$AUDIO" ]; then
	AUDIO=$OUT_ROOT/work-$KREL/mu300-audio
	if [ ! -d "$AUDIO" ]; then
		git clone -q https://github.com/kai-wu-cortex/mu300-audio.git "$AUDIO" || die "拉不到 mu300-audio"
		git -C "$AUDIO" checkout -q "$AUDIO_SHA" || die "mu300-audio 没有 commit $AUDIO_SHA"
		# 7.2.8 mainline：codec 拿 dai name 返回 -517（非 EPROBE_DEFER），上游兜底条件不命中；
		# 放宽为任何负返回都回退 dummy codec。只对 7.2.8 打，其余内核行不覆盖。
		CARD_PATCH=$TOP/patches/audio/sprd-card-ret-negative-dummy-7.2.8.patch
		if [ "$KREL" = "7.2.8" ]; then
			[ -f "$CARD_PATCH" ] || die "缺 card 兜底补丁 $CARD_PATCH"
			patch -p1 -d "$AUDIO/kernel/mainline/sprd_audio" --forward --silent <"$CARD_PATCH" \
				|| die "card 兜底补丁打不上: $(basename "$CARD_PATCH")"
		fi
	fi
fi

B=$KIT/build
mb=$OUT_ROOT/mod-build-$KREL
rm -rf "$mb"; mkdir -p "$mb/sprd_modem" "$mb/wcn_bsp" "$mb/sound" "$mb/sound-core" "$mb/audio_reserve"
cp -r "$AUDIO/kernel/mainline/sprd_audio" "$mb/sprd_audio"
cp -r "$KIT/ext/sprd_modem/kinclude" "$mb/sprd_modem/kinclude"
cp "$KIT/ext/sprd_modem/Module.symvers" "$mb/sprd_modem/Module.symvers" 2>/dev/null || true
cp -r "$KIT/ext/wcn_bsp/kinclude" "$mb/wcn_bsp/kinclude" 2>/dev/null || true
cp "$KIT/ext/dma/virt-dma.c" "$KIT/ext/dma/virt-dma.h" "$KIT/ext/dma/dmaengine.h" "$mb/sprd_audio/dma/" 2>/dev/null || true
# 新内核（7.3+）把 dma helper 挪进私有头，带外编要自带一份：见 build-kit.sh 里的说明
if [ -f "$KIT/ext/dma/NEEDS_PRIV" ]; then
	cp "$KIT/ext/dma/dmaengine_priv.h" "$mb/sprd_audio/dma/"
	for f in "$mb"/sprd_audio/dma/*.c; do
		grep -q 'dmaengine_priv.h' "$f" && continue
		{ echo '#include "dmaengine_priv.h"'; cat "$f"; } > "$f.tmp" && mv "$f.tmp" "$f"
	done
	echo "== 已给 $(ls "$mb"/sprd_audio/dma/*.c | wc -l) 个 dma 源文件注入 dmaengine_priv.h"
fi
cp -r "$AUDIO/kernel/mainline/sound/." "$mb/sound/"
cp -r "$KIT/ext/sound/." "$mb/sound/" 2>/dev/null || true
cp -r "$AUDIO/kernel/common/audio_reserve/." "$mb/audio_reserve/"

# ALSA 基础层（core/pcm/timer/hrtimer/hwdep）：源文件取 kit 内核树 sound/core，
# Kbuild 用本仓 local/ 那份（上游 sound/Kbuild 只编 soc/compress/aloop/dummy，不覆盖这里）。
mkdir -p "$mb/sound-core/core"
CORE_SRC="sound init memory control misc device info vmaster ctljack jack timer hrtimer \
pcm pcm_native pcm_lib pcm_misc pcm_memory memalloc pcm_timer hwdep"
for f in $CORE_SRC; do
	cp "$KIT/ext/sound/core/$f.c" "$mb/sound-core/core/" || die "kit 缺 ext/sound/core/$f.c"
done
cp "$KIT/ext/sound/core/"*.h "$mb/sound-core/core/" 2>/dev/null || true
# soundcore 是顶层 sound/sound_core.c（不在 core/ 子目录），从内核树单独拷；
# 它导出 sound_class，ALSA core 引用，必须最先编、最先加载。
cp "$KIT/build/sound/sound_core.c" "$mb/sound-core/core/sound_core.c" \
	|| die "kit 缺 build/sound/sound_core.c"
cp "$TOP/local/sound-core/Kbuild" "$mb/sound-core/Kbuild"

log=$OUT_ROOT/build-modules-$KREL.log
: > "$log"

# 轮 A：ALSA 基础层先编，出自己的 Module.symvers（snd/timer/hrtimer/pcm/hwdep 互认在同批内解决）。
make -C "$B" ARCH=arm64 M="$mb/sound-core" -j"$JOBS" modules >>"$log" 2>&1 \
	|| { tail -n 30 "$log"; die "sound-core 编不过，日志 $log"; }
CORE_SYMS="$mb/sound-core/Module.symvers"

# 轮 B：soc 层 + 预留模块。soc-core/compress 引用基础层符号，带上 core 符号表再编。
for d in sound audio_reserve; do
	make -C "$B" ARCH=arm64 M="$mb/$d" KBUILD_EXTRA_SYMBOLS="$CORE_SYMS" -j"$JOBS" modules >>"$log" 2>&1 \
		|| { tail -n 30 "$log"; die "$d 编不过，日志 $log"; }
done

# 轮 C：展锐驱动，符号链 = sprd_modem + 基础层 + soc 层。
SYMS="$mb/sprd_modem/Module.symvers $CORE_SYMS $mb/sound/Module.symvers"
make -C "$B" ARCH=arm64 M="$mb/sprd_audio" KBUILD_EXTRA_SYMBOLS="$SYMS" -j"$JOBS" modules >>"$log" 2>&1 \
	|| { tail -n 30 "$log"; die "sprd_audio 编不过，日志 $log"; }

OUT=$OUT_ROOT/modules-$KREL
rm -rf "$OUT"; mkdir -p "$OUT"
for ko in $(find "$mb/sprd_audio" "$mb/sound" "$mb/sound-core" "$mb/audio_reserve" -name '*.ko'); do
	# 和发行版一致：去 DWARF，留 .BTF
	strip --strip-debug -o "$OUT/${ko##*/}" "$ko" 2>/dev/null || cp "$ko" "$OUT/"
done
printf 'KEY=%s\nKREL=%s\nCONFIG=%s\nTAG=%s\n' "${KREL%%.*}" "$KREL" "$CONFIG_SHA" "$TAG" > "$OUT/KERNEL"

# check.sh 有 set -o pipefail，必须用 bash；用 sh（Linux 上是 dash）会直接报 Illegal option
bash "$TOP/scripts/check.sh" "$OUT"
echo "== 模块好了: $OUT"
