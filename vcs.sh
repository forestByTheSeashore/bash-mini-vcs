#!/bin/bash
set -euo pipefail
shopt -s nullglob

SCRIPT_NAME="$(basename "$0")"
REPO_ROOT="${PWD}"
VCS_HOME="${VCS_HOME:-"$REPO_ROOT/.vcs"}"
REPOS_DIR="$VCS_HOME/repos"
DEFAULT_REPO="${VCS_REPO:-"$(basename "$REPO_ROOT")"}"
SNAPSHOT_INTERVAL=${SNAPSHOT_INTERVAL:-5}
SNAPSHOT_SIZE_LIMIT=${SNAPSHOT_SIZE_LIMIT:-65536}

COLOR_RESET=""
COLOR_GREEN=""
COLOR_YELLOW=""
COLOR_RED=""
if command -v tput >/dev/null 2>&1 && [ -t 1 ]; then
    COLOR_RESET="$(tput sgr0 || true)"
    COLOR_GREEN="$(tput setaf 2 || true)"
    COLOR_YELLOW="$(tput setaf 3 || true)"
    COLOR_RED="$(tput setaf 1 || true)"
fi

info() { printf '%s\n' "$*"; }
warn() { printf '%sWARNING:%s %s\n' "$COLOR_YELLOW" "$COLOR_RESET" "$*" >&2; }
die() {
    local code=1
    if [[ $# -gt 0 && $1 =~ ^[0-9]+$ ]]; then
        code=$1
        shift
    fi
    printf '%sERROR:%s %s\n' "$COLOR_RED" "$COLOR_RESET" "$*" >&2
    exit "$code"
}

timestamp() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
current_user() { printf '%s' "${VCS_FAKE_USER:-$(id -un)}"; }

path_encode() {
    local path="$1"
    path="${path#./}"
    path="${path#/}"
    path="${path//\//__}"
    printf '%s' "$path"
}

sanitize_rel_path() {
    local path="${1#./}"
    [[ "$path" == /* ]] && die 2 "paths must be relative"
    IFS='/' read -r -a parts <<<"$path"
    local part
    for part in "${parts[@]}"; do
        [ "$part" = ".." ] && die 2 "path traversal not allowed"
    done
    printf '%s' "$path"
}

escape_message() {
    local msg="$1"
    msg="${msg//\"/\\\"}"
    printf '%s' "$msg"
}

setup_repo_paths() {
    REPO_DIR="$REPOS_DIR/$REPO_NAME"
    META_DIR="$REPO_DIR/meta"
    LOCKS_DIR="$META_DIR/locks"
    INDEX_DIR="$REPO_DIR/index"
    OBJECTS_DIR="$REPO_DIR/objects"
    OBJECT_INFO_DIR="$OBJECTS_DIR/info"
    OBJECT_DATA_DIR="$OBJECTS_DIR/data"
    BACKUP_DIR="$OBJECTS_DIR/backup"
    RELEASE_DIR="$REPO_DIR/releases"
    WORK_DIR="$REPO_DIR/work"
}

ensure_repo_exists() {
    setup_repo_paths
    [ -d "$REPO_DIR" ] || die 6 "repository '$REPO_NAME' not found"
}

ensure_dirs() {
    mkdir -p "$META_DIR" "$LOCKS_DIR" "$INDEX_DIR" \
        "$OBJECTS_DIR" "$OBJECT_INFO_DIR" "$OBJECT_DATA_DIR" "$BACKUP_DIR" \
        "$RELEASE_DIR" "$WORK_DIR"
    [ -f "$META_DIR/log" ] || : >"$META_DIR/log"
    [ -f "$META_DIR/build.log" ] || : >"$META_DIR/build.log"
    if [ ! -f "$META_DIR/users" ]; then
        printf '%s:admin\n' "$(current_user)" >"$META_DIR/users"
    fi
}

roles_file() { printf '%s' "$META_DIR/users"; }
role_value() {
    case "$1" in
        reader) printf '1' ;;
        writer) printf '2' ;;
        admin) printf '3' ;;
        *) die 2 "invalid role '$1'" ;;
    esac
}

get_role() {
    local user="$1"
    local file; file="$(roles_file)"
    if [ ! -f "$file" ]; then
        printf 'reader'
        return
    fi
    local line
    while IFS=':' read -r u r; do
        if [ "$u" = "$user" ]; then
            printf '%s' "$r"
            return
        fi
    done <"$file"
    printf 'reader'
}

require_role() {
    local want="$1"
    local have
    have="$(get_role "$(current_user)")"
    if [ "$(role_value "$have")" -lt "$(role_value "$want")" ]; then
        die 3 "operation requires role '$want' (current: $have)"
    fi
}

index_file_path() {
    local file="$1"
    printf '%s/%s.meta' "$INDEX_DIR" "$(path_encode "$file")"
}

file_log_path() {
    local file="$1"
    printf '%s/%s.log' "$META_DIR" "$(path_encode "$file")"
}

lock_file_path() {
    local file="$1"
    printf '%s/%s.lock' "$LOCKS_DIR" "$(path_encode "$file")"
}

object_info_path() {
    local oid="$1"
    printf '%s/%s.info' "$OBJECT_INFO_DIR" "$oid"
}

object_data_path() {
    local oid="$1"
    printf '%s/%s.data' "$OBJECT_DATA_DIR" "$oid"
}

read_index_value() {
    local file="$1" key="$2"
    local idx; idx="$(index_file_path "$file")"
    [ -f "$idx" ] || return 1
    local line
    while IFS='=' read -r k v; do
        [ "$k" = "$key" ] && { printf '%s' "$v"; return; }
    done <"$idx"
}

write_index() {
    local file="$1" head="$2" since="$3"
    local idx; idx="$(index_file_path "$file")"
    mkdir -p "$(dirname "$idx")"
    {
        printf 'path=%s\n' "$file"
        printf 'head=%s\n' "$head"
        printf 'since_full=%s\n' "$since"
    } >"$idx"
}

latest_object_for() {
    read_index_value "$1" head
}

lock_owner() {
    local file="$1"
    local lock; lock="$(lock_file_path "$file")"
    [ -f "$lock" ] || return 1
    awk -F '=' '/owner=/ {print $2}' "$lock"
}

write_log() {
    local action="$1" file="$2" object="$3" message="$4"
    local msg; msg="$(escape_message "$message")"
    local line; line="$(timestamp) $(current_user) ${action:-"-"} ${file:-"-"} ${object:-"-"} \"$msg\""
    mkdir -p "$META_DIR"
    printf '%s\n' "$line" >>"$META_DIR/log"
    if [ -n "$file" ] && [ "$file" != '-' ]; then
        local flog; flog="$(file_log_path "$file")"
        mkdir -p "$(dirname "$flog")"
        printf '%s\n' "$line" >>"$flog"
    fi
}

validate_file_path() {
    local file="$1"
    local allow_missing="${2:-0}"
    local abs=""
    if [ -e "$file" ]; then
        abs="$(realpath "$file" 2>/dev/null || true)"
    elif [ "$allow_missing" = "1" ]; then
        abs="$(realpath -m "$REPO_ROOT/$file" 2>/dev/null || true)"
    else
        abs="$(realpath "$file" 2>/dev/null || true)"
    fi
    [ -n "$abs" ] || die 6 "file '$file' not found"
    case "$abs" in
        "$REPO_ROOT"|"${REPO_ROOT}/"*) ;;
        *) die 2 "file '$file' must be inside $REPO_ROOT" ;;
    esac
    if [ "$abs" = "$REPO_ROOT" ]; then
        die 2 "path must refer to a file within repository"
    fi
    local rel="${abs#$REPO_ROOT/}"
    printf '%s' "$rel"
}

create_object() {
    local file="$1" type="$2" parent="$3" message="$4" payload="$5"
    local oid; oid="$(timestamp | tr -d ':-TZ')-$$-$RANDOM"
    local data; data="$(object_data_path "$oid")"
    cp "$payload" "$data"
    local info; info="$(object_info_path "$oid")"
    {
        printf 'file=%s\n' "$file"
        printf 'type=%s\n' "$type"
        printf 'parent=%s\n' "${parent:--}"
        printf 'timestamp=%s\n' "$(timestamp)"
        printf 'user=%s\n' "$(current_user)"
        printf 'message=%s\n' "$(escape_message "$message")"
    } >"$info"
    printf '%s' "$oid"
}

backup_file() {
    local file="$1"
    local source="$REPO_ROOT/$file"
    [ -f "$source" ] || return
    local dest_dir
    dest_dir="$BACKUP_DIR/$(path_encode "$file")"
    mkdir -p "$dest_dir"
    cp "$source" "$dest_dir/$(timestamp).bak"
}

ensure_tracked() {
    local file="$1"
    local idx; idx="$(index_file_path "$file")"
    [ -f "$idx" ] || die 6 "file '$file' is not tracked"
}

require_lock_owner() {
    local file="$1"
    local owner; owner="$(lock_owner "$file" || true)"
    [ -n "$owner" ] || die 4 "file '$file' is not locked"
    local user; user="$(current_user)"
    local have_role; have_role="$(get_role "$user")"
    if [ "$owner" != "$user" ] && [ "$have_role" != 'admin' ]; then
        die 4 "file '$file' locked by $owner"
    fi
}

acquire_lock() {
    local file="$1"
    local lock; lock="$(lock_file_path "$file")"
    local owner; owner="$(lock_owner "$file" || true)"
    if [ -n "$owner" ] && [ "$owner" != "$(current_user)" ]; then
        die 4 "file '$file' already locked by $owner"
    fi
    mkdir -p "$(dirname "$lock")"
    {
        printf 'owner=%s\n' "$(current_user)"
        printf 'timestamp=%s\n' "$(timestamp)"
    } >"$lock"
}

release_lock() {
    local file="$1"
    local lock; lock="$(lock_file_path "$file")"
    [ -f "$lock" ] && rm -f "$lock"
}

reconstruct_object() {
    local file="$1" oid="$2" out="$3"
    local current="$oid"
    [ -n "$current" ] || die 6 "no history for '$file'"
    local chain=()
    while [ -n "$current" ] && [ "$current" != '-' ]; do
        local info; info="$(object_info_path "$current")"
        [ -f "$info" ] || die 6 "object '$current' missing"
        local otype parent meta_file
        otype="$(awk '/^type=/ {sub(/^type=/,""); print; exit}' "$info")"
        parent="$(awk '/^parent=/ {sub(/^parent=/,""); print; exit}' "$info")"
        meta_file="$(awk '/^file=/ {sub(/^file=/,""); print; exit}' "$info")"
        [ "$meta_file" = "$file" ] || die 2 "object '$current' does not match file"
        chain=("$current" "${chain[@]}")
        [ "$otype" = 'full' ] && break
        current="$parent"
    done
    [ "${#chain[@]}" -gt 0 ] || die 6 "unable to reconstruct '$file'"
    local base="${chain[0]}"
    local base_info; base_info="$(object_info_path "$base")"
    local base_type; base_type="$(awk -F '=' '/^type=/ {print $2}' "$base_info")"
    [ "$base_type" = 'full' ] || die 5 "invalid history for '$file'"
    local temp
    temp="$(mktemp)"
    cp "$(object_data_path "$base")" "$temp"
    local idx
    for ((idx=1; idx<${#chain[@]}; idx++)); do
        local oid_iter="${chain[$idx]}"
        local data
        data="$(object_data_path "$oid_iter")"
        patch --batch --quiet "$temp" "$data" >/dev/null
    done
    mv "$temp" "$out"
}

reconstruct_latest() {
    local file="$1" out="$2"
    local head; head="$(latest_object_for "$file" || true)"
    [ -n "$head" ] || die 6 "no versions stored for '$file'"
    reconstruct_object "$file" "$head" "$out"
}

should_store_full() {
    local file="$1"
    local since; since="$(read_index_value "$file" since_full || echo 0)"
    local size
    size=$(stat -c '%s' "$REPO_ROOT/$file" 2>/dev/null || echo 0)
    if [ "$since" -ge "$((SNAPSHOT_INTERVAL - 1))" ]; then
        return 0
    fi
    if [ "$size" -ge "$SNAPSHOT_SIZE_LIMIT" ]; then
        return 0
    fi
    return 1
}

cmd_init() {
    local name="$1"
    [ -n "$name" ] || die 2 "init requires a name"
    REPO_NAME="$name"
    setup_repo_paths
    mkdir -p "$REPO_DIR"
    ensure_dirs
    info "repository '$name' ready at $REPO_DIR"
}

cmd_list_repos() {
    mkdir -p "$REPOS_DIR"
    local found=0
    for d in "$REPOS_DIR"/*; do
        [ -d "$d" ] || continue
        printf '%s\n' "$(basename "$d")"
        found=1
    done
    [ "$found" -eq 1 ] || info "no repositories found"
}

cmd_add() {
    ensure_repo_exists
    mkdir -p "$INDEX_DIR"
    [ $# -gt 0 ] || die 2 "add requires at least one file"
    local file
    for file in "$@"; do
        local rel
        rel="$(validate_file_path "$file")"
        [ -f "$REPO_ROOT/$rel" ] || die 6 "file '$rel' missing"
        local idx; idx="$(index_file_path "$rel")"
        if [ -f "$idx" ]; then
            warn "file '$rel' already tracked"
            continue
        fi
        local tmp
        tmp="$(mktemp)"
        cp "$REPO_ROOT/$rel" "$tmp"
        local oid
        oid="$(create_object "$rel" full '-' 'initial add' "$tmp")"
        rm -f "$tmp"
        write_index "$rel" "$oid" 0
        write_log "add" "$rel" "$oid" "initial snapshot"
        info "tracked '$rel'"
    done
}

cmd_checkout() {
    ensure_repo_exists
    require_role writer
    [ $# -eq 1 ] || die 2 "checkout <file>"
    local rel
    rel="$(validate_file_path "$1")"
    ensure_tracked "$rel"
    acquire_lock "$rel"
    backup_file "$rel"
    write_log "checkout" "$rel" '-' "lock granted"
    info "locked '$rel'"
}

cmd_edit() {
    ensure_repo_exists
    [ $# -eq 1 ] || die 2 "edit <file>"
    local rel
    rel="$(validate_file_path "$1")"
    ensure_tracked "$rel"
    local owner; owner="$(lock_owner "$rel" || true)"
    [ "$owner" = "$(current_user)" ] || die 4 "file '$rel' not locked by you"
    local editor; editor="${EDITOR:-nano}"
    command -v "$editor" >/dev/null 2>&1 || die 5 "editor '$editor' missing"
    "$editor" "$REPO_ROOT/$rel"
}

cmd_checkin() {
    ensure_repo_exists
    require_role writer
    local message=""
    local file=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -m)
                shift
                message="${1:-}"
                [ -n "$message" ] || die 2 "-m requires message"
                ;;
            *)
                file="$1"
                ;;
        esac
        shift
    done
    [ -n "${file:-}" ] || die 2 "checkin <file> -m \"message\""
    [ -n "$message" ] || die 2 "checkin message required"
    local rel
    rel="$(validate_file_path "$file")"
    ensure_tracked "$rel"
    local owner; owner="$(lock_owner "$rel" || true)"
    [ "$owner" = "$(current_user)" ] || die 4 "file '$rel' not locked by you"
    [ -f "$REPO_ROOT/$rel" ] || die 6 "file '$rel' missing in workspace"
    backup_file "$rel"
    local tmp_old tmp_new
    tmp_old="$(mktemp)"
    tmp_new="$(mktemp)"
    reconstruct_latest "$rel" "$tmp_old"
    cp "$REPO_ROOT/$rel" "$tmp_new"
    if cmp -s "$tmp_old" "$tmp_new"; then
        rm -f "$tmp_old" "$tmp_new"
        release_lock "$rel"
        die 5 "no changes detected for '$rel'"
    fi
    local oid type parent
    parent="$(latest_object_for "$rel")"
    if should_store_full "$rel"; then
        oid="$(create_object "$rel" full "$parent" "$message" "$tmp_new")"
        write_index "$rel" "$oid" 0
        type="full"
    else
        local tmp_patch
        tmp_patch="$(mktemp)"
        local diff_status=0
        diff -u "$tmp_old" "$tmp_new" >"$tmp_patch" || diff_status=$?
        if [ "$diff_status" -gt 1 ]; then
            rm -f "$tmp_patch"
            die 5 "diff failed for '$rel'"
        fi
        oid="$(create_object "$rel" patch "$parent" "$message" "$tmp_patch")"
        rm -f "$tmp_patch"
        local since; since="$(read_index_value "$rel" since_full || echo 0)"
        since=$((since + 1))
        write_index "$rel" "$oid" "$since"
        type="patch"
    fi
    rm -f "$tmp_old" "$tmp_new"
    release_lock "$rel"
    write_log "checkin" "$rel" "$oid" "$message ($type)"
    info "checkin complete for '$rel' (object $oid)"
}

cmd_log() {
    ensure_repo_exists
    local target="$META_DIR/log"
    local file_filter=""
    local since="" until=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --file)
                shift
                [ $# -gt 0 ] || die 2 "--file requires value"
                file_filter="$(validate_file_path "$1" 1)"
                ;;
            --since)
                shift
                [ $# -gt 0 ] || die 2 "--since requires value"
                since="$1" ;;
            --until)
                shift
                [ $# -gt 0 ] || die 2 "--until requires value"
                until="$1" ;;
            *) die 2 "unknown option '$1'" ;;
        esac
        shift
    done
    if [ -n "$file_filter" ]; then
        target="$(file_log_path "$file_filter")"
        [ -f "$target" ] || die 6 "no log for '$file_filter'"
    fi
    [ -f "$target" ] || die 6 "no log entries"
    local since_epoch until_epoch
    since_epoch=0
    until_epoch=9999999999
    [ -n "$since" ] && since_epoch=$(date -d "$since" +%s 2>/dev/null || die 2 "invalid --since")
    [ -n "$until" ] && until_epoch=$(date -d "$until" +%s 2>/dev/null || die 2 "invalid --until")
    while IFS= read -r line; do
        local ts
        ts="${line%% *}"
        local epoch
        epoch=$(date -d "$ts" +%s 2>/dev/null || continue)
        if [ "$epoch" -ge "$since_epoch" ] && [ "$epoch" -le "$until_epoch" ]; then
            printf '%s\n' "$line"
        fi
    done <"$target"
}

cmd_status() {
    ensure_repo_exists
    local long=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --long) long=1 ;;
            *) die 2 "unknown option '$1'" ;;
        esac
        shift
    done
    local tracked_file
    for idx in "$INDEX_DIR"/*.meta; do
        [ -f "$idx" ] || continue
        tracked_file="$(awk '/^path=/ {sub(/^path=/,""); print; exit}' "$idx")"
        [ -n "$tracked_file" ] || continue
        local flags=""
        local lock; lock="$(lock_owner "$tracked_file" || true)"
        [ -n "$lock" ] && flags+="L"
        local tmp
        tmp="$(mktemp)"
        if [ -f "$REPO_ROOT/$tracked_file" ]; then
            if reconstruct_latest "$tracked_file" "$tmp" >/dev/null 2>&1; then
                if ! cmp -s "$tmp" "$REPO_ROOT/$tracked_file"; then
                    flags+="M"
                fi
            else
                flags+="M"
            fi
        else
            flags+="M"
        fi
        rm -f "$tmp"
        [ -z "$flags" ] && flags="A"
        if [ "$long" -eq 1 ]; then
            printf '%s %s (%s)\n' "$flags" "$tracked_file" "${lock:-free}"
        else
            printf '%s %s\n' "$flags" "$tracked_file"
        fi
    done
    while IFS= read -r -d '' file; do
        case "$file" in
            "$VCS_HOME"/*|"${REPO_ROOT}/.git"/*) continue ;;
        esac
        local rel; rel="${file#$REPO_ROOT/}"
        [ -f "$(index_file_path "$rel")" ] && continue
        printf 'U %s\n' "$rel"
    done < <(find "$REPO_ROOT" -type f -print0)
}

cmd_auth() {
    ensure_repo_exists
    local sub="$1"; shift
    case "$sub" in
        add-user)
            require_role admin
            [ $# -eq 2 ] || die 2 "auth add-user <user> <role>"
            local user="$1" role="$2"
            role_value "$role" >/dev/null
            local file; file="$(roles_file)"
            local tmpfile; tmpfile="$(mktemp)"
            if [ -f "$file" ]; then
                grep -v "^$user:" "$file" >"$tmpfile" || true
            fi
            mv "$tmpfile" "$file"
            printf '%s:%s\n' "$user" "$role" >>"$file"
            info "user '$user' set to '$role'"
            ;;
        set-role)
            require_role admin
            [ $# -eq 2 ] || die 2 "auth set-role <user> <role>"
            local user="$1" role="$2"
            role_value "$role" >/dev/null
            local file; file="$(roles_file)"
            local tmpfile; tmpfile="$(mktemp)"
            if [ -f "$file" ]; then
                grep -v "^$user:" "$file" >"$tmpfile" || true
            fi
            mv "$tmpfile" "$file"
            printf '%s:%s\n' "$user" "$role" >>"$file"
            info "user '$user' updated to '$role'"
            ;;
        ls)
            [ -f "$(roles_file)" ] || die 6 "no users configured"
            cat "$(roles_file)"
            ;;
        *) die 2 "unknown auth command" ;;
    esac
}

cmd_history() {
    ensure_repo_exists
    [ $# -eq 1 ] || die 2 "history <file>"
    local rel
    rel="$(validate_file_path "$1" 1)"
    ensure_tracked "$rel"
    local flog; flog="$(file_log_path "$rel")"
    [ -f "$flog" ] || die 6 "no history for '$rel'"
    printf '%-20s %-10s %-10s %-16s %s\n' "timestamp" "user" "action" "object" "message"
    while IFS= read -r line; do
        local ts user action file object msg
        read -r ts user action file object msg <<<"$line"
        [ "$file" = "$rel" ] || continue
        [ "$object" = "-" ] && continue
        msg="${line#*\"}"
        msg="${msg%\"}"
        msg="${msg//\\\"/\"}"
        printf '%-20s %-10s %-10s %-16s %s\n' "$ts" "$user" "$action" "$object" "$msg"
    done <"$flog"
}

cmd_revert() {
    ensure_repo_exists
    require_role writer
    [ $# -eq 2 ] || die 2 "revert <file> <objectId>"
    local rel oid
    rel="$(validate_file_path "$1" 1)"
    oid="$2"
    ensure_tracked "$rel"
    local existing_lock; existing_lock="$(lock_owner "$rel" || true)"
    if [ -n "$existing_lock" ] && [ "$existing_lock" != "$(current_user)" ]; then
        die 4 "file '$rel' locked by $existing_lock"
    fi
    local tmp
    tmp="$(mktemp)"
    reconstruct_object "$rel" "$oid" "$tmp"
    mkdir -p "$REPO_ROOT/$(dirname "$rel")"
    cp "$tmp" "$REPO_ROOT/$rel"
    local parent
    parent="$(latest_object_for "$rel")"
    local message="revert to $oid"
    local new_oid
    new_oid="$(create_object "$rel" full "$parent" "$message" "$tmp")"
    write_index "$rel" "$new_oid" 0
    rm -f "$tmp"
    write_log "revert" "$rel" "$new_oid" "$message"
    info "reverted '$rel' to $oid"
}

cmd_release() {
    ensure_repo_exists
    local sub="$1"; shift
    case "$sub" in
        create)
            [ $# -eq 1 ] || die 2 "release create <tag>"
            local tag="$1"
            local archive="$RELEASE_DIR/$tag.tar.gz"
            [ -f "$archive" ] && die 4 "release '$tag' exists"
            local tempdir
            tempdir="$(mktemp -d)"
            trap 'rm -rf "$tempdir"' EXIT
            local idx
            for idx in "$INDEX_DIR"/*.meta; do
                [ -f "$idx" ] || continue
                local rel
                rel="$(awk '/^path=/ {sub(/^path=/,""); print; exit}' "$idx")"
                [ -n "$rel" ] || continue
                local temp
                temp="$(mktemp)"
                reconstruct_latest "$rel" "$temp"
                local rel_dir
                rel_dir="$(dirname "$rel")"
                mkdir -p "$tempdir/$rel_dir"
                cp "$temp" "$tempdir/$rel"
                rm -f "$temp"
            done
            mkdir -p "$RELEASE_DIR"
            (cd "$tempdir" && tar -czf "$archive" .)
            rm -rf "$tempdir"
            trap - EXIT
            write_log "release" '-' '-' "release $tag created"
            info "release '$tag' at $archive"
            ;;
        ls)
            if [ -d "$RELEASE_DIR" ]; then
                ls -1 "$RELEASE_DIR"
            else
                info "no releases"
            fi
            ;;
        extract)
            [ $# -eq 2 ] || die 2 "release extract <tag> <dest>"
            local tag="$1" dest="$2"
            local archive="$RELEASE_DIR/$tag.tar.gz"
            [ -f "$archive" ] || die 6 "release '$tag' missing"
            mkdir -p "$dest"
            tar -xzf "$archive" -C "$dest"
            info "release '$tag' extracted to $dest"
            ;;
        *) die 2 "unknown release command" ;;
    esac
}

cmd_build() {
    ensure_repo_exists
    local build_cmd="${BUILD_CMD:-make}"
    while [ $# -gt 0 ]; do
        case "$1" in
            --cmd)
                shift
                build_cmd="${1:-}"
                [ -n "$build_cmd" ] || die 2 "--cmd requires value"
                ;;
            *) die 2 "unknown option '$1'" ;;
        esac
        shift
    done
    local log_file="$META_DIR/build.log"
    local tmp
    tmp="$(mktemp)"
    local code=0
    if bash -c "$build_cmd" >"$tmp" 2>&1; then
        code=0
    else
        code=$?
    fi
    {
        printf '=== %s ::: %s ===\n' "$(timestamp)" "$build_cmd"
        cat "$tmp"
        printf '=== exit %s ===\n' "$code"
    } >>"$log_file"
    rm -f "$tmp"
    write_log "build" '-' '-' "cmd=$build_cmd exit=$code"
    if [ "$code" -eq 0 ]; then
        info "build succeeded"
    else
        warn "build failed with $code"
    fi
    return "$code"
}

cmd_unlock() {
    ensure_repo_exists
    [ $# -eq 1 ] || die 2 "unlock <file>"
    local rel
    rel="$(validate_file_path "$1" 1)"
    local owner; owner="$(lock_owner "$rel" || true)"
    [ -n "$owner" ] || die 4 "file '$rel' not locked"
    local user; user="$(current_user)"
    if [ "$owner" != "$user" ] && [ "$(get_role "$user")" != 'admin' ]; then
        die 4 "lock owned by $owner"
    fi
    release_lock "$rel"
    write_log "unlock" "$rel" '-' "released"
}

cmd_force_unlock() {
    ensure_repo_exists
    require_role admin
    [ $# -eq 1 ] || die 2 "force-unlock <file>"
    local rel
    rel="$(validate_file_path "$1" 1)"
    release_lock "$rel"
    write_log "force-unlock" "$rel" '-' "forced"
    info "force unlocked '$rel'"
}

cmd_listrepos() {
    cmd_list_repos
}

cmd_help() {
    local topic="$1"
    case "$topic" in
        init)
            cat <<'HLP'
init <name>
  Create a repository inside .vcs/repos/<name>.
HLP
            ;;
        add)
            info "add <files...> :: track files"
            ;;
        checkout)
            info "checkout <file> :: acquire lock"
            ;;
        edit)
            info "edit <file> :: open EDITOR"
            ;;
        checkin)
            info "checkin <file> -m \"msg\" :: commit changes"
            ;;
        log)
            info "log [--file f] [--since ts] [--until ts]"
            ;;
        status)
            info "status [--long] :: show workspace state"
            ;;
        auth)
            info "auth add-user|set-role|ls"
            ;;
        history)
            info "history <file> :: show version history"
            ;;
        revert)
            info "revert <file> <object> :: restore version"
            ;;
        release)
            info "release create <tag> | ls | extract"
            ;;
        build)
            info "build [--cmd command]"
            ;;
        list-repos)
            info "list available repos"
            ;;
        *)
            cat <<'GEN'
Usage: ./vcs.sh [-r repo] <command> [options]
Commands: init, list-repos, add, checkout, edit, checkin, log, status,
          auth, history, revert, release, build, unlock, force-unlock
GEN
            ;;
    esac
}

show_usage() {
    cat <<'USAGE'
Usage: ./vcs.sh [-r repo] <command> [options]
Commands:
  init <name>
  list-repos
  add <files...>
  checkout <file>
  edit <file>
  checkin <file> -m "message"
  log [--file f] [--since ts] [--until ts]
  status [--long]
  list-repos
  auth <subcommand>
  history <file>
  revert <file> <object>
  release <subcommand>
  build [--cmd "cmd"]
  unlock <file>
  force-unlock <file>
  help [command]
USAGE
}

main() {
    local repo_override="$DEFAULT_REPO"
    local args=()
    while [ $# -gt 0 ]; do
        case "$1" in
            -r)
                shift
                repo_override="${1:-}"
                [ -n "$repo_override" ] || die 2 "-r requires name"
                ;;
            -h|--help)
                show_usage
                exit 0
                ;;
            --)
                shift
                break
                ;;
            -*)
                die 2 "unknown global option '$1'"
                ;;
            *)
                break
                ;;
        esac
        shift
    done
    REPO_NAME="$repo_override"
    local cmd="${1:-}"
    [ -n "$cmd" ] || { show_usage; exit 2; }
    shift
    case "$cmd" in
        help)
            cmd_help "${1:-}" ;;
        init)
            cmd_init "${1:-}" ;;
        list-repos)
            cmd_list_repos ;;
        add)
            cmd_add "$@" ;;
        checkout)
            cmd_checkout "$@" ;;
        edit)
            cmd_edit "$@" ;;
        checkin)
            cmd_checkin "$@" ;;
        log)
            cmd_log "$@" ;;
        status)
            cmd_status "$@" ;;
        auth)
            cmd_auth "$@" ;;
        history)
            cmd_history "$@" ;;
        revert)
            cmd_revert "$@" ;;
        release)
            cmd_release "$@" ;;
        build)
            cmd_build "$@" || exit $? ;;
        unlock)
            cmd_unlock "$@" ;;
        force-unlock)
            cmd_force_unlock "$@" ;;
        listrepos)
            cmd_listrepos "$@" ;;
        *)
            die 2 "unknown command '$cmd'"
            ;;
    esac
}

main "$@"
