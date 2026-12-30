#!/usr/bin/env bash
# 版本号解析 + Release tag 派生
#   被 check job（版本守卫）和 build job（确定 tag）各自 source，保证规则只有一处。
#
# 用法：
#   . "$(dirname "$0")/version.sh"
#   read_version        # 设置 VN / VC（失败则返回非零）
#   derive_tag          # 设置 TAG=v<VN>.<VC>（依赖 read_version 已调用）

# 从 gradle.properties 读版本号；缺字段则报错返回 1
read_version() {
    VN="$(grep -m1 '^APP_VERSION_NAME=' gradle.properties 2>/dev/null | cut -d= -f2-)"
    VC="$(grep -m1 '^APP_VERSION_CODE=' gradle.properties 2>/dev/null | cut -d= -f2-)"
    if [ -z "$VN" ] || [ -z "$VC" ]; then
        echo "::error::gradle.properties 缺 APP_VERSION_NAME 或 APP_VERSION_CODE（VN=${VN:-空} VC=${VC:-空}）"
        return 1
    fi
    return 0
}

# 派生 tag = v<VN>.<VC>，并做字符白名单校验
derive_tag() {
    TAG="v${VN}.${VC}-aar"
    if ! printf '%s' "$TAG" | grep -Eq '^[A-Za-z0-9._/-]+$'; then
        echo "::error::版本号派生的 tag 非法（仅允许 字母/数字/. _ - /）：${TAG}"
        return 1
    fi
    return 0
}
