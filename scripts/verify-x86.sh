#!/usr/bin/env bash
# =============================================================================
# X86 固件校验（与 MT798X 的 verify.sh 完全独立）
# 用法：BUILD_CONF=.config.x86 ./scripts/verify-x86.sh [--config-only]
# -----------------------------------------------------------------------------
# 与 verify.sh 的差异：不校验 MTK 闭源驱动符号；产物为 .img.gz 而非 .bin。
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"

[[ "$(basename "$BUILD_CONF")" == ".config.x86" ]] ||
    die "verify-x86.sh 必须使用 .config.x86（当前：$BUILD_CONF）"

CONFIG_ONLY=0
while (( $# > 0 )); do
    case "$1" in
        --config-only) CONFIG_ONLY=1 ;;
        -h|--help) echo "用法: $0 [--config-only]"; exit 0 ;;
        *) die "未知参数：$1" ;;
    esac
    shift
done

CONFIG_FILE="$SOURCE_DIR/.config"
[[ -f "$CONFIG_FILE" ]] || die "找不到 $CONFIG_FILE，请先运行 build-x86.sh"

CONFIG_ERRORS=0
check_config_symbol() {
    local sym="$1"
    if grep -qxF "$sym" "$CONFIG_FILE"; then
        return 0
    fi
    printf '%b[FAIL]%b 配置缺失：%s\n' "$C_RED" "$C_RESET" "$sym" >&2
    CONFIG_ERRORS=$((CONFIG_ERRORS + 1))
}

log "校验 .config 中的必选插件"
while IFS= read -r plugin; do
    check_config_symbol "CONFIG_PACKAGE_${plugin}=y"
done < <(read_plugins)

log "校验 X86 目标配置"
for sym in \
    'CONFIG_TARGET_x86=y' \
    'CONFIG_TARGET_x86_64=y' \
    'CONFIG_TARGET_DEVICE_x86_64_DEVICE_generic=y'; do
    check_config_symbol "$sym"
done

(( CONFIG_ERRORS == 0 )) || die "配置校验失败，共 $CONFIG_ERRORS 项缺失"
ok "配置校验通过"

(( CONFIG_ONLY == 0 )) || exit 0

# ---------------------------------------------------------------- 固件产物
DEV="x86-64"
outdir="$FIRMWARE_DIR/$DEV"
shopt -s nullglob
imgs=("$outdir"/*-squashfs-combined*.img.gz)
manifests=("$outdir"/*.manifest)
shopt -u nullglob

if (( ${#imgs[@]} == 0 )); then
    die "$DEV 缺少 squashfs-combined .img.gz"
fi
for img in "${imgs[@]}"; do
    [[ -s "$img" ]] || die "空文件：$img"
    ok "镜像存在：$(basename "$img")"
done

if (( ${#manifests[@]} == 0 )); then
    warn "无 .manifest，无法核对镜像内包"
else
    while IFS= read -r plugin; do
        found=0
        for mf in "${manifests[@]}"; do
            if grep -qE "^${plugin}[[:space:]]" "$mf"; then
                found=1
                break
            fi
        done
        if (( found == 0 )); then
            printf '%b[FAIL]%b 镜像内缺少插件：%s\n' "$C_RED" "$C_RESET" "$plugin" >&2
            CONFIG_ERRORS=$((CONFIG_ERRORS + 1))
        fi
    done < <(read_plugins)
    (( CONFIG_ERRORS == 0 )) || die "镜像内插件清单校验失败，共 $CONFIG_ERRORS 项缺失"
    ok "镜像内插件清单校验通过"
fi

ok "X86 固件全部校验通过"
