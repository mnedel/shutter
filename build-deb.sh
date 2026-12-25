#!/bin/bash

# Build the Debian/Ubuntu package of Shutter.
#
# With the Debian tool chain installed (dpkg-dev, debhelper) the package is
# built the regular way with dpkg-buildpackage. Otherwise the tree is staged
# by hand and packed with dpkg-deb, which only needs dpkg itself.
#
# The package is written to the top level directory of the source tree.

set -euo pipefail

SRCDIR="$( cd "$(dirname "$0")" >/dev/null 2>&1 ; pwd -P )"
cd "$SRCDIR"

PACKAGE=shutter
VERSION=$(sed -n '1s/^[^(]*(\([^)]*\)).*/\1/p' debian/changelog)
DEB="${PACKAGE}_${VERSION}_all.deb"

if [ -z "$VERSION" ]
then
	echo "ERROR: can't read the version from debian/changelog" >&2
	exit 1
fi

if [ "${1:-}" != "--simple" ] && command -v dpkg-buildpackage >/dev/null 2>&1 && command -v dh >/dev/null 2>&1
then
	dpkg-buildpackage -us -uc -b
	mv "../$DEB" .
	echo "Built $SRCDIR/$DEB"
	exit 0
fi

echo "dpkg-buildpackage/debhelper not used, building with dpkg-deb"

BUILD="$SRCDIR/build"
STAGE="$BUILD/$PACKAGE"
rm -rf "$BUILD"
mkdir -p "$STAGE/DEBIAN"

# program, resources and compiled translations
if command -v make >/dev/null 2>&1
then
	make install DESTDIR="$STAGE" prefix=/usr
else
	# same steps as "make install"
	./po2mo.sh
	install -Dm644 README "$STAGE/usr/share/doc/$PACKAGE/README"
	install -Dm755 bin/shutter "$STAGE/usr/bin/shutter"
	cp -r share/ "$STAGE/usr/"
fi

# sources of the translations and a second copy of the licence are not needed
rm -rf "$STAGE/usr/share/shutter/resources/po"
rm -f "$STAGE/usr/share/doc/$PACKAGE/COPYING"

# documentation as required by the Debian policy
DOCDIR="$STAGE/usr/share/doc/$PACKAGE"
install -Dm644 debian/copyright "$DOCDIR/copyright"
gzip -9n -c debian/changelog > "$DOCDIR/changelog.Debian.gz"
gzip -9n -c CHANGES > "$DOCDIR/changelog.gz"
gzip -9n -f "$STAGE/usr/share/man/man1/shutter.1"

# sane permissions regardless of the umask of the build user
find "$STAGE" -type d -exec chmod 755 {} +
find "$STAGE/usr" -type f -perm -u+x -exec chmod 755 {} +
find "$STAGE/usr" -type f ! -perm -u+x -exec chmod 644 {} +

# control file: binary stanza of debian/control with the substvars resolved
INSTALLED_SIZE=$(du -sk --apparent-size "$STAGE/usr" | cut -f1)
{
	echo "Package: $PACKAGE"
	echo "Version: $VERSION"
	echo "Architecture: all"
	sed -n 's/^Maintainer: /Maintainer: /p' debian/control
	echo "Installed-Size: $INSTALLED_SIZE"
	awk '
		/^Package:/ { binary = 1; next }
		!binary { next }
		/^Architecture:/ { next }
		{ print }
	' debian/control \
		| sed -e 's/\${perl:Depends}/perl:any/' -e '/\${misc:Depends},\?$/d'
	sed -n 's/^Section: /Section: /p; s/^Priority: /Priority: /p; s/^Homepage: /Homepage: /p' debian/control
} > "$STAGE/DEBIAN/control"

( cd "$STAGE" && find usr -type f -print0 | LC_ALL=C sort -z | xargs -0 md5sum ) > "$STAGE/DEBIAN/md5sums"
chmod 644 "$STAGE/DEBIAN/control" "$STAGE/DEBIAN/md5sums"

dpkg-deb --root-owner-group --build "$STAGE" "$SRCDIR/$DEB"
echo "Built $SRCDIR/$DEB"
