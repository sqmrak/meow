#!/bin/bash
# Run inside the guest. SSH passes the kind and decimal sizes, then the
# file contents on stdin. Host filenames never enter a command or archive.
set -e
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077
fail() { echo "$*" >&2; exit 1; }
test -x /usr/libexec/brighton_ctl || fail 'The guest has no brighton_ctl'
attempts=0
while [[ -x /usr/libexec/brighton-cydia/bootstrap && ! -f /var/lib/brighton/cydia-ready ]]; do
    attempts=$((attempts + 1))
    [[ $attempts -lt 180 ]] || fail 'Cydia is still preparing the guest; see /var/log/brighton-cydia.log'
    sleep 1
done
kind=$1
shift
dir=$(mktemp -d /var/root/.meow-package.XXXXXXXX)
trap 'cd /; rm -rf "$dir"' EXIT
cd "$dir"

echo meow-upload
files=()
for size in "$@"; do
    file="$dir/${#files[@]}.$kind"
    files+=("$file")
    if [[ ${#files[@]} == $# ]]; then
        cat > "$file"
    else
        # A pipe can return partial blocks. Consume exactly this file before
        # starting the next, with no second copy on the iOS disk.
        blocks=$((size / 65536))
        tail=$((size % 65536))
        {
            if (( blocks )); then dd iflag=fullblock bs=65536 count="$blocks"; fi
            if (( tail )); then dd iflag=fullblock bs="$tail" count=1; fi
        } > "$file" 2>copy.log
    fi
    fields=($(ls -ln "$file"))
    [[ ${fields[4]:-0} == "$size" ]] || fail 'Incomplete package upload'
done
if [[ $kind == ipa ]]; then
    echo meow-install
    /usr/libexec/brighton_ctl install-ipa "${files[0]}"
    exit
fi

echo meow-check
test -x /usr/bin/dpkg || fail 'This disk has no dpkg. Prepare it with Cydia.'
# --no-act -i checks the archives and conflicts, but stops before dpkg
# checks Depends. Simulate configuration against a private status database
# with the selected versions unpacked. dpkg handles alternatives, Provides,
# version comparisons and dependency cycles. Never run scripts in this pass.
dpkg --no-act -i "${files[@]}" >/dev/null
mkdir -p db/updates db/info db/triggers
cp /var/lib/dpkg/status db/status
names=()
versions=()
for file in "${files[@]}"; do
    name=$(dpkg-deb -f "$file" Package)
    version=$(dpkg-deb -f "$file" Version)
    [[ $name =~ ^[a-zA-Z0-9][a-zA-Z0-9+.-]+$ && -n $version ]] || fail 'Invalid DEB package name or version'
    [[ " ${names[*]} " != *" $name "* ]] || fail "Multiple DEB files for $name"
    names+=("$name")
    versions+=("$version")
    # Replace an older or partially installed version, only in the copy.
    sed -i "/^Package: ${name//./\\.}\$/,/^\$/d" db/status
    printf '\nStatus: install ok unpacked\n' >> db/status
    dpkg-deb -f "$file" >> db/status
    printf '\n' >> db/status
done
dpkg --admindir="$dir/db" --no-act --configure "${names[@]}" >/dev/null

echo meow-install
umask 022
# Maintainer scripts and the icon refresh may run as mobile, which cannot
# traverse /var/root. All paths passed to dpkg are absolute.
cd /
dpkg -i "${files[@]}"
for i in "${!names[@]}"; do
    actual=$(dpkg-query -W -f='${Status} ${Version}' "${names[i]}")
    [[ $actual == "install ok installed ${versions[i]}" ]] || fail "${names[i]}: $actual"
done
/usr/libexec/brighton_ctl refresh
