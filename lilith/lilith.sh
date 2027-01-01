#!/bin/bash

#
# Lilith: Devil's Package Manager
# A self-contained package manager for regular users without root privileges
#

# Script configuration
LILITH_DIR="$HOME/.lilith"
INSTALLED_PACKAGES_FILE="$LILITH_DIR/installed_packages.txt"
MANIFESTS_DIR="$LILITH_DIR/manifests"
CACHE_DIR="$LILITH_DIR/cache"
TEMP_DIR="$LILITH_DIR/tmp"
PACKAGESITE_FILE="$CACHE_DIR/packagesite.yaml"
PACKAGESITE_TZST="$CACHE_DIR/packagesite.tzst"
PACKAGE_INDEX_FILE="$CACHE_DIR/packages.tsv"
LOCK_FILE="$LILITH_DIR/lock"
ROLLBACK_DIR="$TEMP_DIR/rollback" # Old version of the package that is being replaced

# Global variables
REPO_URL=""
ABI=""
ABI_PRINTED=0
METADATA_UPDATED=0
METADATA_CHECKED=0
METADATA_MAX_AGE=1440 # Minutes after which install refreshes the metadata
REPLACED_DEPS=""      # Dependencies of the old versions replaced by an update
UPDATE_ALL=0          # Set when all installed packages are being updated
STOP_UPDATES=0        # Set when updating more packages makes no sense (e.g. files cannot be saved)
TOO_BIG_PACKAGES=" "  # Packages that did not fit on the disk when they were downloaded or extracted
LOCK_HELD=0
RESTORE_FAILED=0
UPDATE_SCOPE=""   # Installed packages that can be updated together with the requested one
OUTDATED_DEPS=" " # Old dependencies that the user was already warned about

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

#
# Print colored output
#
print_info() {
    printf "${BLUE}[INFO]${NC} %s\n" "$1"
}

print_success() {
    printf "${GREEN}[SUCCESS]${NC} %s\n" "$1"
}

print_warning() {
    printf "${YELLOW}[WARNING]${NC} %s\n" "$1"
}

print_error() {
    printf "${RED}[ERROR]${NC} %s\n" "$1" >&2
}

#
# Check if required tools are available
#
check_dependencies() {
    local missing_tools=""

    for tool in fetch tar grep awk sed cut jq; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            missing_tools="$missing_tools $tool"
        fi
    done

    # Check for zstd decompression tool
    if ! command -v "zstd" >/dev/null 2>&1; then
        missing_tools="$missing_tools zstd"
    fi

    if [ -n "$missing_tools" ]; then
        print_error "Missing required tools:$missing_tools"
        return 1
    fi

    return 0
}

#
# Print a colon-separated path list without the ~/.lilith directories
#
strip_lilith_paths() {
    local entry result=""
    local IFS=:

    for entry in $1; do
        case "$entry" in
        "$LILITH_DIR" | "$LILITH_DIR"/*) ;;
        *) result="${result:+$result:}$entry" ;;
        esac
    done

    echo "$result"
}

#
# Run with system tools and libraries, so that installing or removing packages
# cannot break the tools Lilith itself needs (jq, zstd, ...)
#
use_system_tools() {
    local system_path
    system_path=$(strip_lilith_paths "$PATH")

    # Keep the current environment if some tool is available only in ~/.lilith
    if ! PATH="$system_path" check_dependencies 2>/dev/null; then
        # Look up commands again if a remembered one was removed
        shopt -s checkhash
        return 0
    fi

    export PATH="$system_path"
    if [ -n "$LD_LIBRARY_PATH" ]; then
        LD_LIBRARY_PATH=$(strip_lilith_paths "$LD_LIBRARY_PATH")
        export LD_LIBRARY_PATH
    fi
    if [ -n "$PKG_CONFIG_PATH" ]; then
        PKG_CONFIG_PATH=$(strip_lilith_paths "$PKG_CONFIG_PATH")
        export PKG_CONFIG_PATH
    fi
}

#
# Delete extracted packages, also if they contain read-only directories, which rm cannot empty
#
remove_extracted_files() {
    chmod -R u+rwX "$@" 2>/dev/null
    rm -rf "$@"
}

#
# Remove temporary files of this process
#
cleanup_temp_files() {
    remove_extracted_files "${TEMP_DIR:?}/extract_$$" "${TEMP_DIR:?}/extract_$$.pkg" \
        "${TEMP_DIR:?}/extract_$$.rewrite" "${TEMP_DIR:?}/extract_$$.taken"
}

#
# Stop printing when nothing reads the output anymore (e.g. after "| head")
#
discard_output() {
    exec >/dev/null 2>&1
    # Flush the text that could not be written, because bash would add it to the output of $(...)
    echo
}

#
# Clean up when Lilith exits, also after an error or interruption
#
cleanup_on_exit() {
    local pid

    # Do not let another signal interrupt the cleanup
    trap '' HUP INT TERM
    trap discard_output PIPE

    # First, because it frees space that restoring may need
    cleanup_temp_files

    if [ $LOCK_HELD -eq 1 ]; then
        if [ $RESTORE_FAILED -eq 0 ]; then
            restore_replaced_package
        fi
        # If the lock could not be written, the file can belong to another process
        if read -r pid _ 2>/dev/null <"$LOCK_FILE" && [ "$pid" = "$$" ]; then
            rm -f "$LOCK_FILE"
        fi
    fi
}

#
# Make sure that only one Lilith process changes packages at a time
#
acquire_lock() {
    local guard=() running status=0

    if ! init_lilith_dir; then
        return 1
    fi

    # The lock file contains the process ID and its start time, because the ID alone can be
    # reused by another process after a crash. The guard makes checking and writing it atomic.
    if command -v lockf >/dev/null 2>&1; then
        guard=(lockf -k -s -t 10 "$LOCK_FILE.guard")
    fi
    # shellcheck disable=SC2016 # Expanded by the inner shell
    running=$("${guard[@]}" /bin/sh -c '
        start_time() { TZ=UTC LC_ALL=C ps -o lstart= -p "$1" | tr -s " " "_"; }
        if [ -f "$1" ] && read -r pid started <"$1" && [ -n "$pid" ] &&
            kill -0 "$pid" && [ "$(start_time "$pid")" = "$started" ]; then
            echo "$pid"
            exit 0
        fi
        echo "$2 $(start_time "$2")" >"$1"' sh "$LOCK_FILE" $$ 2>/dev/null) || status=$?

    if [ -n "$running" ]; then
        print_error "Another Lilith command is running (process $running). Try again when it finishes."
        return 1
    fi

    # Exit code of lockf when another process holds the guard for too long
    if [ $status -eq 75 ]; then
        print_error "Another Lilith command is starting. Try again in a moment."
        return 1
    fi

    if [ $status -ne 0 ]; then
        # Do not block "lilith remove" when the disk is full
        print_warning "Could not create the lock file, do not run another Lilith command at the same time"
    fi

    LOCK_HELD=1
    return 0
}

#
# Initialize the Lilith directory structure
#
init_lilith_dir() {
    if [ ! -d "$LILITH_DIR" ]; then
        print_info "Creating Lilith directory: $LILITH_DIR"
        mkdir -p "$LILITH_DIR" || {
            print_error "Failed to create directory: $LILITH_DIR"
            return 1
        }
    fi

    for dir in "$CACHE_DIR" "$TEMP_DIR" "$MANIFESTS_DIR" "$LILITH_DIR/bin" "$LILITH_DIR/sbin" "$LILITH_DIR/lib" "$LILITH_DIR/libdata" "$LILITH_DIR/include" "$LILITH_DIR/share"; do
        if [ ! -d "$dir" ]; then
            mkdir -p "$dir" || {
                print_error "Failed to create directory: $dir"
                return 1
            }
        fi
    done

    if [ ! -f "$INSTALLED_PACKAGES_FILE" ]; then
        touch "$INSTALLED_PACKAGES_FILE" || {
            print_error "Failed to create installed packages file"
            return 1
        }
    fi

    return 0
}

#
# Determine the FreeBSD ABI and construct repository URL
#
get_abi_and_repo_url() {
    local ostype osrel arch

    ostype=$(uname -s) || {
        print_error "Failed to get OS type"
        return 1
    }

    osrel=$(uname -r | sed 's/\([0-9]*\).*/\1/') || {
        print_error "Failed to get OS release"
        return 1
    }

    # The repository ABI uses the processor type (aarch64), not the machine name (arm64)
    arch=$(uname -p) || {
        print_error "Failed to get architecture"
        return 1
    }

    ABI="${ostype}:${osrel}:${arch}"
    REPO_URL="https://pkg.freebsd.org/${ABI}/latest/All"

    # Only print ABI info once per script execution
    if [ $ABI_PRINTED -eq 0 ]; then
        print_info "Detected ABI: $ABI"
        print_info "Repository URL: $REPO_URL"
        ABI_PRINTED=1
    fi

    return 0
}

#
# Check if an error message says that there is no space for files
#
is_disk_full_error() {
    # Not a here-string, because it can need a temporary file, which fails on a full disk
    printf '%s\n' "$1" | grep -qiE 'no space left|quota exceeded'
}

#
# Print the line that explains the failure from the output of fetch or tar
#
get_failure_reason() {
    printf '%s\n' "$1" | awk '
        /^[[:space:]]*$/ || /Removing leading/ || /Error exit delayed/ || /size of remote file is not known/ { next }
        tolower($0) ~ /no space left|quota exceeded/ { disk = $0; exit }
        /^fetch: / && fetch == "" { fetch = $0 }
        other == "" { other = $0 }
        END {
            reason = "unknown error"
            if (other != "") reason = other
            if (fetch != "") reason = fetch
            if (disk != "") reason = disk
            print reason
        }'
}

#
# Switch only the messages to English (see is_disk_full_error), because with LC_ALL=C
# tar fails on file names with national characters
#
use_english_messages() {
    export LC_CTYPE="${LC_ALL:-${LC_CTYPE:-}}" LC_MESSAGES=C
    unset LC_ALL
}

#
# Extract an archive to a directory. On failure, EXTRACT_ERROR contains the messages of tar.
#
extract_archive() {
    local archive="$1"
    local directory="$2"

    EXTRACT_ERROR=$(use_english_messages && tar -xf "$archive" -C "$directory" 2>&1)
}

#
# Run a command that changes files of a package (in a subshell, so it cannot set variables)
# On failure, STEP_ERROR contains the reason, and no more packages are updated if the disk is full
#
run_file_step() {
    local messages status=0

    # Only errors are captured, other messages are printed as usual
    { messages=$(use_english_messages && "$@" 2>&1 >&3) || status=$?; } 3>&1

    if [ $status -eq 0 ]; then
        if [ -n "$messages" ]; then
            printf '%s\n' "$messages" >&2
        fi
        return 0
    fi

    STEP_ERROR=$(get_failure_reason "$messages")
    if is_disk_full_error "$messages"; then
        STOP_UPDATES=1
    fi
    return 1
}

#
# Download a file. On failure, DOWNLOAD_ERROR contains the reason.
#
download_file() {
    local output_file="$1"
    local url="$2"
    local expected_size="${3:-}"
    local messages actual_size

    DOWNLOAD_ERROR=""
    # English messages, because is_disk_full_error has to recognize them
    if ! messages=$(LC_ALL=C fetch -o "$output_file" "$url" 2>&1); then
        DOWNLOAD_ERROR=$(get_failure_reason "$messages")
        rm -f "$output_file"
        return 1
    fi

    if [ -n "$expected_size" ]; then
        actual_size=$(wc -c <"$output_file" | tr -d ' ')
        if [ "$actual_size" != "$expected_size" ]; then
            DOWNLOAD_ERROR="wrong file size: $actual_size bytes instead of $expected_size"
            rm -f "$output_file"
            return 1
        fi
    fi

    return 0
}

#
# Build a small index of the metadata, because reading the full file for every lookup is slow
# Columns: name, version, path, dependencies, provided libraries, file size (lists are space-separated)
#
build_package_index() {
    local metadata_file="$1"
    local temp_index="${PACKAGE_INDEX_FILE}.tmp"

    # Library names with a suffix are 32-bit or Linux libraries (e.g. libgcc_s.so.1:32 in gcc14),
    # which native packages do not use
    if ! jq -r '[.name, .version, .path, (.deps // {} | keys | join(" ")),
        (.shlibs_provided // [] | map(select(contains(":") | not)) | join(" ")), .pkgsize] | @tsv' "$metadata_file" >"$temp_index" ||
        [ ! -s "$temp_index" ]; then
        print_error "Failed to index package metadata"
        rm -f "$temp_index"
        return 1
    fi

    mv -f "$temp_index" "$PACKAGE_INDEX_FILE"
}

#
# Build the index if it is missing or older than the metadata
# (e.g. the metadata was saved by a version of Lilith without the index)
#
ensure_package_index() {
    if [ ! -s "$PACKAGE_INDEX_FILE" ] || [ "$PACKAGESITE_FILE" -nt "$PACKAGE_INDEX_FILE" ]; then
        print_info "Indexing package metadata..."
        build_package_index "$PACKAGESITE_FILE"
    fi
}

#
# Download and extract packagesite metadata
#
update_packagesite() {
    local packagesite_url="${REPO_URL}/../packagesite.pkg"
    local packagesite_file="$CACHE_DIR/packagesite.pkg"

    # Only print download messages once per session
    if [ $METADATA_UPDATED -eq 0 ]; then
        print_info "Downloading package metadata from: $packagesite_url"
    fi

    if ! download_file "$packagesite_file" "$packagesite_url"; then
        local first_error="$DOWNLOAD_ERROR"
        if is_disk_full_error "$first_error"; then
            print_error "Failed to download package metadata: $first_error"
            return 1
        fi

        if [ $METADATA_UPDATED -eq 0 ]; then
            print_info "Could not download packagesite.pkg, trying old format (packagesite.tzst)..."
        fi

        packagesite_url="${REPO_URL}/../packagesite.tzst"

        if ! download_file "$PACKAGESITE_TZST" "$packagesite_url"; then
            print_error "Failed to download packagesite (tried both .pkg and .tzst formats)"
            print_error "Reason: $first_error"
            return 1
        fi

        packagesite_file="$PACKAGESITE_TZST"
    fi

    # Only print extraction message once per session
    if [ $METADATA_UPDATED -eq 0 ]; then
        print_info "Extracting package metadata..."
    fi

    local temp_tar="$CACHE_DIR/packagesite.tar"
    # Extract to a temporary file, so a failure does not damage the current metadata
    local temp_yaml="${PACKAGESITE_FILE}.tmp"

    if file "$packagesite_file" 2>/dev/null | grep -q "Zstandard"; then
        if command -v "zstd" >/dev/null 2>&1; then
            if ! zstd -d -f "$packagesite_file" -o "$temp_tar" 2>/dev/null; then
                print_error "Failed to decompress packagesite metadata with zstd"
                return 1
            fi
        else
            print_error "zstd decompression tool not available"
            return 1
        fi

        # Extract tar archive
        if ! tar -xOf "$temp_tar" packagesite.yaml >"$temp_yaml" 2>/dev/null; then
            print_error "Failed to extract tar archive"
            rm -f "$temp_tar" "$temp_yaml"
            return 1
        fi

        # Clean up temporary tar file
        rm -f "$temp_tar"
    else
        if ! tar -xOf "$packagesite_file" packagesite.yaml >"$temp_yaml" 2>/dev/null; then
            print_error "Failed to extract packagesite metadata"
            rm -f "$temp_yaml"
            return 1
        fi
    fi

    if [ ! -s "$temp_yaml" ]; then
        print_error "packagesite.yaml not found after extraction"
        rm -f "$temp_yaml"
        return 1
    fi

    # Index the new metadata first, so the current one is kept if the new one is damaged
    if ! build_package_index "$temp_yaml" || ! mv -f "$temp_yaml" "$PACKAGESITE_FILE"; then
        print_error "Failed to save package metadata"
        # The index may already describe the new metadata, so let the next run rebuild it
        rm -f "$temp_yaml" "$PACKAGE_INDEX_FILE"
        return 1
    fi
    # Mark the index as newer than the metadata
    touch "$PACKAGE_INDEX_FILE"

    # Only print success message once per session
    if [ $METADATA_UPDATED -eq 0 ]; then
        print_success "Package metadata updated successfully"
        METADATA_UPDATED=1
    fi

    return 0
}

#
# Download the metadata if it is missing or old (checked once per run)
# The repository deletes replaced packages, so old metadata points to missing files
#
refresh_old_packagesite() {
    if [ $METADATA_CHECKED -eq 1 ]; then
        return 0
    fi

    if [ ! -s "$PACKAGESITE_FILE" ]; then
        print_info "Package metadata not found, downloading..."
        update_packagesite || return 1
    elif [ -n "$(find "$PACKAGESITE_FILE" -mmin "+$METADATA_MAX_AGE" 2>/dev/null)" ]; then
        print_info "Package metadata is more than a day old, refreshing..."
        if ! update_packagesite; then
            print_warning "Could not refresh package metadata, using the old one"
        fi
    fi

    ensure_package_index || return 1

    METADATA_CHECKED=1
    return 0
}

#
# Print a column of a package from the index (see build_package_index)
# Names in the metadata never include a version, so only an exact match is valid
#
get_index_column() {
    local package_name="$1"
    local column="$2"

    if [ ! -f "$PACKAGE_INDEX_FILE" ]; then
        print_error "Package metadata not found. Run 'lilith update-metadata' first."
        return 1
    fi

    awk -F'\t' -v pkg="$package_name" -v column="$column" \
        '($1 "") == pkg { print $column; exit }' "$PACKAGE_INDEX_FILE"
}

#
# Get information about a package from the repository metadata
#
parse_package_info() {
    local package_name="$1"
    local field="$2"

    case "$field" in
    version) get_index_column "$package_name" 2 ;;
    path) get_index_column "$package_name" 3 ;;
    deps) get_index_column "$package_name" 4 ;;
    shlibs_provided) get_index_column "$package_name" 5 ;;
    pkgsize) get_index_column "$package_name" 6 ;;
    *) return 1 ;;
    esac
}

#
# Find package name in the repository metadata
#
find_package_fullname() {
    get_index_column "$1" 1
}

#
# Compare versions with the rules of FreeBSD pkg (see pkg_version.c in its source):
# version[_revision][,epoch], where epoch is the most important
#
# shellcheck disable=SC2016 # This is awk code
VERSION_COMPARE_AWK='
    # Read the next component (number, letter, patch level) of s into comp, return the rest of s
    function next_component(s, comp,    word, special, has_number) {
        comp["n"] = -1; comp["a"] = 0; comp["pl"] = 0
        if (match(s, /^[0-9]+/)) {
            comp["n"] = substr(s, 1, RLENGTH) + 0
            s = substr(s, RLENGTH + 1)
            has_number = 1
        }
        if (match(s, /^[A-Za-z]+/)) {
            word = tolower(substr(s, 1, RLENGTH))
            special = word ~ /^(pl|snap|alpha|beta|pre|rc)$/
            # After a number these words start a new component (10alpha = 10.alpha)
            if (special && has_number) return s
            comp["a"] = word == "pl" ? 0 : index("abcdefghijklmnopqrstuvwxyz", substr(word, 1, 1)) + 1
            s = substr(s, RLENGTH + 1)
            comp["pl"] = -1
            if (match(s, /^[0-9]+/)) {
                comp["pl"] = substr(s, 1, RLENGTH) + 0
                s = substr(s, RLENGTH + 1)
            }
        }
        sub(/^[^0-9A-Za-z+]+/, "", s)
        return s
    }
    # Split v into parts: version, revision and epoch
    function split_version(v, parts,    tail) {
        parts["revision"] = 0; parts["epoch"] = 0
        tail = v
        if (match(v, /_[^_]*$/)) {
            tail = substr(v, RSTART + 1)
            v = substr(v, 1, RSTART - 1)
            parts["revision"] = tail + 0
        } else {
            sub(/,[^,]*$/, "", v)
        }
        if (match(tail, /,[^,]*$/)) parts["epoch"] = substr(tail, RSTART + 1) + 0
        parts["version"] = v
    }
    # Return -1, 0 or 1 if v1 is older than, equal to or newer than v2
    function compare_versions(v1, v2,    p1, p2, c1, c2, end1, end2) {
        split_version(v1, p1); split_version(v2, p2)
        if (p1["epoch"] != p2["epoch"]) return p1["epoch"] < p2["epoch"] ? -1 : 1
        v1 = p1["version"]; v2 = p2["version"]
        while (v1 != "" || v2 != "") {
            c1["n"] = c1["a"] = c1["pl"] = c2["n"] = c2["a"] = c2["pl"] = 0
            end1 = v1 == "" || v1 ~ /^\+/
            end2 = v2 == "" || v2 ~ /^\+/
            if (!end1) v1 = next_component(v1, c1)
            if (!end2) v2 = next_component(v2, c2)
            if (end1 && end2) { v1 = substr(v1, 2); v2 = substr(v2, 2) }
            if (c1["n"] != c2["n"]) return c1["n"] < c2["n"] ? -1 : 1
            if (c1["a"] != c2["a"]) return c1["a"] < c2["a"] ? -1 : 1
            if (c1["pl"] != c2["pl"]) return c1["pl"] < c2["pl"] ? -1 : 1
        }
        if (p1["revision"] != p2["revision"]) return p1["revision"] < p2["revision"] ? -1 : 1
        return 0
    }
'

#
# Compare installed packages with the repository
# Prints lines with: status, name, installed version, repository version (tab-separated)
# Status is "outdated", "newer" (than the repository) or "missing" (from the repository)
#
list_version_changes() {
    awk -F'\t' "$VERSION_COMPARE_AWK"'
        FILENAME == ARGV[1] {
            split($0, fields, ":")
            names[++count] = fields[1]
            installed[fields[1]] = fields[2]
            next
        }
        $1 in installed { available[$1] = $2 }
        END {
            for (i = 1; i <= count; i++) {
                name = names[i]
                if (!(name in available)) {
                    status = "missing"
                } else {
                    result = compare_versions(installed[name], available[name])
                    if (result == 0) continue
                    status = result < 0 ? "outdated" : "newer"
                }
                printf "%s\t%s\t%s\t%s\n", status, name, installed[name], available[name]
            }
        }' "$INSTALLED_PACKAGES_FILE" "$PACKAGE_INDEX_FILE"
}

#
# Check if the repository has a newer version of an installed package
#
is_package_outdated() {
    awk "$VERSION_COMPARE_AWK"'
        BEGIN { exit !(compare_versions(ARGV[1], ARGV[2]) < 0) }' \
        "$(get_installed_version "$1")" "$(parse_package_info "$1" "version")"
}

#
# Check if package is installed
#
is_package_installed() {
    local package_name="$1"

    if [ ! -f "$INSTALLED_PACKAGES_FILE" ]; then
        return 1
    fi

    # Compare literally, package names can contain regex characters
    awk -F: -v pkg="$package_name" '($1 "") == pkg { found = 1; exit } END { exit !found }' "$INSTALLED_PACKAGES_FILE"
}

#
# Get the installed version of a package
#
get_installed_version() {
    local package_name="$1"

    awk -F: -v pkg="$package_name" '($1 "") == pkg { print $2; exit }' "$INSTALLED_PACKAGES_FILE"
}

#
# Check if a shared library with this exact version is available in the system
#
is_library_in_system() {
    local library="$1"

    if [ -e "/lib/$library" ] || [ -e "/usr/lib/$library" ] || [ -e "/usr/local/lib/$library" ]; then
        return 0
    fi

    # Libraries in other directories known to the system linker (e.g. perl5, gcc)
    /sbin/ldconfig -r 2>/dev/null | awk -v lib="/$library" '
        substr($0, length($0) - length(lib) + 1) == lib { found = 1 }
        END { exit !found }'
}

#
# Check if package exists in system (fast check)
#
is_package_in_system() {
    local package_name="$1"
    local library

    # The system may have the same tool or library, but without the library version
    # that packages are linked with (e.g. libedit.so.8 instead of libedit.so.0)
    for library in $(parse_package_info "$package_name" "shlibs_provided"); do
        if ! is_library_in_system "$library"; then
            return 1
        fi
    done

    # Check if executable exists in PATH
    if command -v "$package_name" >/dev/null 2>&1; then
        return 0
    fi

    # Check for library files
    if [ -e "/usr/lib/lib${package_name}.so" ] || [ -e "/usr/local/lib/lib${package_name}.so" ]; then
        return 0
    fi

    if [ -e "/usr/lib/${package_name}.so" ] || [ -e "/usr/local/lib/${package_name}.so" ]; then
        return 0
    fi

    # Check with pkg-config if available
    if command -v pkg-config >/dev/null 2>&1; then
        if pkg-config --exists "$package_name" 2>/dev/null; then
            return 0
        fi
        # Try with lib prefix
        if pkg-config --exists "lib${package_name}" 2>/dev/null; then
            return 0
        fi
    fi

    return 1
}

#
# Add or replace the line of a package in the installed list
#
set_installed_entry() {
    local package_name="$1"
    local entry="$2"
    local temp_file="${INSTALLED_PACKAGES_FILE}.tmp"

    # Keep the current list if the new one could not be written completely
    if ! { awk -F: -v pkg="$package_name" '($1 "") != pkg' "$INSTALLED_PACKAGES_FILE" &&
        printf '%s\n' "$entry"; } >"$temp_file" || ! mv -f "$temp_file" "$INSTALLED_PACKAGES_FILE"; then
        print_error "Failed to update installed packages list"
        rm -f "$temp_file"
        return 1
    fi
}

#
# Add package to installed list
#
add_to_installed() {
    local package_fullname="$1"
    local package_name="$2"

    # Get additional info from manifest if available
    local manifest_file="$MANIFESTS_DIR/${package_name}.manifest"
    local version="N/A"
    local comment="No description"
    local origin="N/A"

    if [ -f "$manifest_file" ]; then
        version=$(jq -r '.version // "N/A"' "$manifest_file" 2>/dev/null)
        comment=$(jq -r '.comment // "No description"' "$manifest_file" 2>/dev/null)
        origin=$(jq -r '.origin // "N/A"' "$manifest_file" 2>/dev/null)
    fi

    set_installed_entry "$package_name" "${package_name}:${version}:${comment}:${origin}"
}

#
# Remove package from installed list
#
remove_from_installed() {
    local package_name="$1"
    local temp_file="${INSTALLED_PACKAGES_FILE}.tmp"

    if [ -f "$INSTALLED_PACKAGES_FILE" ]; then
        # Keep the current list if the new one could not be written completely
        if ! awk -F: -v pkg="$package_name" '($1 "") != pkg' "$INSTALLED_PACKAGES_FILE" >"$temp_file"; then
            print_error "Failed to update installed packages list"
            rm -f "$temp_file"
            return 1
        fi
        mv "$temp_file" "$INSTALLED_PACKAGES_FILE"
    fi
}

#
# Create symlinks for shared libraries in subdirectories to main lib directory
#
create_library_symlinks() {
    if [ ! -d "$LILITH_DIR/lib" ]; then
        return 0
    fi

    # Find all .so files in subdirectories of lib (but not in lib itself)
    find "$LILITH_DIR/lib" -mindepth 2 -type f \( -name "*.so" -o -name "*.so.*" \) 2>/dev/null | while read -r lib_file; do
        local lib_name
        lib_name=$(basename "$lib_file")
        local symlink_target="$LILITH_DIR/lib/$lib_name"

        # Only create symlink if it doesn't already exist
        if [ ! -e "$symlink_target" ]; then
            # Calculate relative path manually
            local relative_path
            relative_path=$(echo "$lib_file" | sed "s|^$LILITH_DIR/lib/||")

            if ln -sf "$relative_path" "$symlink_target" 2>/dev/null; then
                : # Symlink created
            else
                print_warning "Failed to create symlink for: $lib_name"
            fi
        fi

        # For versioned libraries like libperl.so.5.40.2, also create symlinks for shorter versions
        if echo "$lib_name" | grep -q '\.so\.[0-9]'; then
            # Create symlink for major.minor version (e.g., libperl.so.5.40)
            local base_version
            base_version=$(echo "$lib_name" | sed 's/\(\.so\.[0-9]*\.[0-9]*\)\.[0-9]*/\1/')
            if [ "$base_version" != "$lib_name" ] && [ ! -e "$LILITH_DIR/lib/$base_version" ]; then
                local relative_path
                relative_path=$(echo "$lib_file" | sed "s|^$LILITH_DIR/lib/||")
                if ln -sf "$relative_path" "$LILITH_DIR/lib/$base_version" 2>/dev/null; then
                    : # Symlink created
                else
                    print_warning "Failed to create symlink for: $lib_name"
                fi
            fi

            # Create symlink for major version only (e.g., libperl.so.5)
            local major_version
            major_version=$(echo "$lib_name" | sed 's/\(\.so\.[0-9]*\)\.[0-9]*.*/\1/')
            if [ "$major_version" != "$lib_name" ] && [ "$major_version" != "$base_version" ] && [ ! -e "$LILITH_DIR/lib/$major_version" ]; then
                local relative_path
                relative_path=$(echo "$lib_file" | sed "s|^$LILITH_DIR/lib/||")
                if ln -sf "$relative_path" "$LILITH_DIR/lib/$major_version" 2>/dev/null; then
                    : # Symlink created
                else
                    print_warning "Failed to create symlink for: $lib_name"
                fi
            fi
        fi
    done
}

#
# Replace the content of a file, keeping its permissions
#
replace_file_content() {
    local file="$1"
    local new_content="$2"
    local result=0

    if [ -w "$file" ]; then
        cat "$new_content" >"$file" || result=1
    else
        # Packages often contain read-only scripts
        chmod u+w "$file" && cat "$new_content" >"$file" || result=1
        chmod u-w "$file"
    fi

    return $result
}

#
# Change /usr/local paths to ~/.lilith in script interpreters and pkg-config files
#
rewrite_package_paths() {
    local package_root="$1"
    local temp_file="$TEMP_DIR/extract_$$.rewrite"
    local file line interpreter escaped_dir

    # Script interpreters, e.g. "#! /usr/local/bin/perl"
    while IFS= read -r file; do
        # The pattern can also match a later line, so check the first one
        IFS= read -r line <"$file"
        [[ $line =~ ^#![[:blank:]]*/usr/local/([^[:blank:]]+) ]] || continue
        interpreter="${BASH_REMATCH[1]}"

        # Keep the system interpreter if Lilith does not provide its own
        if [ -e "/usr/local/$interpreter" ] &&
            [ ! -e "$LILITH_DIR/$interpreter" ] && [ ! -L "$LILITH_DIR/$interpreter" ] &&
            [ ! -e "$package_root/$interpreter" ] && [ ! -L "$package_root/$interpreter" ]; then
            continue
        fi

        {
            printf '#!%s/%s\n' "$LILITH_DIR" "${line#*/usr/local/}" &&
                tail -n +2 "$file"
        } >"$temp_file" && replace_file_content "$file" "$temp_file" || return 1
    done < <(find "$package_root" -type f -exec grep -lE '^#![[:blank:]]*/usr/local/' {} + 2>/dev/null)

    # pkg-config files, e.g. "prefix=/usr/local"
    escaped_dir=$(printf '%s\n' "$LILITH_DIR" | sed 's/[&|\\]/\\&/g')
    while IFS= read -r file; do
        # Work on bytes, because sed fails on files that are not valid in the current locale
        LC_ALL=C sed -e "s|/usr/local\([^A-Za-z0-9._-]\)|$escaped_dir\1|g" -e "s|/usr/local\$|$escaped_dir|" "$file" >"$temp_file" &&
            replace_file_content "$file" "$temp_file" || return 1
    done < <(find "$package_root" -type f -name '*.pc' 2>/dev/null)

    rm -f "$temp_file"
    return 0
}

#
# Create a directory (with its parents) like in another place, with the same permissions,
# because private directories must not become readable for other users
#
copy_directory() {
    local rest="$1/"
    local source_root="$2"
    local target_root="$3"
    local current="" mode

    while [ -n "$rest" ]; do
        current="$current/${rest%%/*}"
        rest="${rest#*/}"
        if [ ! -d "$target_root$current" ]; then
            mkdir "$target_root$current" || return 1
            if mode=$(stat -L -f %Lp "$source_root$current" 2>/dev/null); then
                chmod "$mode" "$target_root$current"
            fi
        fi
    done
    return 0
}

#
# Move the installed version of a package aside, so that it can be restored if the new one
# cannot be installed. Moving needs almost no disk space.
#
start_replacement() {
    local package_name="$1"
    local manifest_file="$MANIFESTS_DIR/${package_name}.manifest"

    if [ ! -f "$manifest_file" ]; then
        print_warning "No manifest found for $package_name, its old files cannot be removed or restored"
        return 0
    fi

    # The name is written last, because it marks the saved information as complete
    if ! { mkdir -p "$ROLLBACK_DIR/files" &&
        cp "$manifest_file" "$ROLLBACK_DIR/manifest" &&
        awk -F: -v pkg="$package_name" '($1 "") == pkg' "$INSTALLED_PACKAGES_FILE" >"$ROLLBACK_DIR/entry" &&
        echo "$package_name" >"$ROLLBACK_DIR/name"; }; then
        print_error "Failed to prepare replacing $package_name (check free space and quota)"
        STOP_UPDATES=1
        rm -rf "$ROLLBACK_DIR"
        return 1
    fi

    if ! run_file_step remove_package_files "$package_name" "$ROLLBACK_DIR/files"; then
        print_error "Failed to move old files of: $package_name"
        print_error "Reason: $STEP_ERROR"
        restore_replaced_package
        return 1
    fi

    # Dead symlinks stay for now, because other packages can have their own symlinks
    # to files of this package, which work again once the new version is copied
    rm -f "$manifest_file"
    return 0
}

#
# Delete the old version after the new one has been installed
#
finish_replacement() {
    if [ -d "$ROLLBACK_DIR" ]; then
        # Rename first, so that a partly deleted version is never restored
        rm -rf "$ROLLBACK_DIR.done"
        if mv "$ROLLBACK_DIR" "$ROLLBACK_DIR.done"; then
            rm -rf "$ROLLBACK_DIR.done"
        else
            # Without the name, the old version is not restored over the new one
            rm -f "$ROLLBACK_DIR/name"
            rm -rf "$ROLLBACK_DIR"
        fi
    fi
}

#
# Restore the version saved by start_replacement, if there is one
# It can be interrupted at any point and started again by the next Lilith command
#
restore_replaced_package() {
    local package_name manifest_file items item target entry
    local failed=0

    if [ ! -s "$ROLLBACK_DIR/name" ]; then
        rm -rf "$ROLLBACK_DIR"
        return 0
    fi

    package_name=$(cat "$ROLLBACK_DIR/name")
    manifest_file="$MANIFESTS_DIR/${package_name}.manifest"
    print_info "Restoring the previous version of: $package_name"

    # Remove files of the new version. The same manifest means that they are not there yet,
    # or that they have the same names and are overwritten below.
    if [ -f "$ROLLBACK_DIR/manifest" ] && [ -f "$manifest_file" ]; then
        if ! cmp -s "$manifest_file" "$ROLLBACK_DIR/manifest"; then
            remove_package_files "$package_name"
        fi
        # From now on, files with the names from this manifest are the restored ones
        rm -f "$manifest_file"
    fi

    # Get the whole list first, because the files are moved away from the searched directory
    items=$(find "$ROLLBACK_DIR/files" -mindepth 1 2>/dev/null)
    while IFS= read -r item; do
        [ -n "$item" ] || continue
        target="$LILITH_DIR/${item#"$ROLLBACK_DIR"/files/}"
        if [ -d "$item" ] && [ ! -L "$item" ]; then
            copy_directory "${item#"$ROLLBACK_DIR"/files/}" "$ROLLBACK_DIR/files" "$LILITH_DIR" || failed=1
        else
            # mv would follow a symlink to a directory
            if [ -L "$target" ]; then
                rm -f "$target"
            fi
            mv -f "$item" "$target" || failed=1
        fi
    done < <(printf '%s\n' "$items")

    entry=$(cat "$ROLLBACK_DIR/entry")
    if [ -n "$entry" ] && ! grep -qxF -- "$entry" "$INSTALLED_PACKAGES_FILE"; then
        set_installed_entry "$package_name" "$entry" || failed=1
    fi

    if [ $failed -eq 0 ] && [ -f "$ROLLBACK_DIR/manifest" ]; then
        mv -f "$ROLLBACK_DIR/manifest" "$manifest_file" || failed=1
    fi

    if [ $failed -ne 0 ]; then
        RESTORE_FAILED=1
        # Another update would overwrite the saved files
        STOP_UPDATES=1
        print_error "Could not restore $package_name. Its files are kept in $ROLLBACK_DIR"
        print_error "Free some space and run any Lilith command that changes packages to try again"
        return 1
    fi

    # Symlinks created for libraries of the new version are dead now
    create_library_symlinks

    finish_replacement
    print_warning "The previous version is installed again: $package_name"
    return 0
}

#
# Restore a package if an earlier Lilith process was killed while replacing it
#
recover_interrupted_replacement() {
    # Files left by killed processes. First, because it frees space that restoring may need.
    remove_extracted_files "${TEMP_DIR:?}"/extract_*
    rm -rf "$ROLLBACK_DIR.done"

    if [ -s "$ROLLBACK_DIR/name" ]; then
        print_warning "The last Lilith command was interrupted while replacing a package"
    fi
    restore_replaced_package
}

#
# Warn about files that will be overwritten, although they belong to other installed packages
# During an update these files are saved too, so that they can be restored if it fails
#
handle_file_conflicts() {
    local package_root="$1"
    local package_name="$2"
    local conflicts conflict path parent new_file old_file backup_path owner owners=""
    local count=0 examples="" updated_next=""

    # Lines with: owner, path (tab-separated)
    conflicts=$(awk '
        FILENAME == ARGV[1] {
            tab = index($0, "\t")
            path = substr($0, tab + 1)
            if (!(path in owners)) owners[path] = substr($0, 1, tab - 1)
            next
        }
        $0 in owners { print owners[$0] "\t" $0 }' \
        <(list_file_owners "$package_name") \
        <(cd "$package_root" && find . \( -type f -o -type l \) | sed 's|^\.|/usr/local|'))

    while IFS= read -r conflict; do
        [ -n "$conflict" ] || continue
        owner="${conflict%%$'\t'*}"
        path="${conflict#*$'\t'}"
        new_file="$package_root${path#/usr/local}"
        old_file="$LILITH_DIR${path#/usr/local}"

        # Save also the same files, because a failed copy can damage them
        if [ -s "$ROLLBACK_DIR/name" ] && { [ -L "$old_file" ] || [ -f "$old_file" ]; }; then
            backup_path="$ROLLBACK_DIR/files${path#/usr/local}"
            parent="${path#/usr/local/}"
            if [[ $parent == */* ]]; then
                copy_directory "${parent%/*}" "$LILITH_DIR" "$ROLLBACK_DIR/files" || return 1
            fi
            mv -f "$old_file" "$backup_path" || return 1
            old_file="$backup_path"
        fi

        # Nothing changes if the file is missing or the same
        if [ -L "$new_file" ] || [ -L "$old_file" ]; then
            if [ ! -L "$old_file" ] && [ ! -e "$old_file" ] || [ "$(readlink "$new_file")" = "$(readlink "$old_file")" ]; then
                continue
            fi
        elif [ ! -e "$old_file" ] || cmp -s "$new_file" "$old_file"; then
            continue
        fi

        if [[ " $updated_next " == *" $owner "* ]]; then
            continue
        fi
        if [[ " $owners " != *" $owner "* ]]; then
            # During an update, a file can move from an old version that is updated next
            if { [ $UPDATE_ALL -eq 1 ] || [[ " ${INSTALL_STACK:-} " == *" $owner "* ]]; } && is_package_outdated "$owner"; then
                updated_next="$updated_next $owner"
                # Saved in a file, because this runs in a subshell (see warn_about_taken_files)
                echo "$owner $package_name" >>"$TEMP_DIR/extract_$$.taken"
                continue
            fi
            owners="${owners:+$owners }$owner"
        fi

        count=$((count + 1))
        if [ $count -le 3 ]; then
            examples="$examples ${path#/usr/local/}"
        fi
        # Not a here-string, because it can need a temporary file, which fails on a full disk
    done < <(printf '%s\n' "$conflicts")

    if [ $count -gt 0 ]; then
        if [ $count -gt 3 ]; then
            examples="$examples and $((count - 3)) more"
        fi
        print_warning "$package_name overwrites files of other installed packages ($owners):$examples"
    fi
    return 0
}

#
# Warn about packages that were expected to be updated after another package took over
# their files (see handle_file_conflicts), but are still at the old version
#
warn_about_taken_files() {
    local taken_file="$TEMP_DIR/extract_$$.taken"
    local owner new_owner

    [ -f "$taken_file" ] || return 0
    while read -r owner new_owner; do
        # If the other package was not updated either, its update did not change the files
        if is_package_installed "$owner" && is_package_outdated "$owner" &&
            is_package_installed "$new_owner" && ! is_package_outdated "$new_owner"; then
            print_warning "$owner was not updated, but $new_owner has overwritten some of its files, so it may stop working"
        fi
    done <"$taken_file"
}

#
# Remove a package from the installed list after a failed update, if its old version had
# no manifest and could not be saved, so its files are lost
#
forget_unsaved_package() {
    if [ ! -s "$ROLLBACK_DIR/name" ] && is_package_installed "$1"; then
        remove_from_installed "$1"
        print_error "The old version could not be restored, install the package again: $1"
    fi
}

#
# Copy files to ~/.lilith, preserving directory structure
#
copy_package_files() {
    (cd "$1" && tar -cf - .) | (cd "$LILITH_DIR" && tar -xf -)
    [ "${PIPESTATUS[*]}" = "0 0" ]
}

#
# Save the manifest and copy the files of an extracted package to ~/.lilith
#
deploy_extracted_package() {
    local temp_extract="$1"
    local package_name="$2"
    local manifest_file="$MANIFESTS_DIR/${package_name}.manifest"
    local failed=0

    # Save the manifest file for future removal
    if [ -f "$temp_extract/+MANIFEST" ]; then
        run_file_step cp "$temp_extract/+MANIFEST" "$manifest_file" || failed=1
    fi

    if [ $failed -eq 0 ] && [ -d "$temp_extract/usr/local" ]; then
        # Some files may be unreadable even for the owner (e.g. mode 4111), and cannot be copied then
        chmod -R u+rX "$temp_extract/usr/local"
        # Files in read-only directories could not be updated or removed later
        find "$temp_extract/usr/local" -type d ! -perm -u+w -exec chmod u+w {} +
        run_file_step rewrite_package_paths "$temp_extract/usr/local" || failed=1
    fi

    if [ $failed -eq 0 ] && [ -d "$temp_extract/usr/local" ]; then
        run_file_step handle_file_conflicts "$temp_extract/usr/local" "$package_name" || failed=1
    fi

    # Move files from usr/local/* to ~/.lilith/*
    if [ $failed -eq 0 ] && [ -d "$temp_extract/usr/local" ]; then
        if run_file_step copy_package_files "$temp_extract/usr/local"; then
            # Create symlinks for shared libraries in subdirectories
            create_library_symlinks
        else
            failed=1
        fi
    fi

    if [ $failed -ne 0 ]; then
        print_error "Failed to copy files for: $package_name"
        print_error "Reason: $STEP_ERROR"
        # Do not leave a partially copied package behind
        if [ -f "$manifest_file" ]; then
            remove_package_files "$package_name"
            rm -f "$manifest_file"
            forget_unsaved_package "$package_name"
        fi
        return 1
    fi

    return 0
}

#
# Add a copied package to the installed list, which completes its installation
#
record_installed_package() {
    local package_fullname="$1"
    local package_name="$2"

    if add_to_installed "$package_fullname" "$package_name"; then
        finish_replacement
        return 0
    fi

    print_error "Failed to save the installation of: $package_name (check free space and quota)"
    STOP_UPDATES=1
    if [ -s "$ROLLBACK_DIR/name" ]; then
        restore_replaced_package
    else
        remove_package_files "$package_name"
        rm -f "$MANIFESTS_DIR/${package_name}.manifest"
        forget_unsaved_package "$package_name"
    fi
    return 1
}

#
# Download and extract a package, replacing the installed version if there is one
# Returns 2 if the download failed, so that the caller can retry it
#
install_package_file() {
    local package_name="$1"

    # Every package that depends on this one tries to update it, so do not download it again each time
    if [[ $TOO_BIG_PACKAGES == *" $package_name "* ]]; then
        print_error "Skipping $package_name, because there was not enough space for it"
        return 1
    fi

    # Get the actual package file path from the JSON
    local package_path
    package_path=$(parse_package_info "$package_name" "path")

    if [ -z "$package_path" ]; then
        print_error "Could not find package path for: $package_name"
        return 1
    fi

    # Extract filename from path
    local package_filename
    package_filename=$(basename "$package_path")

    # Build URL using the full package path from metadata
    local repo_base_url="${REPO_URL%/All}"
    # URL-encode the tilde character (~) which may appear in package filenames
    local encoded_path
    encoded_path=$(echo "$package_path" | sed 's/~/%7E/g')
    local package_url="${repo_base_url}/${encoded_path}"
    local temp_package="$TEMP_DIR/extract_$$.pkg"

    print_info "Downloading: $package_name ($package_filename)"

    if ! download_file "$temp_package" "$package_url" "$(parse_package_info "$package_name" "pkgsize")"; then
        print_warning "Failed to download: $package_filename from $package_url"
        print_warning "Reason: $DOWNLOAD_ERROR"
        if is_disk_full_error "$DOWNLOAD_ERROR"; then
            # Trying again cannot help, but smaller packages may still fit
            TOO_BIG_PACKAGES="$TOO_BIG_PACKAGES$package_name "
            return 1
        fi
        return 2
    fi

    print_info "Extracting: $package_name"

    # Create a temporary extraction directory
    local temp_extract="$TEMP_DIR/extract_$$"
    # Never mix in files left by an interrupted run that had the same process ID
    remove_extracted_files "$temp_extract"
    mkdir -p "$temp_extract"

    # Extract the package to temporary directory
    if ! extract_archive "$temp_package" "$temp_extract"; then
        print_error "Failed to extract: $package_filename"
        print_error "Reason: $(get_failure_reason "$EXTRACT_ERROR")"
        if is_disk_full_error "$EXTRACT_ERROR"; then
            TOO_BIG_PACKAGES="$TOO_BIG_PACKAGES$package_name "
        fi
        remove_extracted_files "$temp_extract"
        rm -f "$temp_package"
        return 1
    fi

    # Free the space now, because the old version is kept until the new one is copied
    rm -f "$temp_package"

    # When updating, remove the old version only now that the new one is ready
    if is_package_installed "$package_name"; then
        REPLACED_DEPS="$REPLACED_DEPS $(get_installed_deps "$package_name")"
        if ! start_replacement "$package_name"; then
            remove_extracted_files "$temp_extract"
            return 1
        fi
    fi

    local result=0
    deploy_extracted_package "$temp_extract" "$package_name" || result=1

    # Clean up
    remove_extracted_files "$temp_extract"

    if [ $result -ne 0 ]; then
        restore_replaced_package
    fi
    return $result
}

#
# Install a package from local .pkg file
#
install_local_package_file() {
    local pkg_file="$1"
    local force="$2"

    if [ ! -f "$pkg_file" ]; then
        print_error "Package file not found: $pkg_file"
        return 1
    fi

    # Verify it's a .pkg file
    if ! echo "$pkg_file" | grep -q '\.pkg$'; then
        print_error "File must have .pkg extension: $pkg_file"
        return 1
    fi

    print_info "Installing from local file: $pkg_file"

    # Create a temporary extraction directory
    local temp_extract="$TEMP_DIR/extract_$$"
    # Never mix in files left by an interrupted run that had the same process ID
    remove_extracted_files "$temp_extract"
    mkdir -p "$temp_extract"

    # Extract the package to temporary directory
    if ! extract_archive "$pkg_file" "$temp_extract"; then
        print_error "Failed to extract: $pkg_file"
        print_error "Reason: $(get_failure_reason "$EXTRACT_ERROR")"
        remove_extracted_files "$temp_extract"
        return 1
    fi

    local package_name=""

    # Try to get package name from manifest first
    if [ -f "$temp_extract/+MANIFEST" ]; then
        package_name=$(jq -r '.name // empty' "$temp_extract/+MANIFEST" 2>/dev/null)
        if [ -n "$package_name" ]; then
            print_info "Detected package name from manifest: $package_name"
        fi
    fi

    # If no manifest or no name in manifest, extract from filename
    if [ -z "$package_name" ]; then
        local filename
        filename=$(basename "$pkg_file" .pkg)
        # Remove version information (everything after last dash followed by digit)
        package_name=$(echo "$filename" | sed 's/-[0-9].*$//')
        if [ -n "$package_name" ]; then
            print_info "Detected package name from filename: $package_name"
        fi
    fi

    if [ -z "$package_name" ]; then
        print_error "Could not determine package name from manifest or filename"
        remove_extracted_files "$temp_extract"
        return 1
    fi

    # Check if package is already installed
    if is_package_installed "$package_name"; then
        if [ "$force" -eq 1 ]; then
            print_warning "Package already installed: $package_name (forcing reinstall)"
            # Replace only the main package files (not dependencies)
            if ! start_replacement "$package_name"; then
                remove_extracted_files "$temp_extract"
                return 1
            fi
        else
            print_warning "Package already installed: $package_name (use --force to reinstall)"
            remove_extracted_files "$temp_extract"
            return 0
        fi
    fi

    print_info "Extracting: $package_name"

    if ! deploy_extracted_package "$temp_extract" "$package_name"; then
        remove_extracted_files "$temp_extract"
        restore_replaced_package
        return 1
    fi

    # Clean up
    remove_extracted_files "$temp_extract"

    # Get package info from manifest for installed packages list
    local package_fullname="$package_name"
    local manifest_file="$MANIFESTS_DIR/${package_name}.manifest"
    if [ -f "$manifest_file" ]; then
        local manifest_name
        manifest_name=$(jq -r '.name // empty' "$manifest_file" 2>/dev/null)
        if [ -n "$manifest_name" ]; then
            package_fullname="$manifest_name"
        fi
    fi

    record_installed_package "$package_fullname" "$package_name" || return 1
    rm -f "$MANIFESTS_DIR/${package_name}.auto"

    print_success "Successfully installed from local file: $package_name"
    return 0
}

#
# Install a package from local .pkg file (command interface)
#
cmd_install_local() {
    local pkg_file=""
    local force=0

    # Parse arguments
    while [ $# -gt 0 ]; do
        case "$1" in
        --force)
            force=1
            ;;
        -h | --help)
            print_info "Usage: lilith install-local [options] <package_file.pkg>"
            print_info "Install a package from a local .pkg archive file."
            print_info "Options:"
            print_info "  --force          Force reinstall if package is already installed"
            print_info "  -h, --help       Show this help message"

            return 0
            ;;
        -*)
            print_error "Unknown option: $1"
            return 1
            ;;
        *)
            pkg_file="$1"
            ;;
        esac
        shift
    done

    if [ -z "$pkg_file" ]; then
        print_error "Package file required"
        print_info "Usage: lilith install-local [options] <package_file.pkg>"
        print_info "Use 'lilith install-local --help' for more information"
        return 1
    fi

    if ! init_lilith_dir; then
        return 1
    fi

    # Install the package from local file
    if ! install_local_package_file "$pkg_file" "$force"; then
        return 1
    fi

    return 0
}

#
# Install missing dependencies of a package
#
install_dependencies() {
    local package_name="$1"
    local skip_system="$2"
    local upgrade="$3"
    local deps dep

    deps=$(parse_package_info "$package_name" "deps")
    if [ -z "$deps" ]; then
        return 0
    fi

    print_info "Installing dependencies..."
    for dep in $deps; do
        # Check if already installed in lilith
        if is_package_installed "$dep"; then
            if ! is_package_outdated "$dep"; then
                continue
            fi
            # When updating one package, only refresh dependencies that no other package uses
            if [ "$upgrade" -eq 0 ] ||
                { [ $UPDATE_ALL -eq 0 ] && is_package_required "$dep" "$INSTALL_STACK $UPDATE_SCOPE" >/dev/null; }; then
                if [[ $OUTDATED_DEPS != *" $dep "* ]]; then
                    print_warning "Keeping an old version of $dep, but $package_name may need the current one (if it does not work, run 'lilith update --all')"
                    OUTDATED_DEPS="$OUTDATED_DEPS$dep "
                fi
                continue
            fi
        # Check if exists in system (unless --full-deps is specified)
        elif [ "$skip_system" -eq 1 ] && is_package_in_system "$dep"; then
            print_success "System package found for dependency: $dep (skipping)"
            continue
        fi

        print_info "Installing dependency: $dep"
        # Pass flags to recursive call
        local install_args=(--as-dep)
        if [ "$skip_system" -eq 0 ]; then
            install_args+=(--full-deps)
        fi
        if [ "$upgrade" -eq 1 ]; then
            install_args+=(--upgrade)
        fi
        # Dependencies always install their own dependencies
        if ! INSTALL_STACK="$INSTALL_STACK" cmd_install "${install_args[@]}" "$dep"; then
            print_error "Failed to install dependency: $dep"
            return 1
        fi
    done

    return 0
}

#
# Install a package and its dependencies
#
cmd_install() {
    local skip_system=1 # Default to skipping system packages
    local no_deps=0
    local as_dep=0  # Internal: package is installed as a dependency
    local upgrade=0 # Internal: replace an already installed version
    local package_name=""

    # Initialize INSTALL_STACK if not set (for loop prevention)
    if [ -z "${INSTALL_STACK+x}" ]; then
        INSTALL_STACK=""
    fi

    # Parse arguments
    while [ $# -gt 0 ]; do
        case "$1" in
        --full-deps)
            skip_system=0
            ;;
        --no-deps)
            no_deps=1
            ;;
        --as-dep)
            as_dep=1
            ;;
        --upgrade)
            upgrade=1
            ;;
        -h | --help)
            print_info "Usage: lilith install [options] <package_name>"
            print_info "Options:"
            print_info "  --full-deps      Install all dependencies, even if they exist in system"
            print_info "  --no-deps        Install only the requested package, skip dependencies"
            print_info "  -h, --help       Show this help message"
            print_info "By default, skips packages that already exist in the system."
            return 0
            ;;
        -*)
            print_error "Unknown option: $1"
            return 1
            ;;
        *)
            package_name="$1"
            ;;
        esac
        shift
    done

    if [ -z "$package_name" ]; then
        print_error "Package name required"
        print_info "Usage: lilith install [options] <package_name>"
        print_info "Use 'lilith install --help' for more information"
        return 1
    fi

    # Check for circular dependencies
    case " $INSTALL_STACK " in
    *" $package_name "*)
        print_warning "Circular dependency detected for: $package_name (skipping)"
        return 0
        ;;
    esac

    # Add to install stack
    INSTALL_STACK="$INSTALL_STACK $package_name"

    if ! init_lilith_dir; then
        return 1
    fi

    if ! get_abi_and_repo_url; then
        return 1
    fi

    if ! refresh_old_packagesite; then
        return 1
    fi

    local package_fullname
    package_fullname=$(find_package_fullname "$package_name")

    if [ -z "$package_fullname" ]; then
        print_error "Package not found: $package_name"
        return 1
    fi

    # Packages with this marker may be auto-removed once nothing depends on them
    local auto_marker="$MANIFESTS_DIR/${package_name}.auto"
    local was_installed=0

    if is_package_installed "$package_name"; then
        was_installed=1
        if [ $upgrade -eq 0 ]; then
            if [ $as_dep -eq 0 ]; then
                # Explicitly requested now, so keep it when its dependents are removed
                rm -f "$auto_marker"
            fi
            print_warning "Package already installed: $package_name"
            return 0
        fi
    fi

    print_info "Installing package: $package_name ($package_fullname)"

    # Get and install dependencies first (unless --no-deps is specified)
    if [ $no_deps -eq 0 ]; then
        local metadata_before=$METADATA_UPDATED
        install_dependencies "$package_name" $skip_system $upgrade || return 1
        # A failed download of a dependency refreshes the metadata, and the version
        # of this package that is there now may need other dependencies
        if [ "$METADATA_UPDATED" -ne "$metadata_before" ]; then
            install_dependencies "$package_name" $skip_system $upgrade || return 1
        fi
    else
        print_info "Skipping dependencies (--no-deps specified)"
    fi

    # Install the main package
    local install_status=0
    install_package_file "$package_name" || install_status=$?

    # The repository may have replaced the package, so retry once with current metadata
    if [ $install_status -eq 2 ]; then
        print_info "Retrying download: $package_name"
        if [ $METADATA_UPDATED -eq 0 ]; then
            update_packagesite || return 1
            if [ -z "$(find_package_fullname "$package_name")" ]; then
                print_error "Package is no longer available in the repository: $package_name"
                return 1
            fi
            # The new version may need other dependencies
            if [ $no_deps -eq 0 ]; then
                install_dependencies "$package_name" $skip_system $upgrade || return 1
            fi
        fi
        install_status=0
        install_package_file "$package_name" || install_status=$?
    fi

    if [ $install_status -ne 0 ]; then
        print_error "Failed to install: $package_name"
        return 1
    fi

    record_installed_package "$package_fullname" "$package_name" || return 1

    if [ $was_installed -eq 0 ]; then
        if [ $as_dep -eq 1 ]; then
            touch "$auto_marker"
        else
            rm -f "$auto_marker"
        fi
    fi

    print_success "Successfully installed: $package_name"

    return 0
}

#
# List installed packages that differ from the repository
#
cmd_outdated() {
    if [ $# -gt 0 ]; then
        print_info "Usage: lilith outdated"
        print_info "List installed packages that have a newer version in the repository."
        case "$1" in
        -h | --help) return 0 ;;
        *) return 1 ;;
        esac
    fi

    if ! init_lilith_dir; then
        return 1
    fi

    if [ ! -s "$INSTALLED_PACKAGES_FILE" ]; then
        print_info "No packages installed"
        return 0
    fi

    if ! get_abi_and_repo_url; then
        return 1
    fi

    if ! update_packagesite; then
        if [ ! -s "$PACKAGESITE_FILE" ]; then
            return 1
        fi
        print_warning "Could not refresh package metadata, using the old one"
        ensure_package_index || return 1
    fi

    local changes
    if ! changes=$(list_version_changes); then
        print_error "Failed to compare installed packages with the repository"
        return 1
    fi

    print_info ""
    if grep -q '^outdated' <<<"$changes"; then
        awk -F'\t' '
            BEGIN {
                printf "%-30s %-20s %s\n", "Package", "Installed", "Available"
                printf "%-30s %-20s %s\n", "-------", "---------", "---------"
            }
            $1 == "outdated" { printf "%-30s %-20s %s\n", $2, $3, $4 }' <<<"$changes"
        print_info ""
        print_info "Run 'lilith update <package>' or 'lilith update --all' to update"
    else
        print_success "No updates available"
    fi
    print_skipped_updates "$changes"

    return 0
}

#
# Show installed packages that cannot be updated (takes the output of list_version_changes)
#
print_skipped_updates() {
    local status name installed available

    while IFS=$'\t' read -r status name installed available; do
        case "$status" in
        newer) print_warning "Installed version is newer than in the repository: $name ($installed, repository has $available)" ;;
        missing) print_warning "Not in the repository, cannot be updated: $name ($installed)" ;;
        esac
    done <<<"$1"
}

#
# Update all installed packages
#
update_all_packages() {
    local changes status name installed available dep
    local updated=" " failed="" stopped=0

    if ! changes=$(list_version_changes); then
        print_error "Failed to compare installed packages with the repository"
        return 1
    fi

    if ! grep -q '^outdated' <<<"$changes"; then
        print_success "All packages are up to date"
        print_skipped_updates "$changes"
        return 0
    fi

    UPDATE_ALL=1
    # Read the list from another descriptor, so that commands inside the loop cannot consume it
    while IFS=$'\t' read -r status name installed available <&3; do
        [ "$status" = "outdated" ] || continue

        # It may be already updated as a dependency of another package
        if is_package_outdated "$name"; then
            print_info "Updating $name: $installed -> $available"
            # An empty stack, because every package here is a separate installation
            if ! INSTALL_STACK="" cmd_install --upgrade "$name"; then
                failed="$failed $name"
                # The same problem would affect the other packages too
                if [ $STOP_UPDATES -eq 1 ]; then
                    stopped=1
                    break
                fi
                continue
            fi
        fi
        updated="$updated$name "
    done 3<<<"$changes"

    # Keep everything when updating stopped, because it can be continued later
    if [ $stopped -eq 0 ]; then
        remove_orphaned_deps "$(tr ' ' '\n' <<<"$REPLACED_DEPS" | sort -u)" 1
        remove_dead_symlinks
    fi

    # Packages left at an old version may not work with updated libraries
    while IFS=$'\t' read -r status name installed available <&3; do
        if [ -z "$status" ] || [[ $updated == *" $name "* ]] || ! is_package_installed "$name"; then
            continue
        fi
        if [ "$status" != "outdated" ]; then
            print_skipped_updates "$status"$'\t'"$name"$'\t'"$installed"$'\t'"$available"
        fi
        for dep in $(get_installed_deps "$name"); do
            if [[ $updated == *" $dep "* ]]; then
                print_warning "$name was not updated, but it uses the updated package $dep and may stop working"
            fi
        done
    done 3<<<"$changes"
    warn_about_taken_files

    if [ $stopped -eq 1 ]; then
        print_error "Stopped updating, because files could not be saved. Free some space and run 'lilith update --all' again"
        return 1
    fi

    if [ -n "$failed" ]; then
        print_error "Failed to update:$failed"
        return 1
    fi

    print_success "All packages updated"
    return 0
}

#
# Update a package
#
cmd_update() {
    local package_name=""
    local all=0

    # Parse arguments
    while [ $# -gt 0 ]; do
        case "$1" in
        -a | --all)
            all=1
            ;;
        -h | --help)
            print_info "Usage: lilith update <package_name>"
            print_info "       lilith update --all"
            print_info "Options:"
            print_info "  -a, --all    Update all installed packages"
            print_info "  -h, --help   Show this help message"
            return 0
            ;;
        -*)
            print_error "Unknown option: $1"
            return 1
            ;;
        *)
            if [ -n "$package_name" ]; then
                print_error "Only one package can be given (use --all to update all packages)"
                return 1
            fi
            package_name="$1"
            ;;
        esac
        shift
    done

    if [ $all -eq 1 ] && [ -n "$package_name" ]; then
        print_error "Use either --all or a package name"
        return 1
    fi

    if [ $all -eq 0 ] && [ -z "$package_name" ]; then
        print_error "Package name required"
        print_info "Usage: lilith update <package_name>"
        print_info "       lilith update --all"
        return 1
    fi

    if [ $all -eq 1 ]; then
        if ! init_lilith_dir; then
            return 1
        fi
        if [ ! -s "$INSTALLED_PACKAGES_FILE" ]; then
            print_info "No packages installed"
            return 0
        fi
        if ! get_abi_and_repo_url || ! update_packagesite; then
            return 1
        fi
        update_all_packages
        return $?
    fi

    if ! init_lilith_dir; then
        return 1
    fi

    if ! is_package_installed "$package_name"; then
        print_error "Package not installed: $package_name"
        return 1
    fi

    if ! get_abi_and_repo_url; then
        return 1
    fi

    if ! update_packagesite; then
        return 1
    fi

    local current_version new_version
    current_version=$(get_installed_version "$package_name")
    new_version=$(parse_package_info "$package_name" "version")

    if [ -z "$new_version" ]; then
        print_error "Package is no longer available in the repository: $package_name"
        return 1
    fi

    if [ "$current_version" = "$new_version" ]; then
        print_info "Package is already up to date: $package_name"
        return 0
    fi

    print_info "Updating $package_name: $current_version -> $new_version"

    UPDATE_SCOPE=$(get_update_scope "$package_name")

    # The old version is replaced only after the new one has been downloaded
    if ! cmd_install --upgrade "$package_name"; then
        print_error "Failed to install new version"
        warn_about_taken_files
        return 1
    fi

    # The new versions may not need some of the old dependencies anymore
    remove_orphaned_deps "$REPLACED_DEPS" 1
    remove_dead_symlinks

    # Packages linked with an older version of a library may stop working
    local dependent dependents=""
    while dependent=$(is_package_required "$package_name" "$dependents"); do
        dependents="${dependents:+$dependents }$dependent"
    done
    if [ -n "$dependents" ]; then
        print_warning "These packages use $package_name and may also need 'lilith update': $dependents"
    fi

    print_success "Successfully updated: $package_name"
    return 0
}

#
# Check if a package is required by other installed packages
# The optional second argument is a space-separated list of packages to ignore
#
is_package_required() {
    local package_name="$1"
    local ignored=" ${2:-} "
    local manifest

    # Check all manifest files for dependencies
    for manifest in "$MANIFESTS_DIR"/*.manifest; do
        if [ -f "$manifest" ]; then
            local manifest_pkg
            manifest_pkg=$(basename "$manifest" .manifest)
            if [ "$manifest_pkg" != "$package_name" ] && [[ $ignored != *" $manifest_pkg "* ]]; then
                # Check if this package is in the dependencies
                if jq -e --arg dep "$package_name" '.deps | has($dep)' "$manifest" >/dev/null 2>&1; then
                    echo "$manifest_pkg"
                    return 0
                fi
            fi
        fi
    done
    return 1
}

#
# Get dependencies of an installed package from its manifest (space-separated)
#
get_installed_deps() {
    local manifest_file="$MANIFESTS_DIR/$1.manifest"

    if [ -f "$manifest_file" ]; then
        jq -r '.deps // {} | keys[]' "$manifest_file" 2>/dev/null | tr '\n' ' '
    fi
}

#
# Print a package and its installed dependencies (also indirect) that are used only by
# each other, so they can be updated together without affecting other packages
#
get_update_scope() {
    jq -nr --arg pkg "$1" '
        def grow($deps):
            . as $scope |
            ([$deps[$scope[]] // [] | .[]] | unique | map(select($deps[.])) - $scope |
                map(. as $dep | select(all($deps | to_entries[];
                    (.key as $user | $scope | index($user)) or (.value | index($dep) | not))))) as $new |
            if $new == [] then $scope else $scope + $new | grow($deps) end;
        ([inputs | {key: .name, value: (.deps // {} | keys)}] | from_entries) as $deps |
        [$pkg] | grow($deps) | join(" ")' "$MANIFESTS_DIR"/*.manifest 2>/dev/null || echo "$1"
}

#
# Remove the given dependencies (space-separated) that no installed package requires
#
remove_orphaned_deps() {
    local deps_to_check="$1"
    local auto_remove="$2"
    local dep

    for dep in $deps_to_check; do
        if is_package_installed "$dep" && ! is_package_required "$dep" >/dev/null 2>&1; then
            # Package is not required by others, safe to remove unless installed explicitly
            if [ "$auto_remove" -eq 1 ] && [ -f "$MANIFESTS_DIR/${dep}.auto" ]; then
                print_info "Auto-removing orphaned dependency: $dep"
                # Pass --no-cleanup to prevent recursive symlink cleanup
                cmd_remove --no-cleanup "$dep"
            else
                print_info "Dependency no longer required: $dep (use 'lilith remove $dep' to remove)"
            fi
        fi
    done
}

#
# Decode paths from manifests, where pkg writes "%" and bytes outside of ASCII as %xx
#
decode_manifest_paths() {
    # LC_ALL=C, because %c has to print single bytes
    LC_ALL=C awk '
        BEGIN { for (i = 1; i < 256; i++) code[sprintf("%02x", i)] = i }
        {
            decoded = ""
            while (match($0, /%[0-9A-Fa-f][0-9A-Fa-f]/)) {
                decoded = decoded substr($0, 1, RSTART - 1) sprintf("%c", code[tolower(substr($0, RSTART + 1, 2))])
                $0 = substr($0, RSTART + 3)
            }
            print decoded $0
        }'
}

#
# List files of all installed packages except the given one, as lines with: package, path (tab-separated)
#
list_file_owners() {
    find "$MANIFESTS_DIR" -type f -name '*.manifest' ! -name "$1.manifest" \
        -exec jq -r '(input_filename | split("/") | last | rtrimstr(".manifest")) as $owner |
            .files | if type == "array" then .[].key else objects | keys[] end | "\($owner)\t\(.)"' {} + 2>/dev/null |
        decode_manifest_paths
}

#
# List files of all installed packages except the given one
#
list_files_of_other_packages() {
    find "$MANIFESTS_DIR" -type f -name '*.manifest' ! -name "$1.manifest" \
        -exec jq -r '.files | if type == "array" then .[].key else objects | keys[] end' {} + 2>/dev/null |
        decode_manifest_paths
}

#
# Remove package files using manifest
# If a backup directory is given, files are moved there instead, and any failure stops it
#
remove_package_files() {
    local package_name="$1"
    local backup_dir="${2:-}"
    local manifest_file="$MANIFESTS_DIR/${package_name}.manifest"
    local file_path

    if [ ! -f "$manifest_file" ]; then
        print_warning "No manifest found for $package_name, cannot remove files"
        return 1
    fi

    print_info "Removing files for package: $package_name"

    # Remove files and directories from the manifest (deepest paths first), except files
    # that another package has taken over (e.g. libraries moved to a new package)
    while read -r file_path; do
        # Only files from /usr/local are installed, never touch anything outside of ~/.lilith
        case "$file_path" in
        */../* | */..) continue ;;
        /usr/local/*) ;;
        *) continue ;;
        esac

        # Convert /usr/local path to ~/.lilith path
        local lilith_path="$LILITH_DIR${file_path#/usr/local}"

        local relative_path="${file_path#/usr/local/}"
        local backup_path="$backup_dir/$relative_path"

        # Check for symlinks separately, their target may already be removed
        if [ -L "$lilith_path" ] || [ -f "$lilith_path" ]; then
            if [ -n "$backup_dir" ]; then
                if [ ! -d "${backup_path%/*}" ]; then
                    copy_directory "${relative_path%/*}" "$LILITH_DIR" "$backup_dir" || return 1
                fi
                mv -f "$lilith_path" "$backup_path" || return 1
            else
                rm -f "$lilith_path" 2>/dev/null
            fi
        elif [ -d "$lilith_path" ]; then
            if [ -n "$backup_dir" ]; then
                copy_directory "$relative_path" "$LILITH_DIR" "$backup_dir" || return 1
            fi
            # Only remove directory if it's empty
            rmdir "$lilith_path" 2>/dev/null || true
        fi

        # Remove parent directories that became empty
        local parent="${lilith_path%/*}"
        while [[ $parent == "$LILITH_DIR"/* ]] && rmdir "$parent" 2>/dev/null; do
            parent="${parent%/*}"
        done
    done < <(jq -r '[(.files, .directories) | if type == "array" then .[].key else objects | keys[] end] | sort | reverse[]' "$manifest_file" 2>/dev/null |
        decode_manifest_paths |
        awk 'FILENAME == ARGV[1] { kept[$0]; next } !($0 in kept)' <(list_files_of_other_packages "$package_name") -)

    return 0
}

#
# Remove a package
#
cmd_remove() {
    local package_name="$1"
    local force=0
    local auto_remove=1      # Default to auto-removing orphaned dependencies
    local cleanup_symlinks=1 # Default to cleaning up symlinks

    # Parse arguments
    while [ $# -gt 0 ]; do
        case "$1" in
        --force)
            force=1
            ;;
        --no-auto-remove)
            auto_remove=0
            ;;
        --no-cleanup)
            cleanup_symlinks=0
            ;;
        -h | --help)
            print_info "Usage: lilith remove [options] <package_name>"
            print_info "Options:"
            print_info "  --force           Remove package even if required by other packages"
            print_info "  --no-auto-remove  Don't automatically remove orphaned dependencies"
            print_info "  -h, --help        Show this help message"
            print_info "By default, orphaned dependencies are automatically removed."
            return 0
            ;;
        -*)
            print_error "Unknown option: $1"
            return 1
            ;;
        *)
            package_name="$1"
            ;;
        esac
        shift
    done

    if [ -z "$package_name" ]; then
        print_error "Package name required"
        print_info "Usage: lilith remove [options] <package_name>"
        print_info "Use 'lilith remove --help' for more information"
        return 1
    fi

    if ! is_package_installed "$package_name"; then
        print_error "Package not installed: $package_name"
        return 1
    fi

    # Check if package is required by others
    if [ $force -eq 0 ]; then
        local required_by
        required_by=$(is_package_required "$package_name")
        if [ $? -eq 0 ]; then
            print_error "Package $package_name is required by: $required_by"
            print_info "Use --force to remove anyway, or remove the dependent package first"
            return 1
        fi
    fi

    print_info "Removing package: $package_name"

    # Save dependencies before removing manifest
    local deps_to_check
    deps_to_check=$(get_installed_deps "$package_name")

    # Remove package files
    if ! remove_package_files "$package_name"; then
        print_warning "Failed to remove some files for: $package_name"
    fi

    # Remove from installed list
    remove_from_installed "$package_name"

    # Remove manifest file
    rm -f "$MANIFESTS_DIR/${package_name}.manifest" "$MANIFESTS_DIR/${package_name}.auto"

    print_success "Successfully removed package: $package_name"

    # Check for orphaned dependencies and remove them if auto_remove is enabled
    print_info "Checking for orphaned dependencies..."
    remove_orphaned_deps "$deps_to_check" "$auto_remove"

    # Clean up any dead symlinks that may have been left behind (only for top-level calls)
    if [ $cleanup_symlinks -eq 1 ]; then
        print_info "Cleaning up dead symlinks..."
        remove_dead_symlinks
    fi

    return 0
}

#
# Show detailed information about a package
#
cmd_info() {
    local package_name="$1"

    if [ -z "$package_name" ]; then
        print_error "Package name required"
        print_info "Usage: lilith info <package_name>"
        return 1
    fi

    if ! init_lilith_dir; then
        return 1
    fi

    if ! get_abi_and_repo_url; then
        return 1
    fi

    # Check if metadata exists, if not suggest updating
    if [ ! -f "$PACKAGESITE_FILE" ]; then
        print_error "Package metadata not found. Please run: lilith update-metadata"
        return 1
    fi

    # Find package info using jq - exact match only
    local package_info
    package_info=$(jq -r --arg pkg "$package_name" '
        select(.name == $pkg) | 
        "Name: \(.name)
Version: \(.version // "N/A")
Comment: \(.comment // "No description")
Maintainer: \(.maintainer // "N/A")
WWW: \(.www // "N/A")
Arch: \(.arch // "N/A")
Origin: \(.origin // "N/A")
Categories: \(.categories // [] | join(", "))
License: \(.licenselogic // "N/A") \(.licenses // [] | join(", "))
Package Size: \(.pkgsize // "N/A") bytes
Installed Size: \(.flatsize // "N/A") bytes
Dependencies: \(.deps // {} | keys | join(", "))
---"' "$PACKAGESITE_FILE")

    if [ -z "$package_info" ]; then
        print_error "Package not found: $package_name"
        print_info "Try searching with: lilith search $package_name"
        return 1
    fi

    print_info "Package Information:"
    print_info ""
    echo "$package_info"

    return 0
}

#
# Search for packages
#
cmd_search() {
    local search_all=0
    local query=""

    # Parse arguments
    while [ $# -gt 0 ]; do
        case "$1" in
        -a | --all)
            search_all=1
            ;;
        -h | --help)
            print_info "Usage: lilith search [options] <query>"
            print_info "Options:"
            print_info "  -a, --all    Search in package names and descriptions"
            print_info "  -h, --help   Show this help message"
            print_info "By default, searches only in package names."
            return 0
            ;;
        -*)
            print_error "Unknown option: $1"
            return 1
            ;;
        *)
            query="$1"
            ;;
        esac
        shift
    done

    if [ -z "$query" ]; then
        print_error "Search query required"
        print_info "Usage: lilith search [options] <query>"
        print_info "Use 'lilith search --help' for more information"
        return 1
    fi

    if ! init_lilith_dir; then
        return 1
    fi

    if ! get_abi_and_repo_url; then
        return 1
    fi

    # Check if metadata exists, if not suggest updating
    if [ ! -f "$PACKAGESITE_FILE" ]; then
        print_error "Package metadata not found. Please run: lilith update-metadata"
        return 1
    fi

    if [ $search_all -eq 1 ]; then
        print_info "Searching for '$query' in package names and descriptions..."
    else
        print_info "Searching for '$query' in package names only..."
    fi
    print_info ""

    # Search in JSON format using jq
    # The query is plain text, not a regex, because names can contain characters like "+"
    local results
    if ! results=$(jq -r --arg query "$query" --argjson all "$search_all" \
        '($query | ascii_downcase) as $q |
         select((.name | ascii_downcase | contains($q)) or
                ($all == 1 and (.comment // "" | ascii_downcase | contains($q)))) |
         "\(.name)|\(.version // "N/A")|\(.comment // "No description")"' "$PACKAGESITE_FILE"); then
        print_error "Failed to search package metadata. Try: lilith update-metadata"
        return 1
    fi

    if [ -n "$results" ]; then
        printf "%-30s %-15s %s\n" "Package" "Version" "Description"
        printf "%-30s %-15s %s\n" "-------" "-------" "-----------"
        echo "$results" | while IFS='|' read -r name version comment; do
            printf "%-30s %-15s %s\n" "$name" "$version" "$comment"
        done
    else
        print_info "No packages found matching: $query"
    fi

    return 0
}

#
# List installed packages
#
cmd_list() {
    if [ ! -f "$INSTALLED_PACKAGES_FILE" ]; then
        print_info "No packages installed"
        return 0
    fi

    if [ ! -s "$INSTALLED_PACKAGES_FILE" ]; then
        print_info "No packages installed"
        return 0
    fi

    print_info "Installed packages:"
    print_info ""

    # New format with version, description, and origin
    printf "%-25s %-15s %-40s %s\n" "Package" "Version" "Description" "Origin"
    printf "%-25s %-15s %-40s %s\n" "-------" "-------" "-----------" "------"
    awk -F: '{ 
        # The description may contain colons, so take everything between version and origin
        desc = $3; for (i = 4; i < NF; i++) desc = desc ":" $i
        if (length(desc) > 38) desc = substr(desc, 1, 35) "..."
        printf "%-25s %-15s %-40s %s\n", $1, $2, desc, $NF 
    }' "$INSTALLED_PACKAGES_FILE"

    return 0
}

#
# Update package metadata
#
cmd_update_metadata() {
    if ! init_lilith_dir; then
        return 1
    fi

    if ! get_abi_and_repo_url; then
        return 1
    fi

    if ! update_packagesite; then
        return 1
    fi

    return 0
}

#
# Show help
#
cmd_help() {
    cat <<'EOF'
Lilith: Devil's Package Manager
A self-contained package manager for regular users without root privileges

USAGE:
    lilith <command> [arguments]

COMMANDS:
    install [options] <package>   Install a package and its dependencies
                                  Options: --full-deps (install all dependencies)
                                           --no-deps (skip dependencies)
    install-local [options] <file> Install a package from a local .pkg file
                                  Options: --force (force reinstall if already installed)
    update <package>              Update a package to the latest version
                                  Options: -a/--all (update all packages, without a name)
    outdated                      List installed packages that can be updated
    remove [options] <package>    Remove a package from the system
                                  Options: --force (remove even if required by others)
                                           --no-auto-remove (keep orphaned dependencies)
    search [options] <query>      Search for packages matching the query
                                  Options: -a/--all (search names and descriptions)
    info <package>                Show detailed information about a package
    list                          List all installed packages
    update-metadata               Update package repository metadata
    fix-symlinks                  Create symlinks for libraries in subdirectories
    help                          Show this help message

ENVIRONMENT:
    After installing packages, you may need to update your environment:

    For devil users, add to ~/.bash_profile:
        export PATH="$HOME/.lilith/bin:$HOME/.lilith/sbin:$PATH"
        export LD_LIBRARY_PATH="$HOME/.lilith/lib:$LD_LIBRARY_PATH"
        export MANPATH="$HOME/.lilith/share/man:$MANPATH"
        export C_INCLUDE_PATH="$HOME/.lilith/include${C_INCLUDE_PATH:+:$C_INCLUDE_PATH}"
        export CPLUS_INCLUDE_PATH="$HOME/.lilith/include${CPLUS_INCLUDE_PATH:+:$CPLUS_INCLUDE_PATH}"
        export PKG_CONFIG_PATH="$HOME/.lilith/lib/pkgconfig:$HOME/.lilith/libdata/pkgconfig:$PKG_CONFIG_PATH"
EOF
}

#
# Remove dead symlinks from lib directory
#
remove_dead_symlinks() {
    if [ ! -d "$LILITH_DIR/lib" ]; then
        return 0
    fi

    # Find all symlinks in lib directory and check if they're broken
    find "$LILITH_DIR/lib" -maxdepth 1 -type l 2>/dev/null | while read -r symlink; do
        if [ ! -e "$symlink" ]; then
            local symlink_name
            symlink_name=$(basename "$symlink")
            if rm -f "$symlink" 2>/dev/null; then
                : # Removed dead symlink
            else
                print_warning "Failed to remove dead symlink: $symlink_name"
            fi
        fi
    done
}

#
# Fix symlinks for all installed packages
#
cmd_fix_symlinks() {
    if ! init_lilith_dir; then
        return 1
    fi

    print_info "Cleaning up dead symlinks..."
    remove_dead_symlinks

    print_info "Creating symlinks for all installed packages..."
    create_library_symlinks
    print_success "Symlink creation completed"
    return 0
}

#
# Show environment setup
#
show_environment_setup() {
    print_info "For devil users, add to ~/.bash_profile:"
    print_info '  export PATH="$HOME/.lilith/bin:$HOME/.lilith/sbin:$PATH"'
    print_info '  export LD_LIBRARY_PATH="$HOME/.lilith/lib:$LD_LIBRARY_PATH"'
    print_info '  export MANPATH="$HOME/.lilith/share/man:$MANPATH"'
    print_info '  export C_INCLUDE_PATH="$HOME/.lilith/include${C_INCLUDE_PATH:+:$C_INCLUDE_PATH}"'
    print_info '  export CPLUS_INCLUDE_PATH="$HOME/.lilith/include${CPLUS_INCLUDE_PATH:+:$CPLUS_INCLUDE_PATH}"'
    print_info '  export PKG_CONFIG_PATH="$HOME/.lilith/lib/pkgconfig:$HOME/.lilith/libdata/pkgconfig:$PKG_CONFIG_PATH"'
}

#
# Main function
#
main() {
    use_system_tools

    if ! check_dependencies; then
        exit 1
    fi

    trap cleanup_on_exit EXIT
    trap 'exit 1' HUP INT TERM
    trap 'discard_output; exit 1' PIPE

    # Commands that change files need the lock, but not if they only show help
    local needs_lock=0 arg
    case "${1:-help}" in
    install | install-local | update | outdated | remove)
        needs_lock=1
        for arg in "$@"; do
            case "$arg" in
            -h | --help) needs_lock=0 ;;
            esac
        done
        ;;
    # These have no help and ignore arguments
    update-metadata | fix-symlinks) needs_lock=1 ;;
    esac
    if [ $needs_lock -eq 1 ]; then
        acquire_lock || exit 1
        recover_interrupted_replacement || exit 1
    fi

    case "${1:-help}" in
    install)
        shift
        cmd_install "$@" || exit 1
        # Show environment setup instructions only after successful installation
        print_info ""
        show_environment_setup
        ;;
    install-local)
        shift
        cmd_install_local "$@" || exit 1
        # Show environment setup instructions only after successful installation
        print_info ""
        show_environment_setup
        ;;
    update)
        shift
        cmd_update "$@"
        ;;
    outdated)
        shift
        cmd_outdated "$@"
        ;;
    remove)
        shift
        cmd_remove "$@"
        ;;
    search)
        shift
        cmd_search "$@"
        ;;
    info)
        cmd_info "$2"
        ;;
    list)
        cmd_list
        ;;
    update-metadata)
        cmd_update_metadata
        ;;
    fix-symlinks)
        cmd_fix_symlinks
        ;;
    help | --help | -h)
        cmd_help
        ;;
    *)
        print_error "Unknown command: ${1:-help}"
        print_info "Run 'lilith help' for usage information"
        exit 1
        ;;
    esac
}

# Run main function with all arguments
main "$@"
