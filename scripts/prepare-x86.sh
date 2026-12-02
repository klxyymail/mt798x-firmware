#!/usr/bin/env bash
# =============================================================================
# X86 编译环境准备（与 MT798X 的 prepare.sh 完全独立）
# 用法：BUILD_CONF=.config.x86 ./scripts/prepare-x86.sh
# -----------------------------------------------------------------------------
# 与 prepare.sh 的关键差异：
#   1) 源码是官方 openwrt/openwrt 的分支，不是 shiyu 的定制 tag；
#   2) 全量使用官方 feed，插件源只装清单内需要的包；
#   3) 不应用任何 MTK 闭源驱动补丁。
# =============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"

# 安全护栏：本脚本只能配合 .config.x86 运行，防止误用 MT798X 源码
[[ "$(basename "$BUILD_CONF")" == ".config.x86" ]] ||
    die "prepare-x86.sh 必须使用 .config.x86（当前：$BUILD_CONF）"

cd "$REPO_ROOT"
valid_ip "$LAN_IP" || die "LAN_IP 不是合法 IPv4 地址：$LAN_IP"

# ---------------------------------------------------------------- 源码
if [[ ! -d "$SOURCE_DIR/.git" ]]; then
    log "克隆上游官方 OpenWrt 源码：$SOURCE_REPO (branch: $SOURCE_TAG)"
    git clone --depth 1 --branch "$SOURCE_TAG" "$SOURCE_REPO" "$SOURCE_DIR"
else
    log "复用已有源码目录：$SOURCE_DIR"
    current="$(git -C "$SOURCE_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
    if [[ "$current" != "$SOURCE_TAG" ]]; then
        git -C "$SOURCE_DIR" fetch --depth 1 origin "$SOURCE_TAG"
        git -C "$SOURCE_DIR" checkout --detach "origin/$SOURCE_TAG"
    fi
fi
ok "源码版本：$(git -C "$SOURCE_DIR" rev-parse HEAD)"

cd "$SOURCE_DIR"

# ---------------------------------------------------------------- feeds
log "写入 feeds.conf（官方源 + .config.x86 定义的自定义源）"
cp feeds.conf.default feeds.conf
while IFS='|' read -r alias url; do
    [[ -n "$alias" && -n "$url" ]] || continue
    printf 'src-git %s %s\n' "$alias" "$url" >> feeds.conf
done < <(read_custom_feeds)

log "更新 feeds"
./scripts/feeds update -a

# v2ray-plugin 5.57.0 要求 Go >= 1.26.11，而 OpenWrt 25.12 源码树自带
# Go 1.26.9 且 GOTOOLCHAIN=local，会直接编译失败。固定到兼容的 5.49.0。
V2RAYPLUGIN_MK="feeds/smallpackage/v2ray-plugin/Makefile"
if [[ -f "$V2RAYPLUGIN_MK" ]]; then
    sed -i \
        -e 's/^PKG_VERSION:=.*/PKG_VERSION:=5.49.0/' \
        -e 's/^PKG_HASH:=.*/PKG_HASH:=7a634a79d9715a899d52366949e09443376715ec86f76cbcfc8b6fb3af0cef53/' \
        "$V2RAYPLUGIN_MK"
    log "已将 v2ray-plugin 固定到 5.49.0（兼容源码树自带 Go 1.26.9）"
fi

# 官方 luci feed 的 luci-app-weechat 与 packages feed 的 weechat 包存在
# Kconfig 循环依赖，本固件不需要，直接移除。
if [[ -d feeds/luci/applications/luci-app-weechat ]]; then
    rm -rf feeds/luci/applications/luci-app-weechat
    log "已移除官方 feeds 中的 luci-app-weechat，避免 Kconfig 循环依赖"
fi

# small-package 提供的 luci-app-diskman 是维护版，官方同名包缺失，无需去重。
# 但 small-package 内部 appfilter 与 luci-app-oaf 都安装
# /usr/share/rpcd/acl.d/luci-app-oaf.json，25.12 的 apk 禁止包间覆盖同一路径，
# 必须把 appfilter 侧的 ACL 改名（与 prepare.sh 的处理一致）。
APPFILTER_MK="feeds/smallpackage/open-app-filter/Makefile"
if [[ -f "$APPFILTER_MK" ]]; then
    sed -i 's#$(INSTALL_DATA) ./files/luci-app-oaf.json $(1)/usr/share/rpcd/acl.d/#$(INSTALL_DATA) ./files/luci-app-oaf.json $(1)/usr/share/rpcd/acl.d/oaf.json#' "$APPFILTER_MK"
    log "已修复 appfilter 与 luci-app-oaf 的 ACL 文件名冲突"
fi

# ssr-plus 在 x86_64 上同样会开启 Http_Proxy/kcptun，但依赖的 3proxy /
# kcptun-client 在任何源都不存在，会导致 apk 安装阶段失败。
SSRPLUS_MK="feeds/smallpackage/luci-app-ssr-plus/Makefile"
if [[ -f "$SSRPLUS_MK" ]]; then
    sed -i \
        -e '/INCLUDE_Http_Proxy:3proxy/d' \
        -e '/INCLUDE_Kcptun:kcptun-client/d' \
        "$SSRPLUS_MK"
    log "已清理 luci-app-ssr-plus 的失效依赖（3proxy/kcptun-client）"
fi

# luci-app-store 上游依赖 mount-utils / libuci-lua，这两个包在 25.12 中不存在，
# 会让 Kconfig 把 store 置为 n。去掉失效依赖可让 store 正常进入配置。
STORE_MK="feeds/smallpackage/luci-app-store/Makefile"
if [[ -f "$STORE_MK" ]]; then
    sed -i \
        -e 's/ +mount-utils//' \
        -e 's/ +libuci-lua//' \
        -e '/^LUCI_EXTRA_DEPENDS:/d' \
        "$STORE_MK"
    log "已清理 luci-app-store 的失效依赖"
fi

# 官方 feed 全量安装；第三方大仓只安装需要的包，避免 base-files/firewall 等
# 同名包覆盖 OpenWrt 核心包。
log "安装官方 feeds 中的软件包"
while IFS= read -r feed; do
    [[ -n "$feed" ]] && ./scripts/feeds install -a -p "$feed" >/dev/null
done < <(awk '$1 ~ /^src-/ && NF >= 2 {print $2}' feeds.conf.default | grep -v '^smallpackage$')

log "从 smallpackage 安装所需插件及依赖"
./scripts/feeds install -p smallpackage \
    luci-app-store luci-lib-taskd luci-app-diskman luci-theme-argon \
    luci-app-oaf open-app-filter oaf \
    luci-app-wrtbwmon \
    luci-app-ssr-plus luci-app-passwall \
    luci-app-autoupdate autoupdate \
    luci-app-eqos \
    luci-app-openclash >/dev/null

log "从 lucky 源安装 lucky 核心包与界面包"
./scripts/feeds install -p lucky lucky luci-app-lucky >/dev/null

log "从 harbor 源安装 harbor-file-pro"
./scripts/feeds install -p harbor luci-app-harbor-file-pro >/dev/null

# 官方 openwrt-25.12 packages feed 的这几个包当前存在 Kconfig 自引用
# （Package/xxx 的 DEPENDS 引用自身 Config.in 里的符号），会让 make defconfig
# 报 "recursive dependency detected" 并中止。它们都不是本固件所需依赖，
# 直接从 package/feeds 中移除对应链接即可绕开（不改动上游源码内容）。
for pkg in dnsdist dnsdist-full knot-resolver openappid snort3; do
    link="package/feeds/packages/$pkg"
    if [[ -L "$link" ]]; then
        rm -f "$link"
        log "已移除存在 Kconfig 循环依赖的官方包链接：$pkg"
    fi
done

if [[ -n "${CUSTOM_PLUGINS:-}" ]]; then
    log "安装运行时自定义插件：${CUSTOM_PLUGINS}"
    while IFS= read -r pkg; do
        [[ -n "$pkg" ]] || continue
        if ./scripts/feeds install "$pkg" >/dev/null 2>&1; then
            ok "自定义插件已安装：$pkg"
        else
            warn "自定义插件未找到（将不会打进固件）：$pkg"
        fi
    done < <(read_custom_plugins)
fi

ok "X86 编译环境准备完成：源码 $(git rev-parse --short HEAD)"
