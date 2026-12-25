#!/bin/bash
#
# phone-keeper.sh — the Mac's Android emulator and the Mac's app build, for the dev containers.
#
# A container drives the emulator through the Mac's adb server, but it cannot start one, and it
# holds no Android SDK to build an app with. host-opener.sh (the agent the container asks) runs under
# a 10-second CPU limit, so it only writes a request and starts one of two launchd jobs, which run
# this file:
#
#   phone-keeper.sh run-emulator    the job <label>.phone: the emulator itself, for as long as it is up
#   phone-keeper.sh run-build       the job <label>.build: one app build, then it ends
#
# and it asks this file, inside the request, for what is quick:
#
#   phone-keeper.sh start <project>       take the phone for <project> and start it when it is down
#   phone-keeper.sh stop <project>        let go of it; the emulator stops if this keeper started it
#   phone-keeper.sh status <project>
#   phone-keeper.sh scene <file.png>      the picture the emulator's camera looks at
#   phone-keeper.sh build <project> <commit> <directory>
#   phone-keeper.sh build-status <project>
#
# Each prints one line, `<state> [key=value …] [why=<words to the end of the line>]`.
#
# What it takes from the container is a project's NAME (listed on this Mac at install time, with its
# path), a commit (40 hex digits) and a directory inside that commit. Never a command, a flag or a
# path on this Mac.
#
# The build is the one thing here that runs the project's own code (npm's install scripts, Gradle's
# plugins) on the Mac. It runs under sandbox-exec: it can write only its own work folder and the
# SDK's build parts, and can read nothing of the home folder but that, the project's repository and
# Node. It gets a clean environment: no token, no ssh agent, a HOME of its own.
#
# Tests: macos/test-phone-keeper.sh

set -uo pipefail
PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
# install.sh --add-project reads it: an installed copy with a lower number is replaced, any other is kept.
# shellcheck disable=SC2034
KEEPER_VERSION=2

HERE=${PHONE_KEEPER_DIR:-$(cd "$(dirname "$0")" && pwd -P)}
STATE="$HERE/phone"
CONF="$HERE/phone.conf"         # written by install.sh: SDK, JAVA, NODE_BIN, AVD, LABEL
PROJECTS="$HERE/projects"       # written by install.sh: <name><tab><path>
LEASE_SECONDS=${PHONE_LEASE_SECONDS:-7200}
MIN_FREE_EMULATOR=${PHONE_MIN_FREE_MB:-2048}
MIN_FREE_BUILD=${PHONE_BUILD_MIN_FREE_MB:-3072}
BUILD_SECONDS=${PHONE_BUILD_SECONDS:-7200}
BOOT_SECONDS=${PHONE_BOOT_SECONDS:-420}

mkdir -p "$STATE"

# adb waits for ever on a device that went away in the middle of a call.
adb_quick() { /usr/bin/perl -e 'alarm shift; exec @ARGV' 4 "$ADB" "$@"; }

say() { printf '%s\n' "$*"; }

conf() { # conf <key>: one value of phone.conf, which is read, never sourced
    [ -f "$CONF" ] || return 0
    sed -n "s/^$1=//p" "$CONF" | head -1
}

SDK=$(conf SDK)
JAVA=$(conf JAVA)
NODE_BIN=$(conf NODE_BIN)
AVD=$(conf AVD)
LABEL=$(conf LABEL)
ADB="$SDK/platform-tools/adb"
EMULATOR="$SDK/emulator/emulator"

project_path() { # project_path <name>
    [ -f "$PROJECTS" ] || return 1
    awk -F '\t' -v n="$1" '$1 == n { print $2; found = 1; exit } END { exit !found }' "$PROJECTS" && return 0
    # A project is often listed before it has a repository on GitHub, under its folder's name, and its
    # container then asks by the repository's. The file is read as text: the container can write it, so
    # nothing it includes is followed.
    local path url
    while IFS=$'\t' read -r _ path; do
        url=$(git config --file "$path/.git/config" --no-includes --get remote.origin.url 2>/dev/null) || continue
        url=$(printf '%s' "$url" | sed -E -e 's#/+$##' -e 's#\.git$##' -e 's#.*[/:]##')
        [ "$url" = "$1" ] && { printf '%s\n' "$path"; return 0; }
    done <"$PROJECTS"
    return 1
}

valid_project() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] && project_path "$1" >/dev/null; }

free_mb() {
    local total level
    total=$(/usr/sbin/sysctl -n hw.memsize 2>/dev/null)
    level=$(/usr/sbin/sysctl -n kern.memorystatus_level 2>/dev/null)
    [[ $total =~ ^[0-9]+$ && $level =~ ^[0-9]+$ ]] || { echo 999999; return; }
    echo $((total * level / 100 / 1048576))
}

now() { date +%s; }

# A number from a file, or 0: state files are ours, but one cut short must not break the arithmetic.
number() { local v; v=$(cat "$1" 2>/dev/null); [[ $v =~ ^[0-9]+$ ]] && echo "$v" || echo 0; }

job_running() { # job_running <label>
    /bin/launchctl print "gui/$(id -u)/$1" 2>/dev/null | grep -q '^[[:space:]]*state = running'
}

# One request at a time changes the lease or the jobs. mkdir is atomic; a lock left by a killed
# process is old, and is taken over.
lock() {
    local i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        mkdir "$STATE/lock" 2>/dev/null && { trap 'rmdir "$STATE/lock" 2>/dev/null' EXIT; return 0; }
        [ $(($(now) - $(stat -f %m "$STATE/lock" 2>/dev/null || now))) -gt 20 ] && rmdir "$STATE/lock" 2>/dev/null
        sleep 0.2
    done
    say "error why=another request is still changing the phone's state"
    exit 0
}

# --- the emulator ---------------------------------------------------------------------------------

emulator_serial() { # the first emulator adb lists as ready
    adb_quick devices 2>/dev/null | awk -F '\t' '$1 ~ /^emulator-[0-9]+$/ && $2 == "device" { print $1; exit }'
}

emulator_listed() { adb_quick devices 2>/dev/null | grep -q '^emulator-'; }

booted() { [ "$(adb_quick -s "$1" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; }

lease_holder() { # who holds the phone now, or nothing once the lease ran out
    local at
    at=$(number "$STATE/lease-at")
    [ $(($(now) - at)) -lt "$LEASE_SECONDS" ] && cat "$STATE/lease" 2>/dev/null
}

take_lease() { printf '%s' "$1" >"$STATE/lease"; now >"$STATE/lease-at"; }

phone_state() { # prints the line for the emulator as it is
    local serial owner=person
    job_running "$LABEL.phone" && owner=keeper
    serial=$(emulator_serial)
    if [ -n "$serial" ] && booted "$serial"; then
        say "ready serial=$serial owner=$owner"
    elif [ $owner = keeper ] || emulator_listed; then
        if [ $owner = keeper ] && [ $(($(now) - $(number "$STATE/started-at"))) -gt "$BOOT_SECONDS" ]; then
            say "stuck owner=keeper"
        else
            say "starting owner=$owner"
        fi
    else
        say "off"
    fi
}

ready_to_run() { # what this Mac lacks to run an emulator, or nothing
    [ -n "$SDK" ] && [ -x "$ADB" ] && [ -x "$EMULATOR" ] || { say "the Android SDK is not where the helper was told; run its install.sh again"; return; }
    [ -n "$AVD" ] || { say "no virtual phone was found when the helper was installed; create one, then run its install.sh again"; return; }
    [ -f "$HOME/.android/avd/$AVD.ini" ] || say "the virtual phone $AVD is gone; create it again, or run the helper's install.sh"
}

start() {
    local project=$1 holder lacks state free
    lacks=$(ready_to_run)
    [ -z "$lacks" ] || { say "missing why=$lacks"; return; }
    lock
    holder=$(lease_holder)
    if [ -n "$holder" ] && [ "$holder" != "$project" ]; then
        say "busy holder=$holder"
        return
    fi
    if job_running "$LABEL.build"; then
        say "building why=the Mac is building an app, and the emulator waits for its memory"
        return
    fi
    if [ -f "$STATE/stopping" ] && job_running "$LABEL.phone"; then
        say "starting owner=keeper why=it is still switching off" # and is started by the next request
        return
    fi
    state=$(phone_state)
    case $state in
        off)
            free=$(free_mb)
            if [ "$free" -lt "$MIN_FREE_EMULATOR" ]; then
                say "low-memory free=$free needs=$MIN_FREE_EMULATOR"
                return
            fi
            # Two quick deaths in a row are not a slow start: say so rather than start it for ever.
            if [ "$(number "$STATE/failures")" -ge 3 ] && [ $(($(now) - $(number "$STATE/started-at"))) -lt 900 ]; then
                say "failed why=the emulator stopped by itself three times: $(tail -1 "$STATE/emulator.log" 2>/dev/null | tr -cd '[:print:]' | cut -c1-200)"
                return
            fi
            start_job "$project" && say "starting owner=keeper"
            ;;
        stuck*)
            stop_emulator
            start_job "$project" && say "starting owner=keeper why=it did not finish booting, so it is started again"
            ;;
        *)
            case $state in ready*) echo 0 >"$STATE/failures" ;; esac
            take_lease "$project"
            say "$state"
            ;;
    esac
}

start_job() { # start_job <project>: the emulator's job, held for the project
    now >"$STATE/started-at"
    take_lease "$1" # before the job, which stops an emulator nobody holds
    /bin/launchctl kickstart "gui/$(id -u)/$LABEL.phone" >/dev/null 2>&1 || {
        rm -f "$STATE/lease" "$STATE/lease-at"
        say "error why=the job $LABEL.phone would not start; run the helper's install.sh again"
        return 1
    }
}

# Android itself is switched off, and the emulator ends with it, in under a minute. Its own `emu kill`
# gives up after 20 seconds and kills it: what was just installed was gone at the next start.
switch_off() {
    local serial
    serial=$(emulator_serial)
    touch "$STATE/stopping"
    [ -n "$serial" ] && adb_quick -s "$serial" shell reboot -p >/dev/null 2>&1
}

stop_emulator() { # only the emulator this keeper started, and now: it never finished booting
    local i serial
    job_running "$LABEL.phone" || return 0
    serial=$(emulator_serial)
    touch "$STATE/stopping"
    [ -n "$serial" ] && adb_quick -s "$serial" emu kill >/dev/null 2>&1
    for i in 1 2 3 4 5 6; do
        job_running "$LABEL.phone" || return 0
        sleep 0.5
    done
    /bin/launchctl kill TERM "gui/$(id -u)/$LABEL.phone" >/dev/null 2>&1
}

stop() {
    local project=$1 holder
    lock
    holder=$(lease_holder)
    if [ -n "$holder" ] && [ "$holder" != "$project" ]; then
        say "busy holder=$holder"
        return
    fi
    rm -f "$STATE/lease" "$STATE/lease-at"
    if job_running "$LABEL.phone"; then
        switch_off # with no lease left, the job itself ends an emulator that does not
        say "stopped"
    else
        say "left why=this helper did not start the emulator"
    fi
}

status() {
    local lacks holder
    lacks=$(ready_to_run)
    [ -z "$lacks" ] || { say "missing why=$lacks"; return; }
    holder=$(lease_holder)
    say "$(phone_state)${holder:+ holder=$holder}"
}

run_emulator() { # the launchd job
    local lacks scene code started child asked=0
    lacks=$(ready_to_run)
    [ -z "$lacks" ] || { echo "phone-keeper: $lacks"; exit 1; }
    emulator_listed && { echo "phone-keeper: an emulator is already running"; exit 0; }
    prepare_scene
    scene="$STATE/scene/scene.png"
    rm -f "$STATE/stopping"
    started=$(now)
    "$ADB" start-server >/dev/null 2>&1
    # No snapshot: one saved as the phone switches off is of a phone that is off, and resuming it never ends.
    "$EMULATOR" -avd "$AVD" -no-snapshot -no-audio -no-window -camera-back virtualscene \
        -virtualscene-poster "wall=$scene" >"$STATE/emulator.log" 2>&1 &
    child=$!
    trap 'kill -TERM "$child" 2>/dev/null' TERM
    # Every `start` renews the lease. A loop that died, or a Mac that slept through its work, renews
    # nothing, and the emulator gives its memory back by itself.
    while kill -0 "$child" 2>/dev/null; do
        sleep "${PHONE_POLL_SECONDS:-10}"
        [ -n "$(lease_holder)" ] && continue
        touch "$STATE/stopping"
        if [ $asked -eq 0 ]; then
            switch_off
        elif [ $asked -ge 9 ]; then
            kill -TERM "$child" 2>/dev/null
        fi
        asked=$((asked + 1))
    done
    wait "$child"
    code=$?
    if [ -f "$STATE/stopping" ]; then
        rm -f "$STATE/stopping"
        echo 0 >"$STATE/failures"
    elif [ $(($(now) - started)) -lt 300 ]; then
        echo $(($(number "$STATE/failures") + 1)) >"$STATE/failures"
    fi
    exit $code
}

# --- the camera -----------------------------------------------------------------------------------

# The emulator's camera looks into a small 3D room. A poster hung in front of it is what a scan
# reads. The layout is one file of the SDK; the original is kept beside it, ending .before-sdd.
prepare_scene() {
    local res="$SDK/emulator/resources"
    mkdir -p "$STATE/scene"
    [ -f "$STATE/scene/scene.png" ] ||
        printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==' |
        base64 --decode >"$STATE/scene/scene.png"
    [ -f "$res/Toren1BD.posters" ] && [ -w "$res" ] || return 0
    [ -f "$res/Toren1BD.posters.before-sdd" ] || cp "$res/Toren1BD.posters" "$res/Toren1BD.posters.before-sdd"
    [ -f "$res/scene.png" ] || cp "$STATE/scene/scene.png" "$res/scene.png"
    printf '%s\n' 'poster wall' 'size 1.000 1.000' 'position 0 0 -1.8' 'rotation 0 0 0' 'default scene.png' >"$res/Toren1BD.posters"
}

scene() { # scene <file>: a PNG the agent received, already capped in size
    local magic serial live
    magic=$(head -c 8 "$1" 2>/dev/null | xxd -p)
    [ "$magic" = 89504e470d0a1a0a ] || { say "refused why=not a PNG"; return; }
    mkdir -p "$STATE/scene"
    cp "$1" "$STATE/scene/scene.next" && mv -f "$STATE/scene/scene.next" "$STATE/scene/scene.png"
    # The emulator reads that file as it starts. A running one is told, with a name it has not seen:
    # it does not read the same name twice.
    serial=$(emulator_serial)
    if [ -n "$serial" ]; then
        rm -f "$STATE"/scene/live-*.png
        live="$STATE/scene/live-$(now)-$$.png"
        cp "$STATE/scene/scene.png" "$live"
        adb_quick -s "$serial" emu virtualscene-image wall "$live" 2>/dev/null | grep -q '^OK' || {
            say "error why=the running emulator did not take the picture"
            return
        }
    fi
    say "ok"
}

# --- the build ------------------------------------------------------------------------------------

build_file() { echo "$STATE/build-$1.$2"; }

build() {
    local project=$1 commit=$2 dir=$3 free lacks
    [[ $commit =~ ^[0-9a-f]{40}$ ]] || { say "refused why=not a commit"; return; }
    [[ $dir =~ ^[A-Za-z0-9_][A-Za-z0-9._/-]{0,199}$ && $dir != *..* && $dir != *//* ]] || { say "refused why=not a directory of the project"; return; }
    lacks=$(ready_to_build)
    [ -z "$lacks" ] || { say "missing why=$lacks"; return; }
    lock
    if job_running "$LABEL.build"; then
        say "building project=$(sed -n 1p "$STATE/build-request" 2>/dev/null)"
        return
    fi
    # The emulator and a Gradle build do not fit this Mac together. One a person started, or
    # another project's run, is not ours to stop.
    if job_running "$LABEL.phone"; then
        local holder
        holder=$(lease_holder)
        [ -z "$holder" ] || [ "$holder" = "$project" ] || { say "busy holder=$holder"; return; }
        stop_emulator
        rm -f "$STATE/lease" "$STATE/lease-at"
    fi
    free=$(free_mb)
    [ "$free" -ge "$MIN_FREE_BUILD" ] || { say "low-memory free=$free needs=$MIN_FREE_BUILD"; return; }
    printf '%s\n%s\n%s\n' "$project" "$commit" "$dir" >"$STATE/build-request"
    rm -f "$(build_file "$project" apk)"
    printf 'building commit=%s\n' "$commit" >"$(build_file "$project" state)"
    /bin/launchctl kickstart "gui/$(id -u)/$LABEL.build" >/dev/null 2>&1 ||
        { say "error why=the job $LABEL.build would not start; run the helper's install.sh again"; return; }
    say "building commit=$commit"
}

ready_to_build() {
    [ -n "$SDK" ] && [ -d "$SDK/platforms" ] || { say "the Android SDK is not where the helper was told; run its install.sh again"; return; }
    [ -n "$JAVA" ] && [ -x "$JAVA/bin/java" ] || { say "no Java 17 was found when the helper was installed"; return; }
    [ -n "$NODE_BIN" ] && [ -x "$NODE_BIN/node" ] || say "no Node 22 or newer was found when the helper was installed"
}

build_status() {
    local project=$1 line file
    file=$(build_file "$project" state)
    [ -f "$file" ] || { say "none"; return; }
    line=$(head -1 "$file")
    # The job wrote no result and is not running: the Mac slept, restarted, or the job was killed.
    if [[ $line == building* ]] && ! job_running "$LABEL.build" && [ $(($(now) - $(stat -f %m "$file"))) -gt 15 ]; then
        line="${line/building/failed} kind=machine why=the build stopped before it finished"
        printf '%s\n' "$line" >"$file"
    fi
    say "$line"
}

private_java() { # a copy of the Mac's Java whose programs keep their files in the build's own folder
    # On a Mac, Java finds its temporary and home folders by itself, never from TMPDIR or HOME, and
    # the sandbox keeps the build out of the real ones. The variables that would tell it
    # (JAVA_TOOL_OPTIONS, JDK_JAVA_OPTIONS) print a line on stderr, which the Android build takes
    # for a failure. So `java` itself says so, silently, however deep in the build it is started.
    local copy="$STATE/java" from
    from="$JAVA $(stat -f %m "$JAVA/bin/java")"
    if [ "$(cat "$copy.from" 2>/dev/null)" != "$from" ] || [ ! -x "$copy/bin/java.real" ]; then
        rm -rf "$copy" "$copy.from"
        cp -cRL "$JAVA" "$copy" 2>/dev/null || { rm -rf "$copy"; cp -RL "$JAVA" "$copy"; } || return 1
        mv "$copy/bin/java" "$copy/bin/java.real" || return 1
        printf '%s\n' '#!/bin/bash' \
            'exec "${0%/*}/java.real" -Djava.io.tmpdir="$TMPDIR" -Duser.home="$HOME" "$@"' >"$copy/bin/java"
        chmod 755 "$copy/bin/java"
        printf '%s' "$from" >"$copy.from"
    fi
    printf '%s' "$copy"
}

failure_of() { # failure_of <log>: Gradle's own reason, else the last thing said
    local said
    said=$(grep -A 3 '^\* What went wrong:' "$1" | sed -n '2,3p' | tr '\n' ' ')
    [ -n "$said" ] || said=$(grep -vE '^[[:space:]]*$' "$1" | tail -1)
    printf '%s' "$said" | tr -cd '[:print:]' | cut -c1-300
}

run_build() { # the launchd job: the request file names what to build
    local project commit dir root work state log code java
    project=$(sed -n 1p "$STATE/build-request")
    commit=$(sed -n 2p "$STATE/build-request")
    dir=$(sed -n 3p "$STATE/build-request")
    valid_project "$project" || exit 1
    root=$(project_path "$project")
    state=$(build_file "$project" state)
    log=$(build_file "$project" log)
    work="$STATE/work-$project"
    case $work in "$STATE"/work-?*) rm -rf "$work/checkout" ;; *) exit 1 ;; esac
    mkdir -p "$work/home" "$work/tmp" "$work/gradle" "$work/npm" "$work/android"
    write_sandbox "$work/build.sb" "$work" "$root"
    java=$(private_java) || {
        printf 'failed commit=%s kind=machine why=the copy of Java could not be made\n' "$commit" >"$state"
        return
    }
    # Kotlin compiles inside Gradle, not in a second daemon as large. These win over the project's
    # own gradle.properties.
    printf '%s\n' "org.gradle.jvmargs=-Xmx3g -XX:MaxMetaspaceSize=1g" \
        'kotlin.compiler.execution.strategy=in-process' 'org.gradle.workers.max=4' >"$work/gradle/gradle.properties"
    # A script of ours, written here each time: the sandboxed build can write its folder.
    write_inner "$STATE/inner-build.sh"
    (
        cd "$work" || exit 97
        exec /usr/bin/env -i PATH="$NODE_BIN:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$work/home" \
            TMPDIR="$work/tmp" LANG=en_US.UTF-8 CI=1 JAVA_HOME="$java" ANDROID_HOME="$SDK" \
            ANDROID_USER_HOME="$work/android" GRADLE_USER_HOME="$work/gradle" npm_config_cache="$work/npm" \
            EXPO_NO_TELEMETRY=1 APP_VARIANT=development GIT_CONFIG_GLOBAL=/dev/null \
            /usr/bin/nice -n 15 /usr/bin/sandbox-exec -f "$work/build.sb" \
            /bin/bash "$STATE/inner-build.sh" "$root" "$commit" "$dir" "$work"
    ) >"$log" 2>&1 &
    local child=$! deadline=$(($(now) + BUILD_SECONDS))
    while kill -0 "$child" 2>/dev/null; do
        sleep "${PHONE_POLL_SECONDS:-2}"
        [ "$(now)" -lt "$deadline" ] || { pkill -TERM -P "$child"; kill -TERM "$child"; echo "phone-keeper: stopped after $BUILD_SECONDS s" >>"$log"; break; }
    done
    wait "$child"
    code=$?
    local apk="$work/app.apk"
    # Not through a link: the sandboxed build wrote this folder.
    if [ $code = 0 ] && [ -f "$apk" ] && [ ! -L "$apk" ]; then
        mv -f "$apk" "$(build_file "$project" apk)"
        printf 'done commit=%s size=%s sha256=%s\n' "$commit" "$(stat -f %z "$(build_file "$project" apk)")" \
            "$(shasum -a 256 "$(build_file "$project" apk)" | cut -d' ' -f1)" >"$state"
    else
        # 90-99: this Mac or the network. Anything else is the project's own code.
        local kind=code
        [ $code -ge 90 ] && [ $code -le 99 ] && kind=machine
        [ $code -ge 128 ] && kind=machine
        grep -qE 'No space left on device|Could not (GET|HEAD) |UnknownHostException|ENOTFOUND|ETIMEDOUT|ECONNRESET|Connection reset|Operation not permitted' "$log" && kind=machine
        printf 'failed commit=%s kind=%s why=%s\n' "$commit" "$kind" \
            "$(failure_of "$log")" >"$state"
    fi
    case $work in "$STATE"/work-?*) rm -rf "$work/checkout" "$work/tmp" ;; esac
}

write_sandbox() { # write_sandbox <file> <work> <project root>
    local home=$HOME node_root=${NODE_BIN%/bin}
    cat >"$1" <<EOF
(version 1)
(allow default)
; Read nothing of the home folder but what the build is made from.
(deny file-read-data (subpath "$home"))
(allow file-read-data
  (literal "$home")
  (subpath "$2")
  (literal "$STATE/inner-build.sh")
  (subpath "$3/.git")
  (subpath "$node_root")
  (subpath "$STATE/java")
  (subpath "$SDK"))
(deny file-read* (subpath "$home/Library/Keychains") (subpath "$home/.ssh"))
; Write only its own folder, and the build parts Gradle adds to the SDK.
(deny file-write*)
(allow file-write*
  (subpath "$2")
  (subpath "/dev")
  (subpath "$SDK/ndk") (subpath "$SDK/cmake") (subpath "$SDK/build-tools")
  (subpath "$SDK/platforms") (subpath "$SDK/.temp") (subpath "$SDK/.downloadIntermediates"))
; Nothing here asks the Keychain, opens an app or drives another one.
(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd.xpc"))
(deny appleevent-send)
(deny process-exec (literal "/usr/bin/open") (literal "/usr/bin/osascript") (literal "/usr/bin/security") (literal "/bin/launchctl"))
EOF
}

write_inner() {
    cat >"$1" <<'EOF'
# Run by phone-keeper.sh under sandbox-exec. $1 project root, $2 commit, $3 directory, $4 work folder.
set -u
root=$1 commit=$2 dir=$3 work=$4
git clone --quiet --no-checkout --no-hardlinks "file://$root" "$work/checkout" || exit 91
cd "$work/checkout" || exit 91
git cat-file -e "$commit^{commit}" 2>/dev/null || git fetch --quiet origin "$commit" || exit 92
git -c advice.detachedHead=false checkout --quiet "$commit" || exit 92
cd "$dir" 2>/dev/null || { echo "the commit has no directory $dir"; exit 1; }
npm ci --no-audit --no-fund || exit 1
npx --no-install expo prebuild --platform android --no-install || exit 1
cd android || exit 1
./gradlew --no-daemon --console=plain -PreactNativeArchitectures=arm64-v8a app:assembleDebug || exit 1
cp app/build/outputs/apk/debug/app-debug.apk "$work/app.apk" || exit 1
EOF
}

# --------------------------------------------------------------------------------------------------

command=${1:-}
case $command in
    run-emulator) run_emulator ;;
    run-build) run_build ;;
    scene) scene "${2:-}" ;;
    start | stop | status | build | build-status | apk-path)
        valid_project "${2:-}" || { say "unknown why=this Mac's helper does not list that project; run its install.sh from the project"; exit 0; }
        case $command in
            start) start "$2" ;;
            stop) stop "$2" ;;
            status) status ;;
            build) build "$2" "${3:-}" "${4:-}" ;;
            build-status) build_status "$2" ;;
            apk-path) build_file "$2" apk ;;
        esac
        ;;
    *)
        echo "phone-keeper: unknown command '$command'" >&2
        exit 2
        ;;
esac
