#!/bin/bash
#
# install.sh — install (or remove) the Mac side of host-open: a launchd agent listening on
# 127.0.0.1:$HOST_OPEN_PORT (default 19876) that opens the localhost pages the devcontainer asks for.
#
# Run it ON THE MAC, not in the container, from the project's checkout on the Mac:
#
#   bash .devcontainer/host-open/macos/install.sh              # install or update
#   bash .devcontainer/host-open/macos/install.sh --uninstall  # remove
#   bash .devcontainer/host-open/macos/install.sh --yes        # install without the confirmation
#   bash …/install.sh --project ~/Projects/Shop                # …and let that project use this Mac's
#                                                              # Android emulator and app builds
#   bash …/install.sh --add-project ~/Projects/Shop            # the same, but an installed helper that
#                                                              # is not older than this one is kept
#
# One agent serves every project's dev container (the script is the same in all of them), so a Mac
# needs this once, not once per project. HOST_OPEN_LABEL and HOST_OPEN_PORT name a second one;
# HOST_OPEN_PORTS (default 20000-29999) is the range of localhost ports it is willing to open.
#
# Trust: this file and host-opener.sh come from a tree the dev container can WRITE, and the agent
# runs as you, from login, for good. So nothing is installed before you have seen what will run:
# the file is copied once to a private temp directory, and its sha256 (plus a diff against the
# installed copy, and the git state of the checkout) is shown and confirmed FROM THAT COPY, which is
# also what gets installed, so it cannot change between your look and the install. What this cannot
# vouch for is this script itself, or anything else in the tree: read `git diff -- .devcontainer/`
# first (README.md, "Trust").
#
# --project (once per project; what is listed stays listed, --forget <name> takes one off) names a
# checkout whose dev container may start this Mac's Android emulator and have its app built here
# (phone-keeper.sh). The build runs that project's own npm and Gradle code on this Mac, in a sandbox.
#
# --add-project is what a project's scaffolder runs: it adds one line to the installed helper's list and
# touches nothing else. With no helper that knows phones, or an older one, it installs like --project.
#
# An installed agent keeps its port and its range of ports unless HOST_OPEN_PORT or HOST_OPEN_PORTS says
# otherwise.
#
# The agent runs a copy of host-opener.sh from ~/Library/Application Support/host-open/<label>/,
# which the container cannot reach. Run this again after host-opener.sh changes. Everything it
# installs is under <label>, so removing one agent never touches another's files.

# What this Mac has to run an emulator and build an Android app with, looked for once, here, where a
# person can see the answer. The SDK is Android Studio's or Homebrew's.
phone_conf() {
    local sdk='' java='' node='' avd='' d
    for d in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$HOME/Library/Android/sdk" /opt/homebrew/share/android-commandlinetools /usr/local/share/android-commandlinetools; do
        [[ -n $d && -x $d/platform-tools/adb && -x $d/emulator/emulator ]] && { sdk=$d; break; }
    done
    for d in "${JAVA_HOME:-}" /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home /usr/local/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home "/Applications/Android Studio.app/Contents/jbr/Contents/Home"; do
        [[ -n $d && -x $d/bin/java ]] && { java=$d; break; }
    done
    for d in "$(dirname "$(command -v node 2>/dev/null || echo /none/node)")" $(ls -d "$HOME"/.nvm/versions/node/*/bin 2>/dev/null | sort -Vr) /opt/homebrew/bin /usr/local/bin; do
        [[ -x $d/node ]] && "$d/node" -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit(a>22||(a===22&&b>=22)?0:1)' 2>/dev/null && { node=$d; break; }
    done
    if [[ -n $sdk ]]; then
        local avds
        avds=$("$sdk/emulator/emulator" -list-avds 2>/dev/null | grep -E '^[A-Za-z0-9._-]+$' || true)
        avd=$(printf '%s\n' "$avds" | grep -x sdd || printf '%s\n' "$avds" | head -1)
    fi
    printf 'LABEL=%s\nSDK=%s\nJAVA=%s\nNODE_BIN=%s\nAVD=%s\n' "$1" "$sdk" "$java" "$node" "$avd"
}

phone_plist() { # phone_plist <label> <script> <command> <log>: a job that runs only when asked
    local e
    e() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
    cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$(e "$1")</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$(e "$2")</string>
        <string>$3</string>
    </array>
    <key>AbandonProcessGroup</key>
    <true/>
    <key>ProcessType</key>
    <string>$([[ $3 == run-build ]] && echo Background || echo Interactive)</string>
    <key>StandardErrorPath</key>
    <string>$(e "$4")</string>
    <key>StandardOutPath</key>
    <string>$(e "$4")</string>
</dict>
</plist>
EOF
}

keeper_version() { # keeper_version <phone-keeper.sh>: its number; 1 for one from before it had any
    local v
    v=$(sed -n 's/^KEEPER_VERSION=\([0-9][0-9]*\)$/\1/p' "$1" 2>/dev/null | head -1)
    printf '%s' "${v:-1}"
}

phone_summary() {
    local names missing='' key
    names=$(cut -f1 "$1/projects" | paste -sd ' ' -)
    [[ -n $names ]] || { echo "host-open: no project uses this Mac's emulator (--project <path> lists one)."; return 0; }
    for key in SDK AVD JAVA NODE_BIN; do
        [[ -n $(sed -n "s/^$key=//p" "$1/phone.conf") ]] || missing="$missing $key"
    done
    if [[ -n $missing ]]; then
        echo "host-open: projects with a phone: $names. NOT READY, not found on this Mac:$missing"
        echo "  (SDK and AVD: the Android emulator and one virtual phone; JAVA: a Java 17; NODE_BIN: Node 22.22 or newer)"
    else
        echo "host-open: projects with a phone: $names (virtual phone $(sed -n 's/^AVD=//p' "$1/phone.conf"))."
    fi
}

main() {
    set -euo pipefail

    [[ $(uname -s) == Darwin ]] || {
        echo "install.sh: run this on the Mac, not in the devcontainer." >&2
        exit 1
    }

    # mode, domain, plist, was_loaded, stopped, replaced and tmp are global on purpose: the EXIT trap
    # (cleanup) reads them after main has returned, when locals are gone.
    mode=install
    local assume_yes=0 add_only=0 arg
    local -a add_projects=() forget=()
    while (($#)); do
        arg=$1
        shift
        case $arg in
            --project | --add-project | --forget)
                [[ $# -gt 0 ]] || { echo "install.sh: $arg needs a value." >&2; exit 2; }
                if [[ $arg == --forget ]]; then forget+=("$1"); else add_projects+=("$1"); fi
                [[ $arg == --add-project ]] && add_only=1
                shift
                ;;
            --uninstall) mode=uninstall ;;
            --yes | -y) assume_yes=1 ;;
            *)
                echo "install.sh: unknown argument '$arg' (use --project <path>, --add-project <path>, --forget <name>, --yes or --uninstall)." >&2
                exit 2
                ;;
        esac
    done

    local label=${HOST_OPEN_LABEL:-local.host-open}
    [[ $label =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && $label != *..* ]] || {
        echo "install.sh: HOST_OPEN_LABEL must start with a letter or digit and hold only letters, digits, '.', '_' and '-', got '$label'." >&2
        exit 1
    }
    plist="$HOME/Library/LaunchAgents/$label.plist"
    installed() { plutil -extract "EnvironmentVariables.$1" raw -o - "$plist" 2>/dev/null || true; }
    local port=${HOST_OPEN_PORT:-$(installed HOST_OPEN_PORT)}
    local ports=${HOST_OPEN_PORTS:-$(installed HOST_OPEN_PORTS)}
    port=${port:-19876}
    ports=${ports:-20000-29999}
    [[ $port =~ ^[0-9]{1,5}$ ]] || {
        echo "install.sh: HOST_OPEN_PORT must be a number, got '$port'." >&2
        exit 1
    }
    [[ $ports =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]] && ((10#${BASH_REMATCH[1]} >= 1024 && 10#${BASH_REMATCH[1]} <= 10#${BASH_REMATCH[2]} && 10#${BASH_REMATCH[2]} <= 65535)) || {
        echo "install.sh: HOST_OPEN_PORTS must be <first>-<last> within 1024-65535, got '$ports'." >&2
        exit 1
    }

    domain="gui/$(id -u)"
    local src_dir
    src_dir=$(cd "$(dirname "$0")" && pwd)
    local dest_dir="$HOME/Library/Application Support/host-open/$label"
    local log="$HOME/Library/Logs/host-open.log"

    xml() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

    # If we stop the running agent to look at the port and then decline, or find the port held, put
    # it back: a refusal must not leave your working agent stopped until next login.
    was_loaded=0
    stopped=0
    replaced=0
    tmp=''
    launchctl print "$domain/$label" >/dev/null 2>&1 && was_loaded=1
    cleanup() {
        [[ -n $tmp ]] && rm -rf "$tmp"
        if [[ $mode == install && $was_loaded == 1 && $stopped == 1 && $replaced == 0 && -f $plist ]]; then
            launchctl bootstrap "$domain" "$plist" 2>/dev/null || true
        fi
    }
    trap cleanup EXIT

    # The names are checked before anything is stopped.
    local path name listed=''
    [[ -f $dest_dir/projects ]] && listed=$(cat "$dest_dir/projects")
    for name in ${forget[@]+"${forget[@]}"}; do
        listed=$(printf '%s\n' "$listed" | awk -F '\t' -v n="$name" '$1 != n')
    done
    for path in ${add_projects[@]+"${add_projects[@]}"}; do
        path=$(cd "$path" 2>/dev/null && pwd -P) && [[ -d $path/.git && $path != *$'\t'* && $path != *$'\n'* && $path != *'"'* ]] || {
            echo "install.sh: --project needs the folder of a git checkout." >&2
            exit 1
        }
        # Its repository's name, as the container knows it too: there every checkout is /workspace.
        name=$(git -C "$path" remote get-url origin 2>/dev/null | sed -E -e 's#/+$##' -e 's#\.git$##' -e 's#.*[/:]##' || true)
        [[ -n $name ]] || name=$(basename "$path")
        [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || {
            echo "install.sh: the project folder's name may hold only letters, digits, '.', '_' and '-', got '$name'." >&2
            exit 1
        }
        # A scaffolder adds without being asked, so it never takes a name another project still uses.
        local other
        other=$(printf '%s\n' "$listed" | awk -F '\t' -v n="$name" '$1 == n { print $2; exit }')
        if ((add_only)) && [[ -n $other && $other != "$path" && -d $other/.git ]]; then
            echo "install.sh: '$name' is already $other here. To give the name to $path instead, use --project." >&2
            exit 1
        fi
        # One line for a project: a name it was listed under before goes.
        listed=$(printf '%s\n' "$listed" | P=$path awk -F '\t' -v n="$name" '$1 != n && $2 != ENVIRON["P"]'; printf '%s\t%s\n' "$name" "$path")
    done
    listed=$(printf '%s\n' "$listed" | sed '/^$/d')

    if ((add_only)) && [[ $was_loaded == 1 && -f $dest_dir/projects && -f $dest_dir/phone-keeper.sh ]] &&
        (($(keeper_version "$dest_dir/phone-keeper.sh") >= $(keeper_version "$src_dir/phone-keeper.sh"))); then
        printf '%s\n' "$listed" >"$dest_dir/projects.new"
        mv "$dest_dir/projects.new" "$dest_dir/projects"
        phone_conf "$label" >"$dest_dir/phone.conf"
        phone_summary "$dest_dir"
        exit 0
    fi

    stopped=1
    launchctl bootout "$domain/$label" 2>/dev/null || true

    if [[ $mode == uninstall ]]; then
        local job
        for job in phone build; do
            launchctl bootout "$domain/$label.$job" 2>/dev/null || true
            rm -f "$HOME/Library/LaunchAgents/$label.$job.plist"
        done
        rm -f "$plist"
        rm -rf "$dest_dir"
        echo "host-open: removed the $label agent."
        exit 0
    fi

    # Our own agent is out of the way now, so anything still listening is someone else's. launchd
    # holds an inetd agent's socket itself, so a second agent for the same port either fails to
    # load or loads and never receives a connection while the self-test below is answered by the
    # first.
    local holder
    if holder=$(lsof -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null) && [[ -n $holder ]]; then
        {
            echo "install.sh: 127.0.0.1:$port is already in use:"
            echo "$holder" | sed 's/^/    /'
            echo "  Often an agent installed earlier under another label (e.g. com.blu.host-open). An older"
            echo "  agent lacks this version's checks (localhost pages only, a port range, the Host and"
            echo "  browser-header checks), so REPLACE it rather than keep it:"
            echo "      launchctl bootout $domain/<its label>   and delete its plist in ~/Library/LaunchAgents,"
            echo "  then run this again. Or pick another port, here and in .devcontainer/.env:"
            echo "      HOST_OPEN_PORT=19877 bash $0"
        } >&2
        exit 1
    fi

    # Look at ONE copy, and install that copy. Reading the repository file again after the prompt
    # would let a process in the container swap it in between.
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/host-open-install.XXXXXX")
    local file needs_confirm=0
    for file in host-opener.sh phone-keeper.sh; do
        install -m 0600 "$src_dir/$file" "$tmp/$file"
        if [[ ! -f $dest_dir/$file ]]; then
            needs_confirm=1
        elif ! cmp -s "$tmp/$file" "$dest_dir/$file"; then
            needs_confirm=1
            echo "host-open: $file differs from the installed copy (control characters shown as ^X):"
            diff -u "$dest_dir/$file" "$tmp/$file" | cat -v | sed 's/^/    /' || true
        fi
    done
    # A project that may build here is a decision of its own, so a new list is asked about too.
    local old_list=''
    [[ -f $dest_dir/projects ]] && old_list=$(cat "$dest_dir/projects")
    if [[ $listed != "$old_list" ]]; then
        needs_confirm=1
        echo "host-open: these projects may start this Mac's Android emulator, and have their app built here"
        echo "  (their own npm and Gradle code runs on this Mac, in a sandbox that keeps it out of your home folder):"
        printf '%s\n' "${listed:-(none)}" | cat -v | sed 's/^/    /'
    fi

    if ((needs_confirm)); then
        echo "host-open: launchd will run these files as you, on a connection to 127.0.0.1:$port:"
        for file in host-opener.sh phone-keeper.sh; do
            echo "    $src_dir/$file"
            echo "    sha256 $(shasum -a 256 "$tmp/$file" | cut -d' ' -f1)"
        done
        # A reference from outside the files the container can rewrite: what git says about them.
        if git -C "$src_dir" rev-parse --git-dir >/dev/null 2>&1; then
            local dirty
            dirty=$(git -C "$src_dir" status --porcelain -- . 2>/dev/null || true)
            if [[ -n $dirty ]]; then
                echo "  WARNING: these files have uncommitted changes in git:"
                echo "$dirty" | cat -v | sed 's/^/      /'
            else
                echo "  git: no uncommitted changes here. Last commit touching it:"
                git -C "$src_dir" log -1 --format='      %h %s (%an, %ad)' --date=short -- . 2>/dev/null || true
            fi
        fi
        echo "  They came from a tree a dev container may be able to write to. Have you read them?"
        if ((!assume_yes)); then
            [[ -t 0 ]] || {
                echo "install.sh: not a terminal, so there is nobody to ask; review the file and pass --yes." >&2
                exit 1
            }
            local reply
            read -r -p "  Install it? [y/N] " reply
            [[ $reply == [yY] || $reply == [yY][eE][sS] ]] || {
                echo "host-open: not installed."
                exit 1
            }
        fi
    fi

    mkdir -p "$dest_dir" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
    replaced=1
    install -m 0755 "$tmp/host-opener.sh" "$dest_dir/host-opener.sh"
    install -m 0755 "$tmp/phone-keeper.sh" "$dest_dir/phone-keeper.sh"
    printf '%s' "${listed:+$listed$'\n'}" >"$dest_dir/projects"
    phone_conf "$label" >"$dest_dir/phone.conf"
    local job
    for job in phone build; do
        launchctl bootout "$domain/$label.$job" 2>/dev/null || true
        phone_plist "$label.$job" "$dest_dir/phone-keeper.sh" "run-$([[ $job == phone ]] && echo emulator || echo build)" "$log" \
            >"$HOME/Library/LaunchAgents/$label.$job.plist"
        plutil -lint -s "$HOME/Library/LaunchAgents/$label.$job.plist"
        launchctl bootstrap "$domain" "$HOME/Library/LaunchAgents/$label.$job.plist"
    done

    cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$label</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/zsh</string>
        <string>-f</string>
        <string>$(printf '%s' "$dest_dir/host-opener.sh" | xml)</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOST_OPEN_PORT</key>
        <string>$port</string>
        <key>HOST_OPEN_PORTS</key>
        <string>$ports</string>
    </dict>
    <key>SoftResourceLimits</key>
    <dict>
        <key>CPU</key>
        <integer>10</integer>
        <key>Data</key>
        <integer>134217728</integer>
    </dict>
    <key>inetdCompatibility</key>
    <dict>
        <key>Wait</key>
        <false/>
    </dict>
    <key>Sockets</key>
    <dict>
        <key>Listener</key>
        <dict>
            <key>SockNodeName</key>
            <string>127.0.0.1</string>
            <key>SockServiceName</key>
            <string>$port</string>
            <key>SockType</key>
            <string>stream</string>
            <key>SockFamily</key>
            <string>IPv4</string>
        </dict>
    </dict>
    <key>StandardErrorPath</key>
    <string>$(printf '%s' "$log" | xml)</string>
</dict>
</plist>
EOF
    plutil -lint -s "$plist"

    launchctl bootstrap "$domain" "$plist"

    # Self-test without opening anything: a request with no URL must be refused with 400.
    sleep 0.5
    local status
    status=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:$port/open" || true)
    if [[ $status == 400 ]]; then
        echo "host-open: agent $label is listening on 127.0.0.1:$port, opening localhost ports $ports (log: $log)."
        phone_summary "$dest_dir"
    else
        echo "host-open: agent loaded, but the self-test got HTTP '$status' instead of 400." >&2
        echo "  Check: launchctl print $domain/$label" >&2
        exit 1
    fi
}

# The whole script is read before it runs: bash otherwise reads a script as it goes, so a rewrite of
# this file while it waits at the prompt would take effect.
main "$@"
exit
