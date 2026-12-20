#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 4 ] || [ "$#" -gt 5 ]; then
    echo "usage: $0 BINARY cli|gui TAG ARCH [CLI_BINARY]" >&2
    exit 2
fi

bin=$1
kind=$2
tag=$3
arch=$4
side=${5:-}
tool=${APPIMAGETOOL:?set APPIMAGETOOL to an appimagetool AppImage}

case "$kind" in
    cli) name="meow" ;;
    gui) name="meow-gui" ;;
    *)
        echo "package-appimage: kind must be cli or gui" >&2
        exit 2
        ;;
esac

[[ $tag =~ ^v[0-9][0-9A-Za-z._-]*$ && $arch =~ ^(x86_64|aarch64)$ ]] || exit 2
mkdir -p dist
stage=$(mktemp -d dist/appimage.XXXXXXXX)
trap 'rm -r -- "$stage"' EXIT
appdir="$stage/$name.AppDir"
out="dist/$name-$tag-linux-$arch.AppImage"
mkdir -p "$appdir/usr/bin" "$appdir/usr/share/icons/hicolor/256x256/apps"

cp "$bin" "$appdir/usr/bin/$name"
chmod 0755 "$appdir/usr/bin/$name"

if [[ $kind == gui ]]; then
    install -m 755 "${side:?pass the CLI binary for the desktop image}" "$appdir/usr/bin/meow"
fi

cp "gui/packaging/icons/meow-256.png" "$appdir/$name.png"
cp "gui/packaging/icons/meow-256.png" "$appdir/usr/share/icons/hicolor/256x256/apps/$name.png"

cat > "$appdir/AppRun" <<EOF
#!/bin/sh
HERE=\$(dirname "\$(readlink -f "\$0")")
export MEOW_SELF="\$HERE/usr/bin/meow"
exec "\$HERE/usr/bin/$name" "\$@"
EOF
chmod 0755 "$appdir/AppRun"

if [ "$kind" = cli ]; then
    terminal=true
    comment="parallel incremental build tool for legacy iOS projects"
else
    terminal=false
    comment="graphical shell for the parallel incremental iOS build tool"
fi

cat > "$appdir/$name.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=$name
GenericName=Build tool for legacy iOS projects
Comment=$comment
Exec=$name %f
Icon=$name
Terminal=$terminal
Categories=Development;IDE;
Keywords=ios;build;meow;
StartupWMClass=meow
EOF

runtime=()
if [[ -n ${APPIMAGE_RUNTIME:-} ]]; then
    runtime=(--runtime-file "$APPIMAGE_RUNTIME")
fi
ARCH="$arch" APPIMAGE_EXTRACT_AND_RUN=1 "$tool" --no-appstream "${runtime[@]}" "$appdir" "$stage/out.AppImage"
mv "$stage/out.AppImage" "$out"
echo "$out"
