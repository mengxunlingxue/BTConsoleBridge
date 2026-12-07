#!/bin/bash
# GitHub Actions reads this script from the tagged source commit.
set -euo pipefail
cd "$(dirname "$0")/.."
info=Resources/AppInfo.plist
version="$(plutil -extract CFBundleShortVersionString raw "$info")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "${RELEASE_TAG:?}" == "v$version" ]] || {
    echo "Tag and source version must match" >&2; exit 1;
}
commit="$(git rev-parse HEAD)"
tag="$RELEASE_TAG"
ref="refs/heads/release-assets/$tag"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
output="$temp/assets"
mkdir "$output"
files=("BTConsoleBridge-$version.zip" "BTConsoleBridge-$version.dmg" update.json)

verify() { swift script/update-signing.swift verify "$1" "$info" "$commit"; }
verify_published() {
    local dir="$temp/published"
    mkdir "$dir"
    gh api "repos/{owner}/{repo}/releases/latest" > "$temp/latest.json"
    local latest
    latest="$(jq -r '.tag_name' "$temp/latest.json")"
    if [[ "$latest" == "$tag" ]]; then
        cp "$temp/latest.json" "$temp/release.json"
    else
        # Rechecking an older tag must never move the latest release backwards.
        echo "Latest release is $latest; checking published tag $tag"
        gh api "repos/{owner}/{repo}/releases/tags/$tag" > "$temp/release.json"
    fi
    jq -e --arg tag "$tag" '.tag_name == $tag and .draft == false and .prerelease == false' "$temp/release.json" >/dev/null
    for file in "${files[@]}"; do
        asset_id="$(jq -er --arg name "$file" '[.assets[] | select(.name == $name)] | select(length == 1) | .[0].id' "$temp/release.json")"
        gh api -H 'Accept: application/octet-stream' "repos/{owner}/{repo}/releases/assets/$asset_id" > "$dir/$file"
    done
    verify "$dir"
    shasum -a 256 "$dir/"*
    echo "Verified published GitHub API assets; latest=$latest; release=$(jq -r '.html_url' "$temp/release.json")"
}
get_assets() {
    local dir="$1"
    for file in "${files[@]}"; do gh release download "$tag" --pattern "$file" --dir "$dir"; done
}
staged="$(git ls-remote --heads origin "$ref" | awk '{print $1}')"
clean_stage() {
    if [[ -n "$staged" ]]; then git push --force-with-lease="$ref:$staged" origin ":$ref"; fi
}
# A rerun after publication verifies the already-published bytes, including
# their signature and source commit. A published release stays immutable.
state="$(gh release view "$tag" --json isDraft --jq '.isDraft' 2>/dev/null || true)"
if [[ "$state" == false ]]; then
    verify_published
    clean_stage
    exit 0
fi

if [[ -n "$staged" ]]; then
    git fetch --no-tags --depth=2 origin "$ref"
    [[ "$(git rev-parse FETCH_HEAD)" == "$staged" && "$(git rev-parse FETCH_HEAD^)" == "$commit" ]] || {
        echo "Staged assets must be based on this source commit" >&2; exit 1;
    }
    for file in "${files[@]}"; do git show "$staged:$file" > "$output/$file"; done
elif [[ -n "${BTCONSOLE_UPDATE_PRIVATE_KEY:-}" ]]; then
    ./Tests/run-local.sh
    ./Tests/run-installer.sh
    ./script/release.sh prepare --local
    for file in "${files[@]}"; do cp "dist/publish/$tag/$file" "$output/$file"; done
else
    echo "Stage signed assets with script/release.sh publish, or configure the matching CI signing key." >&2
    exit 1
fi
verify "$output"

if [[ "$state" != true ]]; then
    distribution="$(jq -r '.payload | @base64d | fromjson | .distribution' "$output/update.json")"
    if [[ "$distribution" == developer-id ]]; then
        signing='本版使用 Developer ID Application 签名，并已通过 Apple 公证。'
    else
        signing='本版为 ad-hoc 签名测试包，适用于本地测试。'
    fi
    cat > "$temp/notes.md" <<EOF
支持 Intel 和 Apple Silicon，最低系统版本为 macOS 14。$signing

首次安装请打开 \`BTConsoleBridge-$version.dmg\`，将 BTConsoleBridge.app 拖入「应用程序」。覆盖旧版前，请从菜单栏「更多 → 高级 → 准备更新并退出」停止桥接服务并退出应用。
已支持在线更新的版本可在菜单栏设置里检查更新。ZIP 和 update.json 供应用内更新使用，清单包含 Ed25519 签名。
EOF
    notes="Docs/ReleaseNotes/$version.md"
    if [[ -s "$notes" ]]; then
        gh release create "$tag" --verify-tag --draft --title "BTConsole Bridge $version" --notes-file "$notes"
    else
        gh release create "$tag" --verify-tag --draft --title "BTConsole Bridge $version" --notes-file "$temp/notes.md" --generate-notes
    fi
fi
gh release upload "$tag" "$output/${files[0]}" "$output/${files[1]}" "$output/${files[2]}" --clobber
# Stable clients only see the release after every uploaded byte has been verified.
mkdir "$temp/uploaded"
get_assets "$temp/uploaded"
verify "$temp/uploaded"
gh release edit "$tag" --draft=false
verify_published
clean_stage
