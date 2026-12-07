#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
info=Resources/AppInfo.plist
version="$(plutil -extract CFBundleShortVersionString raw "$info")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid release version" >&2; exit 1; }
tag="v$version"
source_commit="$(git rev-parse --verify HEAD)"
output="$root/dist/publish/$tag"
zip="BTConsoleBridge-$version.zip"
dmg="BTConsoleBridge-$version.dmg"
check() { swift script/update-signing.swift verify "$output" "$info" "$source_commit"; }

case "${1:-}" in
    prepare)
        mode="${2:---local}"
        case "$mode" in
            --local) products=dist/local; input_dmg="$products/BTConsoleBridge-$version-local.dmg"; distribution=local ;;
            --release) products=dist/release; input_dmg="$products/BTConsoleBridge.dmg"; distribution=developer-id ;;
            *) echo "Use prepare --local or prepare --release" >&2; exit 2 ;;
        esac
        git diff --quiet HEAD -- App Agent Packages Resources Package.swift script || {
            echo "Commit build inputs before preparing a release" >&2; exit 1;
        }
        [[ -z "$(git ls-files --others --exclude-standard -- App Agent Packages Resources script)" ]] || {
            echo "Commit untracked build inputs first" >&2; exit 1;
        }
        ./script/package.sh "$mode"
        app="$products/BTConsoleBridge.app"
        cmp -s "$info" "$app/Contents/Info.plist" || { echo "App metadata differs from release source" >&2; exit 1; }
        mkdir -p "$output"
        stage="$(mktemp -d "$output/.prepare.XXXXXX")"
        trap 'rm -rf "$stage"' EXIT
        ditto -c -k --sequesterRsrc --keepParent "$app" "$stage/$zip"
        cp "$input_dmg" "$stage/$dmg"
        swift script/update-signing.swift sign "$stage" "$info" "$source_commit" "$app/Contents/MacOS/BTConsoleBridge" "$distribution"
        for file in "$zip" "$dmg" update.json; do mv -f "$stage/$file" "$output/$file"; done
        echo "$output"
        ;;
    verify) check ;;
    publish)
        check
        remote="${2:-origin}"
        case "$remote" in -*) echo "Invalid remote name" >&2; exit 2 ;; esac
        temp="$(mktemp -d)"
        trap 'rm -rf "$temp"' EXIT
        repository="$(git rev-parse --show-toplevel)"
        # A separate Git index stages only the three signed release files. The source
        # checkout and its index never contain DMGs or ZIPs.
        export GIT_INDEX_FILE="$temp/index"
        git -C "$repository" read-tree --empty
        for file in "$zip" "$dmg" update.json; do
            oid="$(git hash-object -w -- "$output/$file")"
            git -C "$repository" update-index --add --cacheinfo "100644,$oid,$file"
        done
        tree="$(git write-tree)"
        staged="$(git commit-tree "$tree" -p "$source_commit" -m "Stage signed assets for $tag")"
        git push --atomic "$remote" "$staged:refs/heads/release-assets/$tag" "$source_commit:refs/tags/$tag"
        ;;
    *) echo "Usage: $0 prepare [--local|--release] | verify | publish [remote]" >&2; exit 2 ;;
esac
