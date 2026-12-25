#!/bin/bash

# Compile the translations (share/shutter/resources/po/*/*.po) to
# share/locale/<locale>/LC_MESSAGES/*.mo
#
# Uses msgfmt (gettext) if available, python3-babel otherwise.

set -e

SCRIPTPATH="$( cd "$(dirname "$0")" >/dev/null 2>&1 ; pwd -P )"

POPATH="$SCRIPTPATH/share/shutter/resources/po"
MOPATH="$SCRIPTPATH/share/locale"

if command -v msgfmt >/dev/null 2>&1
then
	compile() { msgfmt -o "$2" "$1"; }
elif python3 -c "import babel" >/dev/null 2>&1
then
	compile() {
		python3 -c '
import sys
from babel.messages.pofile import read_po
from babel.messages.mofile import write_mo
with open(sys.argv[1], "rb") as po:
    catalog = read_po(po)
with open(sys.argv[2], "wb") as mo:
    write_mo(mo, catalog)
' "$1" "$2" >/dev/null
	}
else
	echo "ERROR: neither msgfmt (gettext) nor python3-babel found, can't compile translations" >&2
	exit 1
fi

for POFOLDER in "$POPATH"/*
do
	for POFILE in "$POFOLDER"/*.po
	do
		[ -f "$POFILE" ] || continue
		LOCALE=$(basename "$POFILE" .po)
		MOFILE=$(basename "$POFOLDER").mo
		mkdir -p "$MOPATH/$LOCALE/LC_MESSAGES"
		# a broken catalog must not prevent the other translations from being built
		if ! compile "$POFILE" "$MOPATH/$LOCALE/LC_MESSAGES/$MOFILE"
		then
			echo "WARNING: could not compile $POFILE, skipping" >&2
			rm -f "$MOPATH/$LOCALE/LC_MESSAGES/$MOFILE"
		fi
	done
done
