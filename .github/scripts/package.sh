#!/usr/bin/env bash
# 打包产物：三产物齐全才放行 + 逐模块断言 + latest.json + Release 正文
#   输入（环境变量）：CI_ABI / ABI_SUFFIX / RELEASE_TAG / GITHUB_REPOSITORY / GITHUB_OUTPUT
#   输出：dist/*.apk、dist/latest.json、$RUNNER_TEMP/RELEASENOTES.md
#         GITHUB_OUTPUT: main / web / huawei；GITHUB_ENV: RELEASE_TITLE
set -euo pipefail

# ── 1. init 注入自检：3 个 application 模块必须各打印过 [no-minify] ──
for m in :TMessagesProj_App :TMessagesProj_AppStandalone :TMessagesProj_AppHuawei; do
    grep -q "\[no-minify\] $m " gradle-build.log || { echo "::error::init 未覆盖模块 $m"; exit 1; }
done
echo "自检通过：3 个模块均已关闭混淆"

# ccache 注入自检（仅警告：属优化项，不影响产物正确性）
grep -qE '\[ccache\] :TMessagesProj$' gradle-build.log \
    || echo "::warning::init 未向 TMessagesProj 注入 ccache 套壳（构建仍有效，但未加速）"

# ABI 收窄自检（仅警告）：① init 是否打印 [abi] ② 实际编译的 ABI 是否只剩请求的
if [ -n "${CI_ABI:-}" ]; then
    grep -qE "\[abi\] :TMessagesProj -> " gradle-build.log \
        || echo "::warning::init 未打印 [abi] 行（ABI 收窄可能未生效）"
    want="$(printf '%s' "$CI_ABI" | tr ',' '\n' | sort | paste -sd, -)"
    built="$(grep -oE 'configureCMake[A-Za-z]+\[[a-z0-9_-]+\]' gradle-build.log \
             | sed 's/.*\[//; s/\]$//' | sort -u | paste -sd, - || true)"
    if [ -z "$built" ]; then
        echo "::warning::日志里没有 configureCMake 任务行，跳过编译层 ABI 自检"
    elif [ "$built" != "$want" ]; then
        echo "::warning::实际编译的 ABI [${built}] ≠ 请求 [${want}]（多编的 ABI 白耗构建时间）"
    else
        echo "编译层 ABI 自检通过：${built}"
    fi
fi

# ── 2. 版本与命名 ──
VN=""; VC=""
. "$(dirname "$0")/version.sh"
read_version || exit 1
SHA="$(git rev-parse --short HEAD)"
NAME="telegram-${VN}-${VC}${ABI_SUFFIX:-}-aar"
echo "main=${NAME}.apk" >> "$GITHUB_OUTPUT"
echo "web=${NAME}-web.apk" >> "$GITHUB_OUTPUT"
echo "huawei=${NAME}-huawei.apk" >> "$GITHUB_OUTPUT"
mkdir -p dist

# ── 3. 搬运产物 ──
# 从对应变体的 AGP 元数据读取唯一 APK。旧产物没有元数据时沿用原路径。
req() {
    local apk_path="$1" dest="$2" variant_dir output_name
    variant_dir="$(dirname "$apk_path")"
    if [ -f "$variant_dir/output-metadata.json" ]; then
        if ! output_name="$(jq -er '
            .elements
            | select(type == "array" and length == 1)
            | .[0].outputFile
            | strings
            | select(test("^[^/\\\\]+[.]apk$"))
        ' "$variant_dir/output-metadata.json")"; then
            echo "::error::无法从 $variant_dir/output-metadata.json 确定唯一的 APK"
            return 1
        fi
        apk_path="$variant_dir/$output_name"
    fi
    if [ -f "$apk_path" ]; then
        cp "$apk_path" "dist/$dest"
    else
        echo "::error::缺少产物 $dest（预期路径：$apk_path）"
        find "$variant_dir/.." -type f 2>/dev/null | head -n 30 >&2 || true
        return 1
    fi
}
req "TMessagesProj_App/build/outputs/apk/afat/release/app.apk"               "${NAME}.apk"
req "TMessagesProj_AppStandalone/build/outputs/apk/afat/standalone/app.apk" "${NAME}-web.apk"
req "TMessagesProj_AppHuawei/build/outputs/apk/afat/release/app-huawei.apk" "${NAME}-huawei.apk"

# ── 4. ABI 终审：APK 内 lib 目录集合必须与请求一致 ──
if [ -n "${CI_ABI:-}" ]; then
    exp="$(printf '%s' "$CI_ABI" | tr ',' '\n' | sort | paste -sd, -)"
    for f in dist/*.apk; do
        act="$(unzip -l "$f" | grep -oE 'lib/[^/]+/' | sort -u | sed 's|lib/||; s|/$||' | paste -sd, - || true)"
        if [ "$act" != "$exp" ]; then
            echo "::error::ABI 不符（$(basename "$f")）：实际 [${act}] ≠ 请求 [${exp}]"
            exit 1
        fi
    done
    echo "ABI 自检通过：${exp}"
fi

# ── 5. latest.json：App 更新检查的固定入口 ──
#   文件名、URL、字段名一次性冻结 —— 改了就断老客户端。
#   客户端请求 <repo>/releases/latest/download/latest.json（资产下载，不吃 API 限额）；
#   /releases/latest 只认最新正式 Release（不含草稿/预发布），缺失该资产即 404、不会回退。
#   version = 裸版本名（无 v 前缀）；version_code = 整数（--argjson，客户端 optInt 直读）。
sha_of() { sha256sum "dist/$1" | cut -d' ' -f1; }
jq -n \
    --arg v "$VN" --argjson vc "$VC" --arg abi "${CI_ABI:-4abi}" \
    --arg base "https://github.com/${GITHUB_REPOSITORY}/releases/download/${RELEASE_TAG}" \
    --arg n "$NAME" --arg s "${NAME#telegram-}" \
    --arg h1 "$(sha_of "${NAME}.apk")" \
    --arg h2 "$(sha_of "${NAME}-web.apk")" \
    --arg h3 "$(sha_of "${NAME}-huawei.apk")" \
    '{
       version: $v, version_code: $vc, abi: $abi,
       apks: [
         {label: ("主版 ("   + $s + ")"),           url: ($base + "/" + $n + ".apk"),           sha256: $h1},
         {label: ("web 版 (" + $s + "-web" + ")"),  url: ($base + "/" + $n + "-web.apk"),       sha256: $h2},
         {label: ("华为版 (" + $s + "-huawei" + ")"), url: ($base + "/" + $n + "-huawei.apk"),  sha256: $h3}
       ]
     }' > dist/latest.json
jq -c . dist/latest.json

# ── 6. Release 正文（3 列表格）──
row() {
    local f="$1"
    if [ -n "${RELEASE_TAG:-}" ]; then
        echo "| [\`$f\`](https://github.com/${GITHUB_REPOSITORY}/releases/download/${RELEASE_TAG}/$f) | $2 | $3 |"
    else
        echo "| \`$f\` | $2 | $3 |"
    fi
}
NOTES="$RUNNER_TEMP/RELEASENOTES.md"
{
    echo "# Telegram ${VN} (${VC})"
    echo
    echo "- commit: \`${SHA}\`"
    echo "- 构建形态：无混淆（R8 全关）· ABI：${CI_ABI:-仓库默认 4 ABI} · 签名 = 仓库 release.keystore · firebase-installations AAR 已打 FCM 签名补丁"
    # 上游变更走 API：浅克隆（fetch-depth 1）下 git log 只看得到 1 条提交
    UP="$(gh api "repos/${GITHUB_REPOSITORY}/commits?sha=${SHA}&per_page=20" \
          --jq '[.[] | select(.commit.message | startswith("update to "))][0].commit.message // empty | split("\n")[0]' \
          2>/dev/null || true)"
    if [ -n "$UP" ]; then
        echo "- 上游变更：${UP}"
    fi
    echo
    echo "| 文件 | 包名 | 说明 |"
    echo "|---|---|---|"
    row "${NAME}.apk"        "org.telegram.messenger"     "主版"
    row "${NAME}-web.apk"    "org.telegram.messenger.web" "独立包名，可与主版并存"
    row "${NAME}-huawei.apk" "org.telegram.messenger"     "华为渠道（HMS），与主版同包名互相覆盖"
} > "$NOTES"

echo "RELEASE_TITLE=Telegram ${VN} (${VC}) · AAR patch" >> "$GITHUB_ENV"
ls -lh dist/
{
    echo "### 构建完成：${VN} (${VC}) @ \`${SHA}\`，Release：${RELEASE_TAG:-（本次未发布）}"
    (cd dist && sha256sum *.apk)
} >> "$GITHUB_STEP_SUMMARY"
