#!/usr/bin/env fish

set script_dir (dirname (realpath (status filename)))
set project_root (realpath $script_dir/..)

argparse h/help no-root-img-copy -- $argv
or exit 2
if set -q _flag_help
    echo "Usage: restore_thirdparty_deps.fish [--no-root-img-copy]"
    echo "Initializes every submodule declared by this worktree so it can build in place."
    echo "Reuses image/root.img from a local worktree when its codename matches the host."
    exit 0
end

set -gx CXLKV_RUNTIME_DIR "$project_root/.cxlkv"
mkdir -p "$CXLKV_RUNTIME_DIR"; or exit $status

function tigon_dependency_sources --argument-names project_root
    set -l current_root (realpath "$project_root")
    for candidate in "$project_root/.." "$project_root/../.." "$project_root"/../*/.git
        if string match -q '*/.git' "$candidate"
            set candidate (dirname "$candidate")
        end
        set -l source (realpath "$candidate")
        if test "$source" != "$current_root"; and test -e "$source/.git"
            echo "$source"
        end
    end
    for line in (git -C "$project_root" worktree list --porcelain 2>/dev/null | string match -r '^worktree .*')
        set -l worktree_path (string replace -r '^worktree ' '' -- "$line")
        if test -z "$worktree_path"
            continue
        end
        set -l worktree_real (realpath "$worktree_path" 2>/dev/null)
        if test -z "$worktree_real"; or test "$worktree_real" = "$current_root"
            continue
        end
        echo "$worktree_real"
    end
end

function root_img_matches_host --argument-names img codename
    test -f "$img"; and test -s "$img"; and test -f "$img.codename"
    or return 1
    test (string trim -- (cat "$img.codename")) = "$codename"
end

function restore_root_img_from_other_worktree --argument-names project_root
    set -l codename (sh -c 'unset VERSION_CODENAME; . /etc/os-release && echo "$VERSION_CODENAME"')
    if test -z "$codename"
        echo "[restore_thirdparty_deps] Missing VERSION_CODENAME in /etc/os-release" >&2
        return 1
    end
    set -l target_root_img "$project_root/image/root.img"
    if root_img_matches_host "$target_root_img" "$codename"
        echo "[restore_thirdparty_deps] Reusing image/root.img for $codename."
        return 0
    end

    for worktree_real in (tigon_dependency_sources "$project_root")
        set -l candidate "$worktree_real/image/root.img"
        if not root_img_matches_host "$candidate" "$codename"
            continue
        end
        mkdir -p "$project_root/image"
        or return $status
        set -l stage (mktemp -d "$project_root/image/.vm_img_copy.XXXXXXXX")
        or return $status
        echo "[restore_thirdparty_deps] Copy $candidate for $codename"
        cp --reflink=auto --sparse=always -- "$candidate" "$candidate.codename" "$stage/"
        and root_img_matches_host "$stage/root.img" "$codename"
        and mv -T -- "$stage/root.img" "$target_root_img"
        and mv -T -- "$stage/root.img.codename" "$target_root_img.codename"
        set -l result $status
        rm -rf -- "$stage"
        return $result
    end

    echo "[restore_thirdparty_deps] No local image/root.img for $codename."
    return 0
end

function restore_submodule_tree_from_source --argument-names target_repo source_repo
    if not test -f "$target_repo/.gitmodules"
        return 0
    end

    set -l submodule_paths (git -C "$target_repo" config --file .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null | awk '{print $2}')
    for submodule_path in $submodule_paths
        set -l target_path "$target_repo/$submodule_path"
        set -l source_path "$source_repo/$submodule_path"

        if not test -d "$source_path"
            continue
        end
        if not git -C "$source_path" rev-parse --git-dir >/dev/null 2>&1
            continue
        end

        set -l wanted_sha (git -C "$target_repo" ls-files --stage -- "$submodule_path" 2>/dev/null | awk '{print $2}')
        if test -z "$wanted_sha"; or not git -C "$source_path" cat-file -e "$wanted_sha^{commit}" 2>/dev/null
            continue
        end

        if test -d "$target_path/.git"; or test -f "$target_path/.git"
            restore_submodule_tree_from_source "$target_path" "$source_path"
            continue
        end

        mkdir -p (dirname "$target_path")
        echo "[restore_thirdparty_deps] Clone local submodule $submodule_path from $source_path"
        git clone --no-hardlinks --no-checkout "$source_path" "$target_path"
        or return $status
        git -C "$target_path" checkout --detach "$wanted_sha"
        or return $status
        git -C "$target_path" submodule sync --recursive >/dev/null 2>&1
        or true
        restore_submodule_tree_from_source "$target_path" "$source_path"
        or return $status
    end
end

function restore_submodules_from_local_worktrees --argument-names project_root
    for source_root in (tigon_dependency_sources "$project_root")
        if test -f "$source_root/.gitmodules"
            echo "[restore_thirdparty_deps] Try local submodule restore from $source_root"
            restore_submodule_tree_from_source "$project_root" "$source_root"
            or return $status
        end
    end
end

if not set -q _flag_no_root_img_copy
    restore_root_img_from_other_worktree "$project_root"
    or exit $status
end

if not test -f $project_root/.gitmodules
    echo "[restore_thirdparty_deps] Missing .gitmodules in $project_root" >&2
    exit 1
end

set -l submodules (git -C $project_root config --file .gitmodules --get-regexp '^submodule\..*\.path$' | awk '{print $2}')
if test (count $submodules) -eq 0
    echo "[restore_thirdparty_deps] No submodules declared."
    exit 0
end

restore_submodules_from_local_worktrees "$project_root"
or exit $status

echo "[restore_thirdparty_deps] Sync submodule URLs"
git -C $project_root submodule sync --recursive
or exit $status

echo "[restore_thirdparty_deps] Update submodules:"
for submodule_path in $submodules
    echo "  - $submodule_path"
end

git -C $project_root submodule update --init --recursive -- $submodules
or exit $status

echo "[restore_thirdparty_deps] Ready. Runtime cache/state directory: $CXLKV_RUNTIME_DIR"
