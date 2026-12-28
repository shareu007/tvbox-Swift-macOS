#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
source scripts/build_paths.sh

SCHEME="tvbox"
CONFIGURATION="Release"
ARCHIVE_PATH="${TVBOX_DERIVED_DATA_PATH}/Archives/TVBox-iOS.xcarchive"
EXPORT_PATH="${TVBOX_DERIVED_DATA_PATH}/Packaging/iOS/exported"
EXPORT_OPTIONS="Config/Local/ExportOptions.plist"
OUTPUT_IPA="${TVBOX_DERIVED_DATA_PATH}/Packages/TVBox.ipa"
MODE="signed"
CHECK_ONLY=0
PACKAGE_EXISTING=0

usage() {
    cat <<'EOF'
用法: ./package_ios.sh [--unsigned] [--check] [--package-existing]

  --check  只检查 Xcode、iOS 平台和签名配置，不清理或构建产物。
  --unsigned  生成需要自行签名的 iPhone/iPad 预览 IPA，不使用开发者证书。
  --package-existing  仅包装统一构建目录内现成的真机程序，须与 --unsigned 合用。
EOF
}

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "❌ 缺少命令: $1" >&2
        exit 1
    fi
}

preflight() {
    require_command xcodebuild
    require_command xcodegen
    require_command plutil
    require_command security

    if (( PACKAGE_EXISTING == 1 )); then
        require_command python3
        require_command ditto
        require_command xcrun
        if [[ ! -f "${TVBOX_DERIVED_DATA_PATH}/Build/Products/Release-iphoneos/TVBox.app/TVBox" ]]; then
            echo "❌ 统一构建目录中没有已编译的 iOS 真机程序。" >&2
            return 1
        fi
        echo "✅ 已找到真机程序；包装时将重新检查架构、版本及包内容。"
        return 0
    fi

    local destinations
    destinations="$(
        xcodebuild \
            -project tvbox.xcodeproj \
            -scheme "$SCHEME" \
            -derivedDataPath "$TVBOX_DERIVED_DATA_PATH" \
            -showdestinations 2>&1 || true
    )"
    if grep -Eq 'platform:iOS.*error:.*(is not installed|not installed)' <<<"$destinations"; then
        echo "❌ Xcode 的 iOS 平台组件尚未完整安装。" >&2
        echo "   请在 Xcode > Settings > Components 安装 iOS，" >&2
        echo "   或运行: xcodebuild -downloadPlatform iOS" >&2
        return 1
    fi
    if ! grep -q 'platform:iOS' <<<"$destinations"; then
        echo "❌ 当前 Xcode 没有可用的 iOS 构建目标。" >&2
        return 1
    fi

    if [[ "$MODE" == "unsigned" ]]; then
        require_command python3
        require_command ditto
        require_command xcrun
        echo "✅ iOS 未签名预览打包预检通过；不需要 Apple 开发者证书。"
        return 0
    fi

    local build_settings
    build_settings="$(
        xcodebuild \
            -project tvbox.xcodeproj \
            -scheme "$SCHEME" \
            -configuration "$CONFIGURATION" \
            -sdk iphoneos \
            -derivedDataPath "$TVBOX_DERIVED_DATA_PATH" \
            -showBuildSettings 2>/dev/null || true
    )"

    local team_id
    team_id="$(
        awk -F ' = ' '/^[[:space:]]*DEVELOPMENT_TEAM = / && $2 != "" { print $2; exit }' \
            <<<"$build_settings"
    )"
    if [[ -z "$team_id" ]]; then
        echo "❌ 未配置 Apple Developer Team。" >&2
        echo "   请复制 Config/Templates/Signing.example.xcconfig 到" >&2
        echo "   Config/Local/Signing.xcconfig，并填写本机签名信息。" >&2
        return 1
    fi

    local bundle_id
    bundle_id="$(
        awk -F ' = ' '/^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER = / && $2 != "" { print $2; exit }' \
            <<<"$build_settings"
    )"
    if [[ -z "$bundle_id" ]]; then
        echo "❌ 未解析到 iOS Bundle Identifier。" >&2
        return 1
    fi
    if [[ "$bundle_id" == "com.tvbox.app" ]]; then
        echo "⚠️  当前仍使用公共示例 Bundle ID；若 App ID 冲突，请在本地签名配置中改为唯一值。"
    fi

    if [[ -f "$EXPORT_OPTIONS" ]]; then
        plutil -lint "$EXPORT_OPTIONS" >/dev/null
        if grep -q 'YOUR_TEAM_ID' "$EXPORT_OPTIONS"; then
            echo "❌ $EXPORT_OPTIONS 仍包含占位 Team ID。" >&2
            return 1
        fi
        echo "✅ 已找到本地 IPA 导出配置。"
    else
        echo "ℹ️  未找到 $EXPORT_OPTIONS；本次只会生成 xcarchive。"
    fi

    local valid_identities
    valid_identities="$(
        security find-identity -v -p codesigning 2>/dev/null |
            awk '/valid identities found/ { print $1; exit }'
    )"
    if [[ "${valid_identities:-0}" == "0" ]]; then
        echo "⚠️  钥匙串暂时没有可用签名证书；Xcode 会尝试从已登录账号自动创建或下载。"
    fi

    echo "✅ iOS 打包预检通过（签名值未输出）。"
}

for argument in "$@"; do
    case "$argument" in
        --unsigned) MODE="unsigned" ;;
        --check) CHECK_ONLY=1 ;;
        --package-existing) PACKAGE_EXISTING=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

if (( PACKAGE_EXISTING == 1 )) && [[ "$MODE" != "unsigned" ]]; then
    echo "❌ --package-existing 须与 --unsigned 合用。" >&2
    exit 2
fi

if (( CHECK_ONLY == 1 )); then
    preflight
    exit 0
fi

package_unsigned() {
    local built_app="${TVBOX_DERIVED_DATA_PATH}/Build/Products/Release-iphoneos/TVBox.app"
    local stage="${TVBOX_DERIVED_DATA_PATH}/Packaging/iOS/unsigned"
    local staged_app="${stage}/Payload/TVBox.app"

    ./scripts/audit_public_tree.sh
    if (( PACKAGE_EXISTING == 0 )); then
        xcodebuild \
        -project tvbox.xcodeproj \
        -scheme "$SCHEME" \
        -configuration "$CONFIGURATION" \
        -destination "generic/platform=iOS" \
        -derivedDataPath "$TVBOX_DERIVED_DATA_PATH" \
        CODE_SIGNING_ALLOWED=NO \
        CODE_SIGNING_REQUIRED=NO \
        SUPPORTS_MACCATALYST=NO \
        TVBOX_ICLOUD_ENABLED=NO \
        TVBOX_INCLUDE_LOCAL_CONFIG=0 \
        ARCHS=arm64 \
        ONLY_ACTIVE_ARCH=NO \
            build
    fi

    [[ -d "$built_app" ]] || { echo "❌ 未生成 iOS 真机应用。" >&2; return 1; }
    rm -rf "$stage"
    mkdir -p "${stage}/Payload" "${TVBOX_DERIVED_DATA_PATH}/Packages"
    ditto "$built_app" "$staged_app"
    # Only touch the generated staging copy. Signing tools will sign all nested
    # frameworks with the user's own identity when this preview is installed.
    find "$staged_app" -type d -name _CodeSignature -prune -exec rm -rf {} +
    find "$staged_app" -type f -name embedded.mobileprovision -delete
    xcrun strip -S "${staged_app}/TVBox"
    python3 scripts/audit_ios_bundle.py "$staged_app"

    local version build_number output pending
    version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${staged_app}/Info.plist")"
    build_number="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${staged_app}/Info.plist")"
    output="${TVBOX_DERIVED_DATA_PATH}/Packages/TVBox-iOS-iPadOS-${version}-build${build_number}-unsigned.ipa"
    pending="${output}.partial.zip"
    rm -f "$pending"
    (cd "$stage" && COPYFILE_DISABLE=1 /usr/bin/zip -qry "$pending" Payload)
    /usr/bin/unzip -tq "$pending"
    mv -f "$pending" "$output"
    echo "✅ 未签名 IPA: $output"
    echo "ℹ️  此包需要自行签名安装；夸克同步可用，CloudKit 同步关闭。"
}

if (( PACKAGE_EXISTING == 0 )); then
    echo "生成最新 Xcode 工程..."
    xcodegen generate >/dev/null
fi
preflight

if [[ "$MODE" == "unsigned" ]]; then
    package_unsigned
    exit 0
fi

echo "清理上次的 iOS 打包产物..."
rm -rf "$ARCHIVE_PATH" "$EXPORT_PATH"
rm -f "$OUTPUT_IPA"
mkdir -p "${TVBOX_DERIVED_DATA_PATH}/Archives" "${TVBOX_DERIVED_DATA_PATH}/Packages"

if [[ "${TVBOX_INCLUDE_LOCAL_CONFIG:-0}" == "1" ]]; then
    echo "⚠️  本次个人构建会包含 Config/Local/TVBoxPresets.json，请勿公开发布产物。"
else
    echo "Release 使用公开空预设，不会把本机接口打入安装包。"
fi

echo "开始构建 iOS Archive（Xcode 自动签名）..."
xcodebuild archive \
    -project tvbox.xcodeproj \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$TVBOX_DERIVED_DATA_PATH" \
    -archivePath "$ARCHIVE_PATH" \
    -allowProvisioningUpdates

if [[ ! -f "$EXPORT_OPTIONS" ]]; then
    echo "✅ Archive 已生成: $ARCHIVE_PATH"
    echo "   创建 $EXPORT_OPTIONS 后重跑脚本可自动导出 IPA。"
    exit 0
fi

echo "导出 IPA..."
mkdir -p "$EXPORT_PATH"
xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportOptionsPlist "$EXPORT_OPTIONS" \
    -exportPath "$EXPORT_PATH" \
    -allowProvisioningUpdates

shopt -s nullglob
ipa_files=("$EXPORT_PATH"/*.ipa)
shopt -u nullglob
if (( ${#ipa_files[@]} == 0 )); then
    echo "❌ 导出完成，但没有找到 IPA 文件。" >&2
    exit 1
fi

cp "${ipa_files[0]}" "$OUTPUT_IPA"
echo "✅ 打包完成: $OUTPUT_IPA"
