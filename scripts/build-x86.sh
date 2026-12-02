#!/usr/bin/env bash
# =============================================================================
# X86 固件主构建入口（与 MT798X 的 build.sh 完全独立）
# 用法：BUILD_CONF=.config.x86 ./scripts/build-x86.sh [--skip-prepare] [--jobs N]
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"

[[ "$(basename "$BUILD_CONF")" == ".config.x86" ]] ||
    die "build-x86.sh 必须使用 .config.x86（当前：$BUILD_CONF）"

usage() {
    cat <<EOF
用法: BUILD_CONF=.config.x86 $0 [选项]

选项:
      --jobs N         并行编译线程数（默认 ${JOBS}）
      --ip ADDR        LAN 口默认地址（默认 ${LAN_IP}）
      --author NAME    固件署名（默认 ${AUTHOR}）
      --source-dir DIR 源码目录（默认 ${SOURCE_DIR}）
      --skip-prepare   跳过拉源码/feeds，仅重新生成配置并编译
      --skip-download  跳过 make download
  -h, --help           显示帮助
EOF
}

SKIP_PREPARE=0
SKIP_DOWNLOAD=0
while (( $# > 0 )); do
    case "$1" in
        --jobs) shift; JOBS="${1:?--jobs 缺少数值}" ;;
        --ip) shift; LAN_IP="${1:?--ip 缺少地址}" ;;
        --author) shift; AUTHOR="${1:?--author 缺少名称}" ;;
        --source-dir) shift; SOURCE_DIR="${1:?--source-dir 缺少路径}" ;;
        --skip-prepare) SKIP_PREPARE=1 ;;
        --skip-download) SKIP_DOWNLOAD=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) die "未知选项：$1（使用 --help 查看用法）" ;;
        *) die "X86 构建不接受位置参数：$1" ;;
    esac
    shift
done

valid_ip "$LAN_IP" || die "非法 LAN 地址：$LAN_IP"
# 子进程（prepare-x86.sh / verify-x86.sh）需要同样的构建配置与路径
export BUILD_CONF SOURCE_DIR SOURCE_TAG FIRMWARE_DIR TARGET_DIR LAN_IP AUTHOR JOBS

log "目标平台：x86/64（generic）"
log "源码版本：$SOURCE_TAG"
log "源码目录：$SOURCE_DIR"
log "LAN 地址：$LAN_IP"

if (( SKIP_PREPARE == 0 )); then
    "$REPO_ROOT/scripts/prepare-x86.sh"
else
    [[ -d "$SOURCE_DIR/.git" ]] || die "--skip-prepare 要求源码目录已存在：$SOURCE_DIR"
    log "跳过环境准备"
fi

cd "$SOURCE_DIR"

# ---------------------------------------------------------------- 生成 .config
log "生成 .config"
{
    # common_config 已包含 CONFIG_TARGET_x86 / x86_64 / DEVICE_generic
    common_config
    if command -v ccache >/dev/null 2>&1; then
        echo 'CONFIG_CCACHE=y'
    fi
    while IFS= read -r plugin; do
        printf 'CONFIG_PACKAGE_%s=y\n' "$plugin"
    done < <(read_plugins)
    # 运行依赖显式勾选
    printf 'CONFIG_PACKAGE_luci-lib-taskd=y\n'
    printf 'CONFIG_PACKAGE_appfilter=y\n'
    printf 'CONFIG_PACKAGE_kmod-oaf=y\n'
    printf 'CONFIG_PACKAGE_xz-utils=y\n'
    printf 'CONFIG_PACKAGE_lucky=y\n'
    printf 'CONFIG_PACKAGE_watchcat=y\n'
    # ssr-plus 的失效可选依赖，双保险关闭
    printf 'CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Http_Proxy=n\n'
    printf 'CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Kcptun=n\n'
} > .config

if ! make defconfig >/dev/null; then
    die "make defconfig 失败（常见原因：feed 包 Kconfig 循环依赖）；请检查上方错误后重试"
fi

# 诊断：必选插件若在 defconfig 后丢失，打印 Kconfig 定义便于定位
for sym in $(read_plugins); do
    if ! grep -qxF "CONFIG_PACKAGE_${sym}=y" .config; then
        warn "诊断：${sym} 未进入 .config，相关行如下："
        grep -iE "$sym" .config | sed 's/^/    /' || true
        if [[ -f tmp/.config-package.in ]]; then
            grep -n -A12 "config PACKAGE_${sym}$" tmp/.config-package.in | head -16 | sed 's/^/    /' || true
        fi
    fi
done

log "编译前校验配置"
"$REPO_ROOT/scripts/verify-x86.sh" --config-only

# ---------------------------------------------------------------- 下载与编译
if (( SKIP_DOWNLOAD == 0 )); then
    log "下载源码包"
    make download -j"$JOBS" || make download -j1
else
    log "跳过 make download"
fi

log "开始编译（并发 $JOBS）"
if ! make -j"$JOBS"; then
    warn "并行编译失败，尝试单线程定位问题"
    make -j1 || make -j1 V=s
fi

# ---------------------------------------------------------------- 收集产物
DEV="x86-64"
mkdir -p "$FIRMWARE_DIR/$DEV"
log "收集固件到 $FIRMWARE_DIR/$DEV"

shopt -s nullglob
combined=("$SOURCE_DIR/$TARGET_DIR"/openwrt-x86-64-generic-squashfs-combined*.img.gz)
manifests=("$SOURCE_DIR/$TARGET_DIR"/openwrt-x86-64-generic*.manifest)
shopt -u nullglob
(( ${#combined[@]} > 0 )) || die "未生成 x86-64 combined.img.gz，请检查编译日志"
cp -f "${combined[@]}" "$FIRMWARE_DIR/$DEV/"
if (( ${#manifests[@]} > 0 )); then
    cp -f "${manifests[@]}" "$FIRMWARE_DIR/$DEV/"
else
    warn "未找到 .manifest，跳过镜像内包清单校验"
fi
ok "$DEV: $(basename "${combined[0]}")（共 ${#combined[@]} 个镜像）"

(
    cd "$FIRMWARE_DIR"
    find . -type f -name '*.img.gz' -exec sha256sum {} + | sort -k2 > SHA256SUMS
)

{
    echo "build_date=$(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "target=x86/64"
    echo "source_repo=$SOURCE_REPO"
    echo "source_ref=$SOURCE_TAG"
    echo "source_commit=$(git -C "$SOURCE_DIR" rev-parse HEAD)"
    echo "devices=$DEV"
    echo "lan_ip=$LAN_IP"
    echo "author=$AUTHOR"
    echo "plugins=$(read_plugins | tr '\n' ' ')"
    echo "custom_plugins=$(read_custom_plugins | tr '\n' ' ')"
} > "$FIRMWARE_DIR/BUILD_INFO.txt"

log "编译后校验固件与插件清单"
"$REPO_ROOT/scripts/verify-x86.sh"

ok "全部完成，固件目录：$FIRMWARE_DIR/$DEV"
