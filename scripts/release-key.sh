#!/bin/sh
# The key that Nabz releases are signed with. ECDSA P-256; the private half stays in the login keychain, where
# macOS asks before anything may use it.
# Usage: scripts/release-key.sh               make the key, once, and print its public half
#        scripts/release-key.sh public        print the public half again
#        scripts/release-key.sh export FILE   back the private key up, encrypted with a passphrase you type
#        scripts/release-key.sh import FILE   restore that backup, for instance on another Mac
#
# Back it up. Nabz only installs what this key signed: lose it and every copy in use has to be updated by hand.
# The public half goes into native/release.h.
set -eu
command=${1:-new}
case "$command" in
    new | public) [ "$#" -le 1 ] || { echo "Usage: $0 [public | export FILE | import FILE]" >&2; exit 2; } ;;
    export | import) [ "$#" = 2 ] || { echo "Usage: $0 $command FILE" >&2; exit 2; } ;;
    *) echo "Usage: $0 [public | export FILE | import FILE]" >&2; exit 2 ;;
esac
file=${2:-}
if [ -n "$file" ]; then
    case "$file" in /*) ;; *) file="$PWD/$file" ;; esac
fi
repo=$(cd "$(dirname "$0")/.." && pwd -P)
if [ "$command" = export ]; then
    folder=$(cd "$(dirname "$file")" && pwd -P)
    case "$folder/" in "$repo"/*) echo "Not inside the repository: a key must never be committed." >&2; exit 1 ;; esac
fi

. "$repo/scripts/release-tool.sh"
"$tool" "$keychain" "$command" ${file:+"$file"}
