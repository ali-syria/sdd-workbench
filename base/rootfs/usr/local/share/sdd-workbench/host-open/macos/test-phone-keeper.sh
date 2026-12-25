#!/bin/bash
#
# test-phone-keeper.sh — tests for phone-keeper.sh: the phone's lease and states, the build's
# request, result and sandbox. On a Mac (it uses the real sandbox-exec), with adb, launchctl, the
# emulator and the build itself replaced by stand-ins, in a scratch HOME. Nothing of yours is started.

set -uo pipefail
SRC=$(cd "$(dirname "$0")" && pwd)/phone-keeper.sh
WORK=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/phone-keeper-test.XXXXXX")" && pwd -P)
[[ $WORK == */phone-keeper-test.* ]] || { echo "no scratch folder"; exit 2; }
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home" PHONE_POLL_SECONDS=0.1
D="$HOME/keeper"
R="$WORK/run"
mkdir -p "$D" "$R" "$HOME/.android/avd" "$HOME/.ssh" "$WORK/sdk/platform-tools" "$WORK/sdk/emulator/resources" \
    "$WORK/sdk/platforms" "$WORK/java/bin" "$WORK/node/bin"
echo secret >"$HOME/.ssh/id_test"
echo secret >"$HOME/other-project"
touch "$HOME/.android/avd/sdd.ini"
echo original >"$WORK/sdk/emulator/resources/Toren1BD.posters"

# The stand-ins keep their state in $R: `phone` and `build` exist while that job runs, `device`
# while adb lists the emulator, `booted` once it has booted.
cat >"$WORK/launchctl" <<END_LAUNCHCTL
#!/bin/bash
job=\${!#}; job=\${job##*.}
case \$1 in
    print) [ -f "$R/\$job" ] && printf '\tstate = running\n' || exit 113 ;;
    kickstart) echo "kickstart \$job" >>"$R/calls"; [ ! -f "$R/refuse" ] || exit 1; touch "$R/\$job" ;;
    kill) echo "kill \$job" >>"$R/calls"; rm -f "$R/\$job" "$R/device" "$R/booted" ;;
esac
END_LAUNCHCTL
cat >"$WORK/sdk/platform-tools/adb" <<END_ADB
#!/bin/bash
case "\$*" in
    devices) echo 'List of devices attached'; [ -f "$R/device" ] && printf 'emulator-5554\tdevice\n' ;;
    *getprop*) [ -f "$R/booted" ] && echo 1 ;;
    *'emu virtualscene-image wall '*) echo "\${*##* wall }" >>"$R/pictures"; [ -f "$R/deaf" ] || echo OK ;;
    *'shell reboot -p') echo 'power off' >>"$R/calls"; [ -f "$R/slow" ] || rm -f "$R/phone" "$R/device" "$R/booted" ;;
    *'emu kill') echo 'emu kill' >>"$R/calls"; rm -f "$R/phone" "$R/device" "$R/booted" ;;
esac
exit 0
END_ADB
cat >"$WORK/sysctl" <<END_SYSCTL
#!/bin/bash
[ "\$2" = hw.memsize ] && echo 17179869184 || cat "$R/level"
END_SYSCTL
for f in "$WORK/sdk/emulator/emulator" "$WORK/java/bin/java" "$WORK/node/bin/node"; do
    printf '#!/bin/bash\nexit 0\n' >"$f"
    chmod +x "$f"
done
chmod +x "$WORK/launchctl" "$WORK/sysctl" "$WORK/sdk/platform-tools/adb"
sed -E -e "s#/bin/launchctl (print|kickstart|kill)#$WORK/launchctl \1#" -e "s#/usr/sbin/sysctl#$WORK/sysctl#" "$SRC" >"$D/phone-keeper.sh"
grep -vE '^[[:space:]]*#|literal' "$D/phone-keeper.sh" | grep -q ' /bin/launchctl' && { echo "launchctl is not replaced"; exit 2; }
printf 'LABEL=t.host-open\nSDK=%s\nJAVA=%s\nNODE_BIN=%s\nAVD=sdd\n' "$WORK/sdk" "$WORK/java" "$WORK/node/bin" >"$D/phone.conf"
git init -q -b main "$HOME/shop"
mkdir -p "$HOME/shop/src/mobile"
echo app >"$HOME/shop/src/mobile/app.txt"
git -C "$HOME/shop" add -A
git -C "$HOME/shop" -c user.name=t -c user.email=t@t commit -qm one
COMMIT=$(git -C "$HOME/shop" rev-parse HEAD)
printf 'shop\t%s\ngym\t%s\n' "$HOME/shop" "$HOME/shop" >"$D/projects"

pass=0
fail=0
keeper() { /bin/bash "$D/phone-keeper.sh" "$@"; }
check() { # check <label> <wanted pattern> <got>
    # shellcheck disable=SC2053  # the wanted side is a pattern
    if [[ $3 == $2 ]]; then
        pass=$((pass + 1))
        printf '  ok    %s\n' "$1"
    else
        fail=$((fail + 1))
        printf '  FAIL  %s\n        wanted %s, got: %s\n' "$1" "$2" "$3"
    fi
}
fresh() {
    rm -rf "${WORK:?}/run" "${D:?}/phone"
    mkdir "$R"
    echo 50 >"$R/level"
}

echo "== the phone"
fresh
check "a project that is not listed" 'unknown *' "$(keeper start nobody)"
git -C "$HOME/shop" remote add origin git@github.com:someone/corner-shop.git
check "one listed before it had a repository, asked for by its repository's name" 'off' "$(keeper status corner-shop)"
check "and not by a part of it" 'unknown *' "$(keeper status shop.git)"
printf '[include]\n\tpath = %s\n' "$WORK/planted" >"$HOME/shop/.git/config.new"
printf '[remote "origin"]\n\turl = git@github.com:someone/planted.git\n' >"$WORK/planted"
cp "$HOME/shop/.git/config" "$WORK/config"
cp "$HOME/shop/.git/config.new" "$HOME/shop/.git/config"
check "a file its git config includes is not read" 'unknown *' "$(keeper status planted)"
cp "$WORK/config" "$HOME/shop/.git/config"
git -C "$HOME/shop" remote remove origin
check "off" 'off' "$(keeper status shop)"
check "start starts the job" 'starting owner=keeper' "$(keeper start shop)"
check "one start" 'kickstart phone' "$(cat "$R/calls")"
check "asked again, it starts nothing" 'starting owner=keeper' "$(keeper start shop | cut -d' ' -f1,2)"
check "still one start" 'kickstart phone' "$(cat "$R/calls")"
touch "$R/device" "$R/booted"
check "ready once it booted" 'ready serial=emulator-5554 owner=keeper' "$(keeper start shop)"
check "another project waits" 'busy holder=shop' "$(keeper start gym)"
check "and cannot stop it" 'busy holder=shop' "$(keeper stop gym)"
echo 1 >"$D/phone/lease-at"
check "a lease that ran out frees it" 'ready *' "$(keeper start gym)"
check "stop stops it" 'stopped' "$(keeper stop gym)"
check "off again" 'off' "$(keeper status shop)"
check "by switching Android off" 'power off' "$(tail -1 "$R/calls")"
keeper start shop >/dev/null
touch "$R/device" "$R/booted" "$R/slow"
keeper stop shop >/dev/null
check "a start while it switches off waits" 'starting owner=keeper why=it is still switching off' "$(keeper start gym)"
check "and does not end it" 'power off' "$(tail -1 "$R/calls")"
rm -f "$R/phone" "$R/device" "$R/booted" "$R/slow"
check "then it starts" 'starting owner=keeper' "$(keeper start gym)"

fresh
touch "$R/device" "$R/booted"
check "one a person started is used" 'ready serial=emulator-5554 owner=person' "$(keeper start shop)"
check "and never stopped" 'left *' "$(keeper stop shop)"
check "it is still up" 'ready *' "$(keeper status shop)"

fresh
echo 5 >"$R/level"
check "too little memory" 'low-memory free=819 needs=2048' "$(keeper start shop)"
[ ! -e "$R/calls" ]
check "nothing started" 0 $?
echo 50 >"$R/level"
keeper start shop >/dev/null
echo 1 >"$D/phone/started-at"
check "one that never boots is started again" 'starting owner=keeper why=*' "$(keeper start shop)"
check "its job was ended, then started" 'kickstart phone,kill phone,kickstart phone' "$(paste -sd , "$R/calls")"
fresh
mkdir -p "$D/phone"
echo 3 >"$D/phone/failures"
date +%s >"$D/phone/started-at"
check "three deaths in a row are said" 'failed why=*' "$(keeper start shop)"
fresh
touch "$R/refuse"
check "a job that will not start is said" 'error why=*' "$(keeper start shop)"
fresh
mkdir -p "$D/phone/lock"
touch -t 202001010000 "$D/phone/lock"
check "a stale lock is taken over" 'starting *' "$(keeper start shop)"
mv "$HOME/.android/avd/sdd.ini" "$HOME/avd-aside"
check "no virtual phone" 'missing why=*' "$(keeper start shop)"
mv "$HOME/avd-aside" "$HOME/.android/avd/sdd.ini"

echo "== the camera"
fresh
printf '\x89PNG\r\n\x1a\nrest' >"$WORK/p.png"
echo text >"$WORK/t.png"
check "a PNG hangs on the wall" 'ok' "$(keeper scene "$WORK/p.png")"
cmp -s "$WORK/p.png" "$D/phone/scene/scene.png"
check "it is the one sent" 0 $?
check "anything else is refused" 'refused *' "$(keeper scene "$WORK/t.png")"
check "an emulator that is off is told nothing" no "$([ -f "$R/pictures" ] && echo yes || echo no)"
touch "$R/device" "$R/booted"
check "a running one is" ok "$(keeper scene "$WORK/p.png")"
sleep 1
keeper scene "$WORK/p.png" >/dev/null
check "each time under a new name, which is all it notices" 2 "$(sort -u "$R/pictures" | grep -c "$D/phone/scene/live-.*png")"
check "and only the last is kept" 1 "$(find "$D/phone/scene" -name 'live-*.png' | grep -c .)"
touch "$R/deaf"
check "a picture it did not take is said" 'error why=*picture*' "$(keeper scene "$WORK/p.png")"
rm -f "$R/device" "$R/booted" "$R/deaf"
keeper run-emulator
check "the poster layout is ours" 'poster wall' "$(head -1 "$WORK/sdk/emulator/resources/Toren1BD.posters")"
check "the original is kept" 'original' "$(cat "$WORK/sdk/emulator/resources/Toren1BD.posters.before-sdd")"

echo "== an emulator nobody holds"
printf '#!/bin/bash\nexec sleep 30\n' >"$WORK/sdk/emulator/emulator"
fresh
keeper start shop >/dev/null
( sleep 1; echo 1 >"$D/phone/lease-at" ) &
SECONDS=0
PHONE_POLL_SECONDS=1 keeper run-emulator
[ "$SECONDS" -lt 15 ]
check "it is stopped once its lease ran out" 0 $?
check "and that is not a death" 0 "$(cat "$D/phone/failures")"
printf '#!/bin/bash\nexit 0\n' >"$WORK/sdk/emulator/emulator"

echo "== the build"
fresh
check "none yet" 'none' "$(keeper build-status shop)"
check "a commit is 40 hex digits" 'refused why=not a commit' "$(keeper build shop 'main;id' src/mobile)"
for bad in '' ../x /etc 'a b' 'a/../../x' '-x'; do
    check "a directory stays in the project: '$bad'" 'refused why=not a directory*' "$(keeper build shop "$COMMIT" "$bad")"
done
keeper start shop >/dev/null
touch "$R/device" "$R/booted"
check "it stops its own emulator first" "building commit=$COMMIT" "$(keeper build shop "$COMMIT" src/mobile)"
[ -f "$R/phone" ]
check "the emulator is down" 1 $?
check "the emulator waits for the build" 'building *' "$(keeper start shop)"
check "a second build waits" 'building project=shop' "$(keeper build gym "$COMMIT" src/mobile)"
rm -f "$R/build"
touch -t 202001010000 "$D/phone/build-shop.state"
check "a killed build is the machine's fault" 'failed * kind=machine *' "$(keeper build-status shop)"
fresh
echo 10 >"$R/level"
check "a build waits for memory" 'low-memory *' "$(keeper build shop "$COMMIT" src/mobile)"

# The real job, with the npm and Gradle part replaced: what the sandbox lets it reach is the test.
inner() { # inner <file>: the body that stands in for the build
    awk -v body="$1" '
        /^write_inner\(\)/ { print; print "    cat \"" body "\" >\"$1\""; print "}"; skip = 1; next }
        skip && /^}/ { skip = 0; next }
        !skip' "$D/phone-keeper.sh" >"$D/keeper-inner.sh"
}
run_job() {
    fresh
    keeper build shop "$COMMIT" src/mobile >/dev/null
    rm -f "$R/build"
    PHONE_KEEPER_DIR="$D" /bin/bash "$D/keeper-inner.sh" run-build
    keeper build-status shop
}
cat >"$WORK/good" <<'END_GOOD'
git clone --quiet --no-checkout "file://$1" "$4/checkout" || exit 91
cd "$4/checkout" && git checkout --quiet "$2" && cd "$3" && cp app.txt "$4/app.apk" || exit 1
env | cut -d= -f1 | sort >"$4/env"
END_GOOD
inner "$WORK/good"
export FAKE_TOKEN=x SSH_AUTH_SOCK=/x
check "a build is delivered" "done commit=$COMMIT size=4 sha256=*" "$(run_job)"
check "and served from the helper's folder" 'app' "$(cat "$(keeper apk-path shop)")"
[ -s "$D/phone/work-shop/env" ]
check "its environment was read" 0 $?
check "it got no agent, token or key" '' "$(grep -E 'SSH|TOKEN|KEY|SECRET|AWS|CLAUDE' "$D/phone/work-shop/env")"
try() { # try <label> <command>: what the sandbox must refuse
    printf '%s\n' "if { $2; } 2>/dev/null; then echo reached; else echo kept out; fi; exit 1" >"$WORK/bad"
    inner "$WORK/bad"
    check "$1" 'failed * why=kept out' "$(run_job)"
}
try "cannot read an ssh key" "cat '$HOME/.ssh/id_test'"
try "cannot read another project" "cat '$HOME/other-project'"
try "cannot write in the project" "touch '$HOME/shop/src/mobile/x'"
try "cannot write the project's git" "touch '$HOME/shop/.git/hooks/x'"
try "cannot write the helper" "echo x >>'$D/phone-keeper.sh'"
try "cannot write a login item" "mkdir -p '$HOME/Library/LaunchAgents'"
try "cannot replace the emulator" "echo x >>'$WORK/sdk/emulator/emulator'"
try "cannot run open" "/usr/bin/open -h; [ \$? != 126 ]"
try "cannot ask the Keychain" "/usr/bin/security list-keychains"
printf 'echo "src/a.ts: error TS1005"; exit 1\n' >"$WORK/bad"
inner "$WORK/bad"
check "the app's own failure is the code's" "failed commit=$COMMIT kind=code why=src/a.ts: error TS1005" "$(run_job)"
printf 'echo "* What went wrong:"; echo "Execution failed for app:compile."; echo "> cannot find symbol"; echo; echo "6 actionable tasks: 6 executed"; exit 1\n' >"$WORK/bad"
inner "$WORK/bad"
check "Gradle's own reason is said" "failed commit=$COMMIT kind=code why=Execution failed for app:compile. > cannot find symbol*" "$(run_job)"
printf '#!/bin/bash\necho "java $*"\n' >"$WORK/java/bin/java"
printf '"$JAVA_HOME/bin/java" -jar x 2>&1; exit 1\n' >"$WORK/bad"
inner "$WORK/bad"
check "Java is told the build's own folders, and says nothing of it" \
    "failed commit=$COMMIT kind=code why=java -Djava.io.tmpdir=$D/phone/work-shop/tmp -Duser.home=$D/phone/work-shop/home -jar x" "$(run_job)"
printf 'echo x >>"$JAVA_HOME/bin/java" 2>/dev/null; [ $? = 0 ] || { echo kept out; exit 1; }\n' >"$WORK/bad"
inner "$WORK/bad"
check "a build cannot change the Java the next one runs" 'failed * why=kept out' "$(run_job)"
printf 'echo "No space left on device"; exit 1\n' >"$WORK/bad"
inner "$WORK/bad"
check "a full disk is the machine's" "failed commit=$COMMIT kind=machine *" "$(run_job)"
printf 'ln -s /etc/hosts "$4/app.apk"\n' >"$WORK/bad"
inner "$WORK/bad"
check "an app that is a link is not taken" 'failed *' "$(run_job)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
