#!/usr/bin/env bash
set -Eeuo pipefail
# Load only the helper, without running the live deployment entry point.
source <(sed -n '/^prune_releases() {$/,/^}$/p' "$(dirname "$0")/deploy-release.sh")
base=$(mktemp -d)
trap 'rm -rf -- "$base"' EXIT
mkdir "$base/releases" "$base/shared" "$base/releases/manual"
path() { echo "$base/releases/build-$1-1-abcdefgh"; }
make_release() {
    local dir marker
    dir=$(path "$1")
    for marker in IgelPortal.Web.dll IgelPortal.Web.runtimeconfig.json; do
        mkdir -p "$dir/$(dirname "$marker")"
        echo test > "$dir/$marker"
    done
    ln -s "$base/shared" "$dir/data"
    touch -d "@$1" "$dir"
}
for id in 1 2 3 4 5; do make_release "$id"; done
ln -s "$base/shared" "$(path 6)"
mkdir "$(path 7)"
ln -s "$(path 1)" "$base/current"
if prune_releases "$base" "$(path 2)" "$(path 1)" 3; then exit 1; fi
[[ -d $(path 3) ]]
prune_releases "$base" "$(path 1)" "$(path 2)" 3
[[ -d $(path 1) && -d $(path 2) && -d $(path 5) && ! -e $(path 3) && ! -e $(path 4) ]]
make_release 8
ln -sfn "$(path 8)" "$base/current"
prune_releases "$base" "$(path 8)" "$(path 1)" 3
[[ -d $(path 2) && ! -e $(path 5) ]]
prune_releases "$base" "$(path 8)" "$(path 1)" 2
[[ ! -e $(path 2) && -d $(path 8) && -d $(path 1) ]]
[[ -L $(path 6) && -d $(path 7) && -d $base/shared && -d $base/releases/manual ]]
echo 'Release retention passed.'
