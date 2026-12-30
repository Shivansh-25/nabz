# Sourced by release-key.sh and sign.sh, with repo set: builds native/release_tool.m into a temporary folder and
# removes it on exit. Sets tool, keychain and work.
# For tests only: NABZ_KEY_TEST=1 with NABZ_KEYCHAIN naming a throwaway keychain, and NABZ_TEST_PUBLIC_KEY.
work=$(mktemp -d "${TMPDIR:-/tmp}/nabz-release.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM HUP
tool="$work/release-tool"
if [ "${NABZ_KEY_TEST:-}" = 1 ]; then
    keychain=${NABZ_KEYCHAIN:?a test needs a throwaway keychain}
    set -- -DNABZ_KEY_TEST ${NABZ_TEST_PUBLIC_KEY:+"-DNABZ_RELEASE_KEY=\"$NABZ_TEST_PUBLIC_KEY\""}
else
    keychain="$HOME/Library/Keychains/login.keychain-db"
    set -- "-DNABZ_NONCE=\"$(uuidgen)\""
fi
clang -std=c23 -fobjc-arc -Wall -Wextra "$@" "$repo/native/release_tool.m" -framework Foundation -framework Security -o "$tool"
