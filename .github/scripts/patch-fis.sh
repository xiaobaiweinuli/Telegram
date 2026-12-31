#!/usr/bin/env bash
# 下载 firebase-installations AAR → ASM 打补丁 → 装进 gradle/local-m2
#
# 为什么需要：Telegram 用仓库 dummy keystore 签名，与官方证书不同。
#   Firebase Installations 用 X-Android-Cert 上报签名，Google 按「包名+证书」白名单校验，
#   重签名后必然 403 → FCM 拿不到 token → 收不到推送。
#   本脚本把上报的指纹改成官方值，使校验通过（不改 APK 签名，不影响覆盖安装）。
#
# 版本自动跟随：从 build.gradle 的 firebase-bom 版本 → BOM POM 解析 messaging 版本 →
#   messaging POM 解析 installations 版本。上游升级 Firebase 时无需人工改版本号。
#   补丁目标方法若被改名/移除，这里会硬失败而非静默出错。
set -euo pipefail

ASM_VER=9.7
ASM_URL="https://repo1.maven.org/maven2/org/ow2/asm/asm/${ASM_VER}/asm-${ASM_VER}.jar"
MAVEN_BASE="https://dl.google.com/dl/android/maven2/com/google/firebase"

# ── 1. 读取 Firebase BOM，并从 BOM POM 解析实际依赖版本 ──
BOM_VER="$(grep -ho 'firebase-bom:[0-9.]*' TMessagesProj/build.gradle \
          | head -1 | cut -d: -f2 || true)"
[ -n "$BOM_VER" ] || { echo "::error::未能从 TMessagesProj/build.gradle 解析 firebase-bom 版本"; exit 1; }

curl -fsSL --max-time 60 \
    -o /tmp/firebase-bom.pom \
    "${MAVEN_BASE}/firebase-bom/${BOM_VER}/firebase-bom-${BOM_VER}.pom" \
    || { echo "::error::下载 firebase-bom ${BOM_VER} POM 失败"; exit 1; }
MSG_VER="$(python3 -c '
import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
for dep in root.iter():
    if dep.tag.rsplit("}", 1)[-1] != "dependency":
        continue
    fields = {child.tag.rsplit("}", 1)[-1]: (child.text or "").strip() for child in dep}
    if fields.get("groupId") == "com.google.firebase" and fields.get("artifactId") == "firebase-messaging":
        print(fields.get("version", ""))
        break
' /tmp/firebase-bom.pom)"
[ -n "$MSG_VER" ] || { echo "::error::未能从 firebase-bom ${BOM_VER} 的 POM 解析 firebase-messaging 版本"; exit 1; }

echo "firebase-bom=${BOM_VER} → firebase-messaging=${MSG_VER}"

MSG_POM="$(curl -fsSL --max-time 60 \
    "${MAVEN_BASE}/firebase-messaging/${MSG_VER}/firebase-messaging-${MSG_VER}.pom" || true)"
FIS_VER="$(printf '%s' "$MSG_POM" | tr -d '\n' \
           | grep -o '<artifactId>firebase-installations</artifactId>[^<]*<version>[0-9.]*' \
           | grep -o '<version>[0-9.]*' | head -1 | cut -d'>' -f2 || true)"
[ -n "$FIS_VER" ] || { echo "::error::未能从 firebase-messaging ${MSG_VER} 的 POM 解析 installations 版本"; exit 1; }
echo "firebase-messaging=${MSG_VER} → firebase-installations=${FIS_VER}"

# ── 2. 下载官方 AAR + POM ──
BASE="${MAVEN_BASE}/firebase-installations/${FIS_VER}"
curl -sSL --max-time 120 -o /tmp/fis.aar "${BASE}/firebase-installations-${FIS_VER}.aar"
curl -sSL --max-time 60  -o /tmp/fis.pom "${BASE}/firebase-installations-${FIS_VER}.pom"
[ -s /tmp/fis.aar ] || { echo "::error::下载 AAR 失败"; exit 1; }

# ── 3. 取 ASM（补丁程序以单文件源码模式直接执行，无需 javac）──
curl -sSL --max-time 120 -o /tmp/asm.jar "$ASM_URL"

# ── 4. 打补丁（作用在 AAR 内的 classes.jar）──
rm -rf /tmp/fiswork && mkdir -p /tmp/fiswork
cd /tmp/fiswork
unzip -q /tmp/fis.aar classes.jar
java -cp /tmp/asm.jar "$GITHUB_WORKSPACE/.github/scripts/PatchFis.java" classes.jar | tee /tmp/fis-patch.log
grep -q 'patched:' /tmp/fis-patch.log \
    || { echo "::error::补丁失败：Firebase 可能改了 getFingerprintHashForPackage"; exit 1; }
# 原地替换归档内的 classes.jar（zip 只更新这一个成员，其余原样保留）
zip -q /tmp/fis.aar classes.jar
cd "$GITHUB_WORKSPACE"
# 完整性自检：条目数不变且能通过 CRC
unzip -t /tmp/fis.aar > /dev/null || { echo "::error::补丁后 AAR 损坏"; exit 1; }

# ── 5. 装进本地 maven 仓库 ──
DEST="$GITHUB_WORKSPACE/gradle/local-m2/com/google/firebase/firebase-installations/${FIS_VER}"
mkdir -p "$DEST"
cp /tmp/fis.aar "$DEST/firebase-installations-${FIS_VER}.aar"
cp /tmp/fis.pom "$DEST/firebase-installations-${FIS_VER}.pom"

echo "已生成补丁 AAR: $DEST"
ls -l "$DEST"

# ── 6. 记录版本供后续断言 ──
echo "FIS_VER=${FIS_VER}" >> "$GITHUB_ENV"
