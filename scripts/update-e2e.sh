#!/bin/bash
# The updater from end to end, with real bundles, disk images and processes: scripts/update-e2e.sh [name...]
# With no names, everything (some minutes). SAN=1 builds with the address and undefined-behaviour sanitizers.
# Everything is made up: a test app (bundle id local.nabz.updatetest) in a temporary folder, a key made for the
# run, a server on 127.0.0.1. Nothing of Nabz's own is read or written. KEEP=1 leaves the folder to look at.
set -u
cd "$(dirname "$0")/.."

# LANE=2 beside LANE=1: each has an id, so a cache and preferences, of its own, and they can run at once.
id=local.nabz.updatetest${LANE:+.lane$LANE}
name=NabzUpdateTest
cachedir="$HOME/Library/Caches/$id"
prefs="$HOME/Library/Preferences/$id.plist"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
old=0.2.0 new=0.3.0
staging=".$name.app.update-$(id -u)"
work=$(mktemp -d "${TMPDIR:-/tmp}/nabz-e2e.XXXXXX") && work=$(cd "$work" && pwd -P) || exit 1
ours="^$work/[^ ]*/Contents/MacOS/$name"
server=
failed=0

mounted_at() { mount | grep -qF " on $1 ("; }
stop_apps() {
    pkill -9 -f "$ours" 2>/dev/null
    for _ in $(seq 50); do pgrep -f "$ours" >/dev/null || break; sleep 0.1; done
    local m
    for m in "$cachedir/mnt" "$work"/*/vol "$work"/*/ro; do
        mounted_at "$m" && hdiutil detach -quiet -force "$m"
    done
}
cleanup() {
    stop_apps
    [ -n "$server" ] && kill "$server" 2>/dev/null
    find "$work" -name "*.app" -type d -prune -exec "$lsregister" -u {} \; 2>/dev/null
    rm -rf "$cachedir"
    defaults delete "$id" >/dev/null 2>&1
    rm -f "$prefs"
    chmod -R u+w "$work" 2>/dev/null
    if [ -n "${KEEP:-}" ]; then echo "left in $work"; else rm -rf "$work"; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---- build -----------------------------------------------------------------------------------------
flags=(-std=c23 -fobjc-arc -Wall -Wextra -DNABZ_UPDATE_TEST)
if [ -n "${SAN:-}" ]; then
    flags+=(-g -fsanitize=address,undefined -fno-sanitize-recover=all "-DSAN_LOG=\"$work/san\"")
fi
clang "${flags[@]}" native/update_e2e_app.m native/update.m native/prefs.m \
    -framework AppKit -framework Security -framework ServiceManagement -o "$work/bin" || exit 1
# A key of this run's own, made and used by openssl: the app's verification is checked against another signer.
for k in key other; do openssl ecparam -name prime256v1 -genkey -noout -out "$work/$k.pem" || exit 1; done
public=$(openssl ec -in "$work/key.pem" -pubout -outform DER 2>/dev/null | tail -c 65 | base64)

make_app() { # where version behaviour [bundle id]
    mkdir -p "$1/Contents/MacOS"
    cp "$work/bin" "$1/Contents/MacOS/$name"
    cat > "$1/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>${4:-$id}</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$2</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NabzBehaviour</key><string>$3</string>
</dict></plist>
PLIST
    codesign --force -s - --identifier "${4:-$id}" "$1" 2>/dev/null || { echo "codesign failed"; exit 1; }
}
image() { # source folder, out
    hdiutil create -quiet -fs HFS+ -format UDZO -srcfolder "$1" -volname test "$2" || { echo "hdiutil failed"; exit 1; }
}
good_image() { # version behaviour -> path in $dmg
    dmg="$work/img/$1-$2.dmg"
    [ -f "$dmg" ] && return
    mkdir -p "$work/img/$1-$2"
    make_app "$work/img/$1-$2/$name.app" "$1" "$2"
    image "$work/img/$1-$2" "$dmg"
}

# ---- the made-up GitHub ------------------------------------------------------------------------------
mkdir -p "$work/www" "$work/img"
python3 -I -u - "$work" >"$work/server.out" 2>"$work/server.log" <<'SERVER' &
import functools, http.server, os, sys, time
work = sys.argv[1]
class Handler(http.server.SimpleHTTPRequestHandler):
    def copyfile(self, source, out):
        if not (self.path.endswith(".dmg") and os.path.exists(work + "/slow")):
            return super().copyfile(source, out)
        while part := source.read(1024):  # a slow line, for the tests that interrupt a download
            out.write(part)
            out.flush()
            time.sleep(0.2)
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Handler, directory=work + "/www"))
print(f"on port {server.server_address[1]} now")
server.serve_forever()
SERVER
server=$!
disown
for _ in $(seq 50); do port=$(sed -n 's/.* port \([0-9]*\) .*/\1/p' "$work/server.out"); [ -n "$port" ] && break; sleep 0.1; done
[ -n "$port" ] || { echo "the test server did not start"; exit 1; }

publish() { # image, version listed, version signed, key
    local to="$work/www/files/v$2" file="$name-$2.dmg"
    rm -rf "$work/www/files"
    mkdir -p "$to"
    cp "$1" "$to/$file"
    printf 'Nabz update 1\nversion %s\nsize %s\nsha256 %s\n' "$3" "$(stat -f %z "$to/$file")" "$(shasum -a 256 "$to/$file" | cut -c1-64)" > "$to/$file.sig"
    local signature
    signature=$(openssl dgst -sha256 -sign "$work/$4.pem" "$to/$file.sig" | base64)
    printf 'signature %s\n' "$signature" >> "$to/$file.sig"
    printf '[{"tag_name":"v%s","draft":false,"prerelease":true,"assets":[{"name":"%s"},{"name":"%s.sig"}]}]' "$2" "$file" "$file" > "$work/www/releases"
}

# ---- one scenario ----------------------------------------------------------------------------------
setk() { plutil -replace "$1" -string "$2" "$dir/update-test.plist"; }
unsetk() { plutil -remove "$1" "$dir/update-test.plist"; }
configure() { # folder of the app
    plutil -create xml1 "$1/update-test.plist"
    dir=$1
    setk api "http://127.0.0.1:$port/releases"
    setk files "http://127.0.0.1:$port/files/"
    setk key "$public"
    setk appear 6
    setk report 9
    setk exit 10
    touch "$dir/app.log" "$dir/update.log"
}
begin() { # scenario [behaviour of the new version]
    scenario=$1 bad=0
    stop_apps
    rm -rf "$cachedir" "$work/slow"
    defaults delete "$id" >/dev/null 2>&1
    mkdir -p "$work/$1"
    app="$work/$1/$name.app"
    make_app "$app" "$old" normal
    good_image "$new" "${2:-normal}"
    publish "$dmg" "$new" "$new" key
    configure "$work/$1"
    : > "$work/server.log"
}
launch() { open -g -n "$app"; }
order() { printf '%s' "$1" > "$dir/command"; for _ in $(seq 50); do [ -f "$dir/command" ] || return 0; sleep 0.1; done; }

has() { grep -qE -- "$1" "$dir/app.log"; }
noted() { grep -qE -- "$1" "$dir/update.log"; }
count() { grep -cE -- "$1" "$dir/app.log"; }
at() { /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist" 2>/dev/null; }
intact() { codesign --verify --strict --deep "$app" 2>/dev/null; }
processes() { pgrep -f "^$dir/[^ ]*/Contents/MacOS/$name" | wc -l | tr -d ' '; }
clean() { [ ! -e "$cachedir/journal.plist" ] && [ ! -e "$(dirname "$app")/$staging" ] && [ ! -e "$cachedir/update.dmg" ] && [ ! -e "$cachedir/waiting" ] && ! mounted_at "$cachedir/mnt"; }
fetched_image() { grep -q "\.dmg " "$work/server.log"; }

wait_for() { # seconds, expression, what it is
    local until=$(( $(date +%s) + $1 ))
    until eval "$2"; do
        if [ "$(date +%s)" -gt "$until" ]; then miss "waited for: ${3:-$2}"; return 1; fi
        sleep 0.2
    done
}
miss() { echo "  $scenario: $*"; bad=1; }
must() { eval "$1" || miss "not so: ${2:-$1}"; }
end() {
    stop_apps
    ls "$work"/san* >/dev/null 2>&1 && { miss "a sanitizer report"; head -30 "$work"/san*; rm -f "$work"/san*; }
    if [ $bad = 0 ]; then
        echo "PASS $scenario"
    else
        failed=$((failed + 1))
        echo "FAIL $scenario"
        echo "  -- app.log"; tail -25 "$dir/app.log"
        echo "  -- update.log"; tail -15 "$dir/update.log"
    fi
}

# What every ending must look like: a whole, working app of the wanted version, and nothing left over.
settled() { # version
    must "[ \"\$(at)\" = $1 ]" "version $1 at the app's path (found $(at))"
    must intact "the seal of the app at its path"
    wait_for 15 clean "nothing left over"
    wait_for 5 '[ "$(processes)" = 1 ]' "one process"
    wait_for 10 'has "v='"$1"' state"' "version $1 running"
}

# ---- updating --------------------------------------------------------------------------------------
s_normal() { # with the window closed
    begin normal
    setk closed YES
    launch
    wait_for 30 "has 'v=$new happened=1 $old'" "the new one to say what happened"
    must "has 'v=$new started relaunch=2'" "the window stays closed"
    must "has 'v=$old state=4 '" "downloading was shown"
    wait_for 15 "noted confirmed" "the helper to see the report"
    settled $new
    must "noted before-swap && noted after-open" "the helper's steps"
    end
}
s_tell() { # only told, until the person says install
    begin tell
    defaults write "$id" updates -int 1
    launch
    wait_for 20 "has 'state=3 why=0 found=$new'" "found"
    sleep 2
    must "! fetched_image" "nothing downloaded unasked"
    order install
    wait_for 30 "has 'v=$new happened=1'" "installed"
    must "has 'v=$new started relaunch=1'" "the window stays open"
    wait_for 15 "noted confirmed" "confirmed"
    settled $new
    end
}
s_off() {
    begin off
    defaults write "$id" updates -int 0
    launch
    sleep 4
    must "[ ! -s $work/server.log ]" "no request at all"
    must "has 'state=0 why=0 found= mode=0'" "off"
    order check
    wait_for 15 "has 'state=3 why=0 found=$new mode=0'" "Check now works when off"
    settled $old
    end
}
s_quits() { # a person quits the new one before it has reported by itself
    begin quits quits
    launch
    wait_for 40 "noted confirmed" "quitting properly counts as having opened"
    wait_for 15 clean "nothing left over"
    must "[ \"\$(at)\" = $new ]" "stays updated"
    must "! noted before-swap-back" "no roll-back"
    end
}

# ---- a new version that is no good -----------------------------------------------------------------
rolled_back() {
    wait_for 45 "has 'v=$old happened=2 $new'" "rolled back, and said so"
    wait_for 15 "has 'v=$old state=7 why=14'" "the failed version is not taken again"
    sleep 3
    settled $old
    must "[ \"\$(defaults read $id updateFailed)\" = $new ]" "remembered"
    must "[ \$(grep -c before-swap\$ $dir/update.log) = 1 ]" "installed once only"
}
s_crash() {
    begin crash crash
    launch
    rolled_back
    must "has 'v=$old started relaunch=1'" "the old one comes back as it was"
    end
}
s_silent() { # runs, and never gets as far as reporting
    begin silent hang
    setk closed YES
    launch
    rolled_back
    must "has 'v=$old started relaunch=2'" "the old one comes back closed"
    end
}

# ---- the helper killed at each step, then Nabz opened again ----------------------------------------
kill_at() { # stage, behaviour of the new one, version expected at the path at that moment
    begin "kill-$1-$2" "$2"
    setk pause "$1"
    launch
    wait_for 60 "[ -f $dir/paused ]" "the helper to reach $1" || return 1
    # A new one that starts after the kill would watch over itself instead: that is after-swap, tested above.
    [ "$1" = after-open ] && wait_for 20 "[ \$(count 'v=$new started') -ge 1 ]" "the new one to start"
    kill -9 "$(cat "$dir/paused")" 2>/dev/null
    rm -f "$dir/paused"
    unsetk pause
    must "[ \"\$(at)\" = $3 ] && intact" "a whole app of version $3 at the path after the kill (found $(at))"
    return 0
}
reopen() { # as a person or the login item would, after the machine came back
    stop_apps
    echo "--- reopened" >> "$dir/app.log"
    echo "--- reopened" >> "$dir/update.log"
    defaults write "$id" updates -int 1 # or it would at once prepare the same update again
    launch
}
reopened_log() { sed -n '/--- reopened/,$p' "$dir/app.log" | grep -qE -- "$1"; }
s_kill_before_swap() {
    kill_at before-swap normal $old || { end; return; }
    reopen
    wait_for 15 "reopened_log 'v=$old state=3'" "the old one opens and still knows of the new"
    settled $old
    end
}
s_kill_after_swap() {
    kill_at after-swap normal $new || { end; return; }
    reopen
    wait_for 30 "noted confirmed || { noted watching && clean; }" "watched by a new helper"
    must "noted watching" "a new helper watched it"
    must "reopened_log 'v=$new happened=1'" "said so"
    settled $new
    end
}
s_kill_after_swap_crash() {
    kill_at after-swap crash $new || { end; return; }
    reopen
    wait_for 45 "reopened_log 'v=$old happened=2 $new'" "watched and rolled back"
    settled $old
    end
}
s_kill_after_open() {
    kill_at after-open normal $new || { end; return; }
    sleep 6 # the new one is up and reports by itself
    must "[ -e $cachedir/journal.plist ]" "nobody has tidied yet"
    reopen
    settled $new
    must "! noted before-swap-back" "no roll-back"
    end
}
s_kill_confirmed() {
    kill_at confirmed normal $new || { end; return; }
    reopen
    settled $new
    end
}
rolling_back_killed() { # stage, version at the path then
    kill_at "$1" crash "$2" || { end; return; }
    reopen
    wait_for 45 "reopened_log 'v=$old happened=2 $new'" "the old one, saying it was rolled back"
    wait_for 15 "reopened_log 'v=$old state=7 why=14'" "the failed version is remembered"
    settled $old
    end
}
s_kill_before_swap_back() { rolling_back_killed before-swap-back $new; }
s_kill_swap_back_marked() { rolling_back_killed swap-back-marked $new; }
s_kill_after_swap_back() { rolling_back_killed after-swap-back $old; }

# ---- people ----------------------------------------------------------------------------------------
s_reopened() { # opened again while the helper is about to exchange
    begin reopened
    setk pause before-swap
    launch
    wait_for 60 "[ -f $dir/paused ]" "the helper to wait"
    defaults write "$id" updates -int 1
    launch
    wait_for 15 "[ \$(count 'v=$old started') = 2 ]" "a second start"
    sleep 1
    unsetk pause
    rm -f "$dir/paused"
    wait_for 15 clean "the helper to leave it alone"
    settled $old
    must "! noted after-swap" "nothing exchanged under a running app"
    end
}
s_two() { # two copies of the app running
    begin two
    setk quiet NO
    launch
    wait_for 20 "has 'state=5 '" "ready"
    defaults write "$id" updates -int 1
    launch
    wait_for 15 "[ \$(count 'started') = 2 ]" "a second copy"
    sleep 1
    order install # whichever reads it
    wait_for 15 "has 'why=11 '" "busy"
    sleep 2
    must "[ \"\$(at)\" = $old ] && intact && [ \$(processes) = 2 ] && ! noted before-swap" "nothing happened to either"
    stop_apps
    launch
    wait_for 15 "clean" "the next start tidies"
    end
}
s_leftovers() { # what a kill or a logout during a download or an unpacking leaves
    begin leftovers
    defaults write "$id" updates -int 0
    mkdir -p "$cachedir/mnt" "$dir/$staging/next"
    echo half > "$cachedir/update.dmg"
    echo half > "$cachedir/update.sig"
    hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$cachedir/mnt" "$dmg"
    launch
    wait_for 20 "clean && [ ! -e $cachedir/update.sig ] && [ ! -e $cachedir/mnt ]" "all of it removed"
    settled $old
    end
}

s_cancel() { # "cancel" half way through a download, then install after all
    begin cancel
    touch "$work/slow"
    launch
    wait_for 20 "has 'progress'" "a download with a percentage"
    order cancel
    wait_for 10 "has 'state=3 why=0 found=$new'" "found, and no longer downloading"
    wait_for 10 "[ ! -e $cachedir/update.dmg ]" "the half download removed"
    sleep 2
    must "[ \"\$(at)\" = $old ] && ! noted prepared && ! noted before-swap" "nothing went on behind the cancel"
    rm -f "$work/slow"
    order install
    wait_for 30 "has 'v=$new happened=1'" "installed when asked again"
    wait_for 15 "noted confirmed" "confirmed"
    settled $new
    end
}
s_quit_downloading() { # quit half way through a download
    begin quit-downloading
    touch "$work/slow"
    launch
    wait_for 20 "has 'progress'" "a download with a percentage"
    order quit
    wait_for 10 '[ "$(processes)" = 0 ]' "it quits"
    must "[ -e $cachedir/update.dmg ]" "half a download is left"
    rm -f "$work/slow"
    defaults write "$id" updates -int 0
    launch
    wait_for 15 clean "the next start removes it"
    settled $old
    end
}
s_retry() { # after a roll-back the person asks again, and the release has been put right
    begin retry crash
    launch
    wait_for 45 "has 'v=$old state=7 why=14'" "rolled back"
    good_image $new normal
    publish "$dmg" $new $new key
    order install
    wait_for 40 "has 'v=$new happened=1'" "installed on request"
    wait_for 15 "noted confirmed" "confirmed"
    settled $new
    end
}

# ---- what must be refused --------------------------------------------------------------------------
refused() { # why, state (7 failed, 8 cannot)
    wait_for 30 "has 'state=${2:-7} why=$1 '" "state ${2:-7} why $1"
    sleep 1
    settled $old
    must "! noted before-swap" "no helper"
}
s_damaged() { # one byte of the image changed on the way
    begin damaged
    printf '\xff\x00\xff' | dd of="$work/www/files/v$new/$name-$new.dmg" bs=1 seek=4000 conv=notrunc 2>/dev/null
    launch
    refused 6
    end
}
s_truncated() {
    begin truncated
    truncate -s 1000 "$work/www/files/v$new/$name-$new.dmg"
    launch
    refused 5
    end
}
s_garbage() { # signed, and no disk image
    begin garbage
    head -c 100000 /dev/urandom > "$work/noise.bin"
    publish "$work/noise.bin" $new $new key
    launch
    refused 7
    end
}
s_other_key() {
    begin other-key
    publish "$work/img/$new-normal.dmg" $new $new other
    launch
    refused 3
    must "! fetched_image" "the image is not even fetched"
    end
}
s_older() { # a real, signed, older release offered under a new tag
    begin older
    good_image 0.1.0 normal
    publish "$dmg" $new 0.1.0 key
    launch
    refused 4
    must "! fetched_image" "not fetched"
    publish "$dmg" $new $old key
    defaults delete "$id" updateTried
    stop_apps
    launch
    refused 4
    end
}
bad_bundle() { # scenario, then a command that spoils $src/$name.app
    begin "$1"
    src="$work/$1/src"
    mkdir -p "$src"
    make_app "$src/$name.app" $new normal
    eval "$2"
    image "$src" "$work/$1/bad.dmg"
    publish "$work/$1/bad.dmg" $new $new key
    launch
    refused 8
    end
}
s_other_version() { bad_bundle other-version 'make_app "$src/$name.app" 9.9.9 normal'; }
s_other_id() { bad_bundle other-id 'make_app "$src/$name.app" $new normal local.nabz.somethingelse'; }
s_broken_seal() { bad_bundle broken-seal 'echo x >> "$src/$name.app/Contents/MacOS/$name"'; }
s_added_file() { bad_bundle added-file 'echo x > "$src/$name.app/Contents/extra"'; }
s_linked_app() { bad_bundle linked-app 'mv "$src/$name.app" "$src/real.app" && ln -s real.app "$src/$name.app"'; }
s_no_app() { bad_bundle no-app 'mv "$src/$name.app" "$src/Other.app"'; }

# ---- where it cannot replace itself ----------------------------------------------------------------
s_no_permission() {
    begin no-permission
    mkdir -p "$dir/locked"
    mv "$app" "$dir/locked/"
    app="$dir/locked/$name.app"
    top=$dir
    configure "$top/locked"
    setk log "$top/app.log"
    chmod 555 "$top/locked"
    dir=$top
    launch
    wait_for 20 "has 'state=8 why=18 found=$new'" "cannot, for want of permission"
    order install
    sleep 2
    must "[ \"\$(at)\" = $old ] && intact && ! fetched_image && [ ! -e $top/locked/$staging ]" "nothing touched or downloaded"
    chmod 755 "$top/locked"
    end
}
s_read_only() { # opened from the disk image itself
    begin read-only
    setk log "$dir/app.log"
    mkdir -p "$dir/src" "$dir/ro"
    mv "$app" "$dir/src/"
    cp "$dir/update-test.plist" "$dir/src/"
    image "$dir/src" "$dir/ro.dmg"
    hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$dir/ro" "$dir/ro.dmg"
    app="$dir/ro/$name.app"
    launch
    wait_for 20 "has 'state=8 why=17 found=$new'" "cannot, the volume is read-only"
    must "! fetched_image" "nothing downloaded"
    end
}
s_full_disk() { # no room beside the app for the new copy
    begin full-disk
    mkdir -p "$dir/vol"
    hdiutil create -quiet -size 30m -fs APFS -volname full "$dir/disk.dmg"
    hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$dir/vol" "$dir/disk.dmg"
    cp -R "$app" "$dir/vol/"
    app="$dir/vol/$name.app"
    top=$dir
    configure "$top/vol"
    setk log "$top/app.log"
    dd if=/dev/urandom of="$top/vol/fill" bs=64k 2>/dev/null
    dir=$top
    launch
    wait_for 30 "has 'state=7 why=9 '" "no space"
    sleep 1
    must "[ \"\$(at)\" = $old ] && intact" "the old one is whole"
    must "[ ! -e $top/vol/$staging ] && [ ! -e $cachedir/journal.plist ] && [ ! -e $cachedir/update.dmg ]" "nothing left over"
    end
}

# ----------------------------------------------------------------------------------------------------
all="normal tell off quits crash silent
kill_before_swap kill_after_swap kill_after_swap_crash kill_after_open kill_confirmed
kill_before_swap_back kill_swap_back_marked kill_after_swap_back
reopened two leftovers cancel quit_downloading retry
damaged truncated garbage other_key older other_version other_id broken_seal added_file linked_app no_app
no_permission read_only full_disk"
for one in ${@:-$all}; do "s_$one"; done
[ $failed = 0 ] && echo "all passed" || echo "$failed failed"
exit $failed
