#!/bin/bash
#
# test-install.sh — tests for install.sh: what it installs, whom it lists, and what --add-project leaves
# alone. On a Mac, in a scratch HOME, with launchctl, lsof and curl replaced by stand-ins. Nothing of
# yours is installed, stopped or listed.

set -uo pipefail
SRC=$(cd "$(dirname "$0")" && pwd)
WORK=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/host-open-install-test.XXXXXX")" && pwd -P)
[[ $WORK == */host-open-install-test.* ]] || { echo "no scratch folder"; exit 2; }
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
unset HOST_OPEN_PORT HOST_OPEN_PORTS HOST_OPEN_LABEL ANDROID_HOME ANDROID_SDK_ROOT
A="$HOME/Library/Application Support/host-open/local.host-open"
PLIST="$HOME/Library/LaunchAgents/local.host-open.plist"
mkdir -p "$HOME" "$WORK/bin" "$WORK/src" "$WORK/jobs"
cp "$SRC/install.sh" "$SRC/host-opener.sh" "$SRC/phone-keeper.sh" "$WORK/src/"

cat >"$WORK/bin/launchctl" <<END
#!/bin/bash
echo "\$*" >>"$WORK/calls"
case \$1 in
    print) [ -f "$WORK/jobs/\${2##*/}" ] ;;
    bootout) rm "$WORK/jobs/\${2##*/}" 2>/dev/null ;;
    bootstrap) f=\${3##*/}; touch "$WORK/jobs/\${f%.plist}" ;;
esac
END
printf '#!/bin/bash\nexit 1\n' >"$WORK/bin/lsof"
printf '#!/bin/bash\nprintf 400\n' >"$WORK/bin/curl"
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"

project() { # project <folder> [<origin>]
    git init -q -b main "$WORK/$1"
    [ -z "${2:-}" ] || git -C "$WORK/$1" remote add origin "$2"
}
project shop git@github.com:someone/corner-shop.git
project gym
project other/gym

pass=0
fail=0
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
setup() { bash "$WORK/src/install.sh" "$@" </dev/null 2>&1; }
names() { cut -f1 "$A/projects" 2>/dev/null | paste -sd ' ' -; }

out=$(setup --add-project "$WORK/shop"); code=$?
check "with no helper and nobody to ask, nothing is installed" '1 *not a terminal*' "$code $out"
check "no helper" 1 "$([ -e "$A" ]; echo $?)"

out=$(HOST_OPEN_PORT=19877 setup --yes --add-project "$WORK/shop"); code=$?
check "with no helper it installs one" '0 *listening on 127.0.0.1:19877*' "$code $out"
check "and lists the project by its repository's name" "corner-shop" "$(names)"

: >"$WORK/calls"
out=$(setup --add-project "$WORK/gym"); code=$?
check "with a helper it adds the project, and asks nothing" '0 *corner-shop gym*' "$code $out"
check "both are listed" "corner-shop gym" "$(names)"
check "and no job is touched" 0 "$(grep -cv '^print' "$WORK/calls")"

before=$(cat "$A/projects")
setup --add-project "$WORK/gym" >/dev/null
check "added again, the list is the same" "$before" "$(cat "$A/projects")"
out=$(setup --add-project "$WORK/other/gym"); code=$?
check "a name another project uses is not taken" "1 *already $WORK/gym*" "$code $out"
check "the list is the same" "$before" "$(cat "$A/projects")"

git -C "$WORK/gym" remote add origin https://github.com/someone/tamreen-app
setup --add-project "$WORK/gym" >/dev/null
check "a project that got its repository keeps one line" "corner-shop tamreen-app" "$(names)"
out=$(setup --add-project "$WORK"); code=$?
check "a folder that is no checkout is refused" '1 *git checkout*' "$code $out"

echo '# newer' >>"$A/phone-keeper.sh"
sed -i '' 's/^KEEPER_VERSION=.*/KEEPER_VERSION=99/' "$A/phone-keeper.sh"
setup --yes --add-project "$WORK/shop" >/dev/null
check "a newer helper is kept" 99 "$(sed -n 's/^KEEPER_VERSION=//p' "$A/phone-keeper.sh")"
sed -i '' '/^KEEPER_VERSION=/d' "$A/phone-keeper.sh"
out=$(setup --yes --add-project "$WORK/shop"); code=$?
check "an older one is replaced" "0 $(shasum -a 256 <"$WORK/src/phone-keeper.sh")" "$code $(shasum -a 256 <"$A/phone-keeper.sh")"
check "on the port it had" 19877 "$(plutil -extract EnvironmentVariables.HOST_OPEN_PORT raw -o - "$PLIST")"
check "with its projects" "tamreen-app corner-shop" "$(names)"

setup --yes --forget corner-shop >/dev/null
check "--forget takes one off" "tamreen-app" "$(names)"
setup --uninstall >/dev/null
check "--uninstall removes it all" 1 "$([ -e "$A" ] || [ -e "$PLIST" ]; echo $?)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
