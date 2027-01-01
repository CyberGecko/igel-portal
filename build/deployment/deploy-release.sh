#!/usr/bin/env bash
set -Eeuo pipefail
umask 022

# Called under the deployment lock after successful health checks.
# Count the active and actual previous targets, even after a manual rollback.
prune_releases() {
    local base=$1 active=$2 prior=$3 keep=$4
    local dir="$base/releases" history="$base/.release-history"
    local name path marker sorted last='' older='' tmp
    local reserve=''
    local -a candidates=()
    [[ $base =~ ^/[a-zA-Z0-9/_.-]+$ && $base != / &&
       $(realpath -e -- "$dir") == "$dir" && -L $base/current &&
       $(readlink -e -- "$base/current") == "$active" ]] || return 1
    [[ -n $prior ]] || return 0
    [[ $prior != "$active" && ( $keep == 2 || $keep == 3 ) ]] || return 1

    # Refuse to descend into volumes (including bind mounts).
    awk -v prefix="$dir/" 'index($5,prefix)==1 {exit 1}' /proc/self/mountinfo || return 1
    sorted=$(find "$dir" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
        -regex '.*/build-[0-9]+-[0-9]+-[a-zA-Z0-9]{8}' -printf '%T@ %f\n' | LC_ALL=C sort -rn) || return 1
    local seen_active=false seen_prior=false
    while read -r _ name; do
        [[ $name =~ ^build-[0-9]+-[0-9]+-[a-zA-Z0-9]{8}$ ]] || continue
        path="$dir/$name"
        for marker in IgelPortal.Web.dll IgelPortal.Web.runtimeconfig.json; do
            [[ -f $path/$marker && -s $path/$marker &&
               $(realpath -e -- "$path/$marker") == "$path/$marker" ]] || continue 2
        done
        case "$path" in
            "$active") seen_active=true ;;
            "$prior") seen_prior=true ;;
            *) candidates+=("$path") ;;
        esac
    done <<< "$sorted"
    [[ $seen_active == true && $seen_prior == true ]] || return 1

    # Prefer the last recorded rollback target over directory timestamps.
    if [[ -f $history && ! -L $history ]]; then
        read -r last older < "$history" || return 1
    fi
    tmp=$(mktemp "$base/.history.XXXXXXXX") || return 1
    printf '%s %s\n' "$active" "$prior" > "$tmp" && mv -Tf -- "$tmp" "$history" ||
        { rm -f -- "$tmp"; return 1; }
    if [[ $keep == 3 && ${#candidates[@]} -gt 0 ]]; then
        reserve=${candidates[0]}
        for path in "${candidates[@]}"; do
            if [[ $last == "$prior" && $path == "$older" ]]; then reserve=$path; fi
        done
    fi
    for path in "${candidates[@]}"; do
        [[ $path != "${reserve:-}" ]] || continue
        [[ -L $base/current && $(readlink -e -- "$base/current") == "$active" &&
           -d $path && ! -L $path && $(realpath -e -- "$path") == "$path" ]] || return 1
        echo "Removing old release $path"
        rm -rf --one-file-system -- "$path" || return 1
    done
}

[[ $# == 5 ]] || exit 2
root=$1
service=$2
health_origin=$3
release_id=$4
upload=$5
[[ "$root" =~ ^/var/www/[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] || exit 2
[[ "$service" =~ ^[a-zA-Z0-9_-]+\.service$ ]] || exit 2
[[ "$health_origin" =~ ^http://127\.0\.0\.1:[1-9][0-9]{0,4}$ ]] || exit 2
[[ "$release_id" =~ ^build-[0-9]+-[0-9]+-[a-zA-Z0-9]{8}$ ]] || exit 2
[[ "$upload" =~ ^/tmp/igel-portal-deploy\.[a-zA-Z0-9]{8}$ ]] || exit 2

test -d "$root/releases"
test -s "$root/shared/appsettings.json"
exec 9>"$root/.deploy.lock"
flock -w 120 9

previous=''
if [[ -L "$root/current" ]]; then
    previous=$(readlink -f "$root/current")
    [[ "$previous" == "$root/releases/"* && -d "$previous" ]] || exit 2
elif [[ -e "$root/current" ]]; then
    echo 'current must be a symbolic link.' >&2
    exit 2
fi

(cd "$upload" && sha256sum --check --strict web.tar.gz.sha256)
release="$root/releases/$release_id"
mkdir -- "$release"
tar --extract --gzip --no-same-owner --no-same-permissions --file="$upload/web.tar.gz" --directory="$release"
test -s "$release/IgelPortal.Web.dll"
test -s "$release/IgelPortal.Web.runtimeconfig.json"
for config in "$root"/shared/appsettings*.json; do
    ln -s -- "$config" "$release/$(basename "$config")"
done

switch_current() {
    local target=$1
    local link="$root/.current-$release_id"
    ln -s -- "$target" "$link" || return
    mv -Tf -- "$link" "$root/current"
}

verify_health() {
    local probe status attempt
    for probe in live ready; do
        status=''
        for attempt in {1..12}; do
            status=$(curl --silent --output /dev/null --write-out '%{http_code}' \
                --connect-timeout 3 --max-time 5 --header 'X-Forwarded-Proto: https' "$health_origin/health/$probe") || status=''
            [[ "$status" == 200 ]] && break
            sleep 3
        done
        [[ "$status" == 200 ]] || return 1
    done
    systemctl is-active --quiet "$service"
}

rollback() {
    trap - EXIT
    if [[ -n "$previous" ]]; then
        echo 'Activation failed. Restoring the previous application release.' >&2
        switch_current "$previous" && sudo -n systemctl restart "$service" && verify_health ||
            echo 'Rollback health check failed.' >&2
    else
        echo 'First activation failed.' >&2
        sudo -n systemctl stop "$service"
        rm -f -- "$root/current"
    fi
    exit 1
}

switch_current "$release"
trap rollback EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
sudo -n systemctl restart "$service"
verify_health
trap - EXIT TERM INT
echo "Activated $release_id."
prune_releases "$root" "$release" "$previous" 3 || echo "Warning: release cleanup incomplete." >&2
