#!/bin/bash

#
# Tests for lilith.sh
# They use a fake package repository and a temporary home directory, so they need no network
# and never touch the real ~/.lilith. Required tools: jq, zstd and BSD tools (FreeBSD or macOS).
#
# Usage: lilith/tests/run_tests.sh [group...]
#

TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
LILITH_SCRIPT="${LILITH_SCRIPT:-$TESTS_DIR/../lilith.sh}"
ALL_GROUPS=(install remove paths update update_all versions metadata restore restore_killed lock)

REAL_TAR=$(command -v tar)
export REAL_TAR

#
# Sandbox
#

# Create commands that replace the real ones during the tests
create_stubs() {
    mkdir -p "$SANDBOX/stubs"

    cat >"$SANDBOX/stubs/uname" <<'STUB'
#!/usr/bin/env bash
case "$1" in
-s) echo FreeBSD ;;
-r) echo 14.3-RELEASE ;;
-p) echo amd64 ;;
*) /usr/bin/uname "$@" ;;
esac
STUB

    # Usage: fetch -o <file> <url>
    # FETCH_FULL contains a part of the URL that fails with a full disk, and FETCH_WAIT
    # a part of the URL that waits until the test creates the file "continue"
    cat >"$SANDBOX/stubs/fetch" <<'STUB'
#!/usr/bin/env bash
echo "$3" >>"$SANDBOX/downloads"
if [ -n "$FETCH_WAIT" ] && [[ $3 == *"$FETCH_WAIT"* ]]; then
    for ((i = 0; i < 300; i++)); do
        [ -e "$SANDBOX/continue" ] && break
        sleep 0.1
    done
fi
if [ -n "$FETCH_FULL" ] && [[ $3 == *"$FETCH_FULL"* ]]; then
    echo partial >"$2"
    echo "fetch: $2: No space left on device" >&2
    exit 1
fi
file="$SANDBOX/repo/${3#*/latest/}"
file="${file/All\/..\//}"
if [ ! -f "$file" ]; then
    echo "fetch: $3: Not Found" >&2
    exit 1
fi
cp "$file" "$2"
STUB

    # COPY_ACTION makes copying package files to ~/.lilith fail, or sends a signal to Lilith after it
    cat >"$SANDBOX/stubs/tar" <<'STUB'
#!/usr/bin/env bash
if [ -n "$COPY_ACTION" ] && [ "$1 $2" = "-xf -" ]; then
    "$REAL_TAR" "$@"
    if [ "$COPY_ACTION" = fail ]; then
        echo "tar: write error" >&2
        exit 1
    fi
    kill "-$COPY_ACTION" "$(cut -d' ' -f1 "$HOME/.lilith/lock")"
    sleep 0.3
    # Copying succeeded, so that only the signal can make Lilith restore the old version
    exit 0
fi
exec "$REAL_TAR" "$@"
STUB

    chmod +x "$SANDBOX"/stubs/*
}

create_sandbox() {
    SANDBOX="$TEST_ROOT/$1"
    HOME="$SANDBOX/home"
    PATH="$SANDBOX/stubs:$PATH"
    export SANDBOX HOME PATH
    # An invalid sandbox would make the tests change the real home directory
    mkdir -p "$HOME" "$SANDBOX/repo/All" || exit 1
    cd "$SANDBOX" || exit 1

    LILITH_HOME="$HOME/.lilith"
    EXTRA_FILES="$SANDBOX/extra"
    touch "$SANDBOX/repo/packagesite.yaml" "$SANDBOX/downloads"
    create_stubs
}

#
# Fake repository
#

# Usage: make_package <name> <version> [dependencies] [jq filter for the metadata]
# It contains bin/<name>-bin and everything from $EXTRA_FILES, which is emptied afterwards
make_package() {
    local name="$1" version="$2" deps="${3:-}" filter="${4:-.}"
    local package_dir="$SANDBOX/package" package_file="All/$1-$2.pkg"

    mkdir -p "$package_dir/usr/local/bin"
    if [ -d "$EXTRA_FILES" ]; then
        cp -Rp "$EXTRA_FILES/." "$package_dir/usr/local/"
        chmod -R u+w "$EXTRA_FILES"
        rm -rf "$EXTRA_FILES"
    fi
    echo "$name $version" >"$package_dir/usr/local/bin/$name-bin"

    (cd "$package_dir" && find usr/local \( -type f -o -type l \)) | jq -R '"/" + .' |
        jq -s --arg name "$name" --arg version "$version" --arg deps "$deps" '{
            name: $name, version: $version, origin: "test/\($name)", comment: "Test package \($name)",
            deps: ($deps | split(" ") | map(select(. != "") | {(.): {}}) | add // {}),
            files: (map({(.): "-"}) | add)}' | jq "$filter" >"$package_dir/+MANIFEST"
    (cd "$package_dir" && "$REAL_TAR" -cf "$SANDBOX/repo/$package_file" +MANIFEST usr)

    unpublish_package "$name"
    jq -c --arg path "$package_file" --argjson size "$(wc -c <"$SANDBOX/repo/$package_file")" \
        '. + {path: $path, pkgsize: $size} | del(.files)' "$package_dir/+MANIFEST" >>"$SANDBOX/repo/packagesite.yaml"

    chmod -R u+w "$package_dir"
    rm -rf "$package_dir"
}

unpublish_package() {
    jq -c --arg name "$1" 'select(.name != $name)' "$SANDBOX/repo/packagesite.yaml" >"$SANDBOX/metadata"
    mv "$SANDBOX/metadata" "$SANDBOX/repo/packagesite.yaml"
}

# Make the current packages visible in the repository metadata
publish() {
    (cd "$SANDBOX/repo" && "$REAL_TAR" -cf packagesite.tar packagesite.yaml &&
        zstd -q -f packagesite.tar -o packagesite.pkg)
}

# Usage: add_file <path> [content], adds a file to the next package
add_file() {
    mkdir -p "$(dirname "$EXTRA_FILES/$1")"
    printf '%s\n' "${2:-}" >"$EXTRA_FILES/$1"
}

#
# Running Lilith and checking results
#

lilith() {
    STATUS=0
    "$BASH" "$LILITH_SCRIPT" "$@" >"$SANDBOX/output" 2>&1 || STATUS=$?
}

# Usage: check <description> <command...>
check() {
    local description="$1"
    shift

    if "$@"; then
        echo "PASS $GROUP: $description"
    else
        echo "FAIL $GROUP: $description ($*)"
        echo "     Exit status: $STATUS, last output:"
        tail -n 15 "$SANDBOX/output" | sed 's/^/     | /'
    fi
}

not() { ! "$@"; }
succeeded() { [ "$STATUS" -eq 0 ]; }
failed() { [ "$STATUS" -ne 0 ]; }
output_has() { grep -qF -- "$1" "$SANDBOX/output"; }
file_contains() { [ "$(cat "$LILITH_HOME/$1" 2>/dev/null)" = "$2" ]; }
has_file() { [ -e "$LILITH_HOME/$1" ] || [ -L "$LILITH_HOME/$1" ]; }
listed() { cut -d: -f1 "$LILITH_HOME/installed_packages.txt" | grep -qxF -- "$1"; }
downloads_of() { [ "$(grep -cF -- "$1" "$SANDBOX/downloads")" -eq "$2" ]; }
is_clean() { [ -z "$(ls -A "$LILITH_HOME/tmp")" ] && [ ! -e "$LILITH_HOME/lock" ]; }

# Usage: installed <name> <version>, checks both the list and the files
installed() {
    grep -q "^$1:$2:" "$LILITH_HOME/installed_packages.txt" && file_contains "bin/$1-bin" "$1 $2"
}

# Describe all installed files, to compare them later
snapshot() {
    (
        cd "$LILITH_HOME" || exit 1
        sort installed_packages.txt
        find bin sbin lib libdata include share manifests -type f -exec cksum {} + | sort -k3
        find bin sbin lib libdata include share -type l | sort | while read -r link; do
            echo "$link -> $(readlink "$link")"
        done
    )
}
save_state() { snapshot >"$SANDBOX/saved_state"; }
state_is_unchanged() { snapshot | diff "$SANDBOX/saved_state" - >>"$SANDBOX/output"; }

#
# Test groups
#

test_install() {
    make_package app 1.0 dep
    make_package dep 1.0
    make_package app-extra 1.0
    make_package libfoo++ 1.0
    # A command with this name exists in the system, but only the second one needs a library
    make_package grep 1.0
    make_package awk 1.0 "" '.shlibs_provided = ["libmissing.so.99"]'
    make_package uses-system 1.0 "grep awk"
    publish

    lilith install app
    check "installs a package" installed app 1.0
    check "installs its dependency" installed dep 1.0
    check "succeeds" succeeded
    check "leaves no temporary files" is_clean

    lilith install app
    check "accepts an installed package" output_has "already installed"

    lilith install ap
    check "fails for an unknown package" failed
    check "does not match a part of a name" not listed ap
    lilith install app-extra
    lilith remove app-extra
    check "removes only the exact name" installed app 1.0

    lilith install --no-deps uses-system
    check "skips dependencies with --no-deps" not listed awk
    lilith remove uses-system
    lilith install uses-system
    check "uses a system package" not listed grep
    check "installs a package whose library is missing in the system" installed awk 1.0

    lilith search 'FOO++'
    check "searches for plain text" output_has "libfoo++"
    check "finds nothing else" not output_has "app"
    lilith search '['
    check "accepts special characters in a search" succeeded
    lilith info app
    check "shows information" output_has "Dependencies: dep"
    lilith list
    check "lists packages" output_has "Test package app"

    make_package app 2.0 dep
    lilith install-local "$SANDBOX/repo/All/app-2.0.pkg"
    check "does not replace a package without --force" installed app 1.0
    lilith install-local --force "$SANDBOX/repo/All/app-2.0.pkg"
    check "replaces a package with --force" installed app 2.0
    echo broken >"$SANDBOX/broken.pkg"
    lilith install-local "$SANDBOX/broken.pkg"
    check "fails for a broken archive" failed
    check "explains why" output_has "Reason:"
}

test_remove() {
    echo keep >"$SANDBOX/outside"
    make_package app 1.0 "dep wanted"
    make_package dep 1.0
    make_package wanted 1.0
    make_package evil 1.0 "" ".files += {\"$SANDBOX/outside\": \"-\", \"/usr/local/../../outside\": \"-\"}"
    add_file share/first/file "same name"
    add_file share/common "one"
    ln -s file "$EXTRA_FILES/share/first/link"
    make_package first 1.0
    add_file share/common "two"
    make_package second 1.0
    add_file share/locked/file
    chmod 555 "$EXTRA_FILES/share/locked"
    make_package locked 1.0
    publish
    lilith install wanted
    lilith install app

    lilith remove dep
    check "refuses to remove a required package" failed
    check "keeps it" installed dep 1.0
    lilith remove app
    check "removes a package" not has_file bin/app-bin
    check "removes a dependency that is not needed" not has_file bin/dep-bin
    check "keeps a dependency that was installed explicitly" installed wanted 1.0

    lilith install evil
    lilith remove evil
    check "never deletes files outside of ~/.lilith" test -f "$SANDBOX/outside"

    lilith install first
    lilith install second
    check "warns about a file conflict" output_has "overwrites files of other installed packages (first): share/common"
    lilith remove second
    check "keeps a file that another package also has" has_file share/common
    lilith remove first
    check "removes files, symlinks and empty directories" not has_file share/first

    lilith install locked
    lilith remove locked
    check "removes read-only directories" not has_file share/locked
    check "leaves no temporary files" is_clean
}

test_paths() {
    add_file bin/script '#! /usr/local/bin/interpreter -w
# /usr/local/bin/other'
    chmod 555 "$EXTRA_FILES/bin/script"
    add_file libdata/pkgconfig/app.pc 'prefix=/usr/local
other=/usr/localfoo'
    add_file lib/app/libapp.so.1.2
    make_package app 1.0
    publish

    lilith install app
    check "changes the interpreter, but not other lines" file_contains bin/script "#!$LILITH_HOME/bin/interpreter -w
# /usr/local/bin/other"
    check "keeps permissions" not test -w "$LILITH_HOME/bin/script"
    check "changes pkg-config files" file_contains libdata/pkgconfig/app.pc "prefix=$LILITH_HOME
other=/usr/localfoo"
    check "creates symlinks for libraries in subdirectories" test -e "$LILITH_HOME/lib/libapp.so.1"
    lilith remove app
    check "removes these symlinks" not has_file lib/libapp.so.1
}

test_update() {
    make_package app 1.0 "lib old-dep"
    make_package lib 1.0
    make_package old-dep 1.0
    add_file lib/libmoved.so "one"
    make_package moved 1.0
    publish
    lilith install app
    lilith install moved

    lilith update app
    check "knows that a package is up to date" output_has "already up to date"
    lilith update unknown
    check "fails for a package that is not installed" failed

    make_package app 2.0 "lib new-dep"
    make_package lib 2.0
    make_package new-dep 1.0
    publish
    lilith update app
    check "updates a package" installed app 2.0
    check "updates its dependency" installed lib 2.0
    check "installs a new dependency" installed new-dep 1.0
    check "removes a dependency that is not needed anymore" not listed old-dep

    make_package moved 2.0 moved-lib
    add_file lib/libmoved.so "two"
    make_package moved-lib 2.0
    publish
    lilith update moved
    check "keeps a file that moved to a new package" file_contains lib/libmoved.so "two"
    check "does not warn about it" not output_has "overwrites"

    make_package app 3.0
    publish
    rm "$SANDBOX/repo/All/app-3.0.pkg"
    lilith update app
    check "fails when the download fails" failed
    check "explains why" output_has "Not Found"
    check "keeps the old version" installed app 2.0
    check "leaves no temporary files" is_clean
}

test_update_all() {
    lilith update --all
    check "accepts an empty list" succeeded

    make_package big 1.0
    make_package needs-big 1.0 big
    make_package also-needs-big 1.0 big
    make_package small 1.0
    make_package newer 5.0
    make_package gone 1.0
    publish
    for package in needs-big also-needs-big small newer gone; do
        lilith install "$package"
    done

    make_package big 2.0
    make_package needs-big 2.0 big
    make_package also-needs-big 2.0 big
    make_package small 2.0
    make_package newer 4.0
    unpublish_package gone
    publish

    lilith outdated
    check "lists outdated packages" output_has "small"
    check "shows a package that is missing in the repository" output_has "cannot be updated: gone"

    : >"$SANDBOX/downloads"
    FETCH_FULL=big-2.0 lilith update --all
    check "fails when a package does not fit" failed
    check "tries it only once" downloads_of /big-2.0 1
    check "keeps its old version" installed big 1.0
    check "keeps the old version of packages that need it" installed needs-big 1.0
    check "updates the other packages" installed small 2.0
    check "leaves no temporary files" is_clean

    make_package small 3.0
    publish
    rm "$SANDBOX/repo/All/small-3.0.pkg"
    lilith update --all
    check "fails when a download fails" output_has "Failed to update: small"
    check "updates the rest" installed also-needs-big 2.0
    check "never downgrades a package" installed newer 5.0

    make_package small 3.0
    lilith update --all
    check "updates everything later" installed small 3.0
    check "succeeds" succeeded
}

test_versions() {
    local number=0 installed_version available expected
    local cases="1.9 1.10 outdated
1.0 1.0_1 outdated
1.0_2 1.0_10 outdated
2.0 1.0,1 outdated
1.0.r1 1.0 outdated
1.0alpha 1.0 outdated
1.0 1.0a outdated
1.10 1.9 newer
1.0,1 2.0 newer
1.0a 1.0 newer
1.0 1.0.0 same"

    mkdir -p "$LILITH_HOME"
    while read -r installed_version available expected; do
        number=$((number + 1))
        echo "v$number:$installed_version:Test:test/v$number" >>"$LILITH_HOME/installed_packages.txt"
        jq -nc --arg name "v$number" --arg version "$available" \
            '{name: $name, version: $version, path: "All/x.pkg"}' >>"$SANDBOX/repo/packagesite.yaml"
    done <<<"$cases"
    publish

    lilith outdated
    number=0
    while read -r installed_version available expected; do
        number=$((number + 1))
        case "$expected" in
        outdated) check "$installed_version is older than $available" grep -q "^v$number  *$installed_version  *$available\$" "$SANDBOX/output" ;;
        newer) check "$installed_version is newer than $available" output_has "newer than in the repository: v$number (" ;;
        same) check "$installed_version is the same as $available" not grep -q "v${number}[ (]" "$SANDBOX/output" ;;
        esac
    done <<<"$cases"
}

test_metadata() {
    local metadata="$LILITH_HOME/cache/packagesite.yaml"
    make_package one 1.0
    make_package two 1.0
    make_package three 1.0
    publish

    lilith install one
    lilith install two
    check "downloads metadata once" downloads_of packagesite.pkg 1
    touch -t 202001010000 "$metadata"
    lilith install three
    check "refreshes old metadata" downloads_of packagesite.pkg 2

    lilith remove two
    rm "$LILITH_HOME/cache/packages.tsv"
    lilith install two
    check "creates a missing index" installed two 1.0

    lilith remove three
    rm "$SANDBOX/repo/All/three-1.0.pkg"
    make_package three 2.0 extra
    make_package extra 1.0
    publish
    lilith install three
    check "finds a package that was replaced in the repository" installed three 2.0
    check "installs its new dependency" installed extra 1.0

    lilith remove three
    echo short >"$SANDBOX/repo/All/three-2.0.pkg"
    lilith install three
    check "refuses a file with a wrong size" output_has "wrong file size"

    cp "$metadata" "$SANDBOX/good_metadata"
    echo '{broken' >"$SANDBOX/repo/packagesite.yaml"
    publish
    lilith update-metadata
    check "fails for broken metadata" failed
    check "keeps the working metadata" cmp -s "$metadata" "$SANDBOX/good_metadata"

    rm "$SANDBOX/repo/packagesite.pkg"
    lilith remove two
    touch -t 202001010000 "$metadata"
    lilith install two
    check "uses old metadata without a connection" installed two 1.0
}

# Install version 1 of a package that changes many things in version 2
prepare_restore() {
    local version
    add_file share/shared "from other"
    make_package other 1.0
    for version in 1 2; do
        add_file "share/app/only$version" "$version"
        add_file share/app/data "data $version"
        add_file "lib/app$version/libapp.so.1.$version" "$version"
        add_file "share/100%$version.txt"
        if [ "$version" -eq 2 ]; then
            add_file share/shared "from app"
        fi
        # pkg encodes special characters in the manifest
        make_package app "$version.0" "" '.files |= with_entries(.key |= gsub("%"; "%25"))'
        publish
        if [ "$version" -eq 1 ]; then
            lilith install other
            lilith install app
            check "installs the old version" installed app 1.0
            save_state
        fi
    done
}

test_restore() {
    prepare_restore

    COPY_ACTION=fail lilith update app
    check "fails when files cannot be copied" failed
    check "restores the old version" state_is_unchanged
    check "leaves no temporary files" is_clean

    local signal
    for signal in INT TERM HUP; do
        COPY_ACTION=$signal lilith update app
        check "fails after SIG$signal" failed
        check "restores the old version after SIG$signal" state_is_unchanged
        check "leaves no temporary files after SIG$signal" is_clean
    done

    COPY_ACTION=INT lilith install-local --force "$SANDBOX/repo/All/app-2.0.pkg"
    check "restores the old version after install-local" state_is_unchanged

    lilith update app
    check "updates after all failures" installed app 2.0
    check "removes files of the old version" not has_file share/app/only1
}

test_restore_killed() {
    prepare_restore

    COPY_ACTION=KILL lilith update app
    check "is killed" failed
    check "leaves the old version aside" has_file tmp/rollback/name
    lilith list
    check "can still list packages" succeeded
    lilith fix-symlinks
    check "says what happened" output_has "interrupted"
    check "restores the old version with the next command" state_is_unchanged
    check "leaves no temporary files" is_clean
}

# Usage: wait_until <command...>, waits up to 30 seconds
wait_until() {
    local i
    for ((i = 0; i < 300; i++)); do
        "$@" && return 0
        sleep 0.1
    done
    return 1
}
outputs_have() { [ "$(grep -lF -- "$1" "$SANDBOX"/parallel* 2>/dev/null | wc -l)" -eq "$2" ]; }

test_lock() {
    local number
    make_package slow 1.0
    make_package app 1.0
    publish
    lilith update-metadata

    FETCH_WAIT=slow-1.0 "$BASH" "$LILITH_SCRIPT" install slow >"$SANDBOX/slow_output" 2>&1 &
    wait_until downloads_of slow-1.0 1
    lilith install app
    check "refuses a second command" output_has "Another Lilith command is running"
    check "does not install anything" not listed app
    lilith list
    check "allows commands that change nothing" succeeded
    touch "$SANDBOX/continue"
    wait
    check "finishes the first command" installed slow 1.0
    rm "$SANDBOX/continue"

    echo "$$ another_start_time" >"$LILITH_HOME/lock"
    lilith install app
    check "ignores a lock left by a dead process" installed app 1.0
    lilith remove app

    for number in 1 2 3 4 5; do
        FETCH_WAIT=app-1.0 "$BASH" "$LILITH_SCRIPT" install app >"$SANDBOX/parallel$number" 2>&1 &
    done
    # The command that got the lock waits until the others have given up
    wait_until outputs_have "Another Lilith command is running" 4
    touch "$SANDBOX/continue"
    wait
    check "lets only one of five commands run" outputs_have "Successfully installed" 1
    check "leaves no temporary files" is_clean
}

#
# Main
#

run_group() {
    GROUP="$1"
    STATUS=0
    create_sandbox "$GROUP"
    "test_$GROUP"
    # Shows that the group was not interrupted
    echo "DONE $GROUP"
}

# Stop groups that are still running (after an interruption), and delete their files
cleanup() {
    local group_pid
    for group_pid in $(jobs -p); do
        kill -KILL -- "-$group_pid" 2>/dev/null
    done
    wait 2>/dev/null
    chmod -R u+w "$TEST_ROOT"
    rm -rf "$TEST_ROOT"
}

main() {
    local group tool failed=0
    local selected=("$@")
    if [ ${#selected[@]} -eq 0 ]; then
        selected=("${ALL_GROUPS[@]}")
    fi

    for group in "${selected[@]}"; do
        if [[ " ${ALL_GROUPS[*]} " != *" $group "* ]]; then
            echo "Unknown test group: $group (available: ${ALL_GROUPS[*]})" >&2
            exit 1
        fi
    done

    for tool in jq zstd; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo "Missing required tool: $tool" >&2
            exit 1
        fi
    done

    TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/lilith-tests.XXXXXX") || exit 1
    trap cleanup EXIT
    trap 'exit 1' HUP INT TERM

    # Every group has its own home directory and repository, so they can run at the same time.
    # Without job control, commands in the background ignore SIGINT, which the tests send to Lilith,
    # and cleanup could not stop a group together with all commands that it started.
    set -m
    for group in "${selected[@]}"; do
        (run_group "$group") >"$TEST_ROOT/$group.log" 2>"$TEST_ROOT/$group.errors" &
    done
    set +m
    wait

    for group in "${selected[@]}"; do
        grep -v '^DONE ' "$TEST_ROOT/$group.log"
        if ! grep -q '^DONE ' "$TEST_ROOT/$group.log"; then
            echo "FAIL $group: the group did not finish"
            cat "$TEST_ROOT/$group.errors"
            failed=1
        fi
    done

    echo
    echo "Passed: $(cat "$TEST_ROOT"/*.log | grep -c '^PASS '), failed: $(cat "$TEST_ROOT"/*.log | grep -c '^FAIL ')"
    if grep -q '^FAIL ' "$TEST_ROOT"/*.log; then
        failed=1
    fi
    exit $failed
}

main "$@"
