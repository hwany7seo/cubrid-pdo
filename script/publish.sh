#!/bin/bash
#
# Make the Linux source release and upload it to a DRAFT GitHub release.
#
#   script/publish.sh [options]
#
#   1. fetches the branch (develop) of the official repository; the release is made
#      from its latest commit, or from --ref which must be in the branch
#   2. creates the tag <version> on it and pushes it, if the tag does not exist yet
#   3. runs script/release.sh --ref <version> --check
#   4. creates the draft release <version> with php_pdo_cubrid-<version>-src.tgz(.sha256),
#      or uploads them to the existing draft (replacing files of the same name)
#
# The Windows binaries are added to the same draft by script/publish.ps1.
# Publishing the draft (as a pre-release or a release) is done by hand:
#   gh release edit <version> --repo CUBRID/cubrid-pdo --draft=false [--prerelease]
#
# <version> is PDO_CUBRID_VERSION of pdo_cubrid_version.h. Requirements: gh (GitHub
# CLI, "gh auth login" with write access to the repository) and the requirements
# of script/release.sh.
#
# Options
#   --ref REV           commit to release (default: the latest commit of --branch
#                       in the official repository; a local commit of a squash-merged
#                       pull request is not in the branch)
#   --remote URL        git URL of the official repository used to fetch and push
#                       (default: git@github.com:CUBRID/cubrid-pdo.git)
#   --branch NAME       branch that must contain the commit (default: develop)
#   --check PHP_CONFIG  php-config used to build-check the archive
#                       (default: php-config in PATH)
#   --no-check          do not build-check the archive
#   --notes-file FILE   release notes of a new draft (default: empty, edit them on GitHub)
#   --dry-run           do the checks and make the archive, but do not push or upload
#   -y, --yes           do not ask for confirmation
#   -h, --help          show this help

set -e

# ---- per-driver settings ----------------------------------------------------
ext_name=pdo_cubrid
repo=CUBRID/cubrid-pdo
version_header=pdo_cubrid_version.h
version_macro=PDO_CUBRID_VERSION
# -----------------------------------------------------------------------------

usage()
{
    awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$0"
    exit ${1:-1}
}

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*" >&2; }
fatal() { echo "[ERROR] $*" >&2; exit 1; }

root_dir=$(cd "$(dirname "$0")/.." && pwd)
ref=""
remote=git@github.com:$repo.git
branch=develop
check=1
check_php_config=""
notes_file=""
dry_run=0
yes=0

while [ $# -gt 0 ]; do
    case "$1" in
        --ref) [ -n "$2" ] || usage; ref=$2; shift 2 ;;
        --remote) [ -n "$2" ] || usage; remote=$2; shift 2 ;;
        --branch) [ -n "$2" ] || usage; branch=$2; shift 2 ;;
        --check) [ -n "$2" ] || usage; check_php_config=$2; shift 2 ;;
        --no-check) check=0; shift ;;
        --notes-file) [ -f "$2" ] || fatal "notes file not found: $2"; notes_file=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift 2 ;;
        --dry-run) dry_run=1; shift ;;
        -y|--yes) yes=1; shift ;;
        -h|--help) usage 0 ;;
        *) usage ;;
    esac
done

for tool in git gh; do
    command -v $tool > /dev/null || fatal "$tool not found"
done

cd "$root_dir"

if [ $dry_run -eq 0 ]; then
    gh auth status --hostname github.com > /dev/null 2>&1 || fatal "gh is not logged in (gh auth login)"
fi

# ---- the commit must be in the official repository --------------------------
info "fetch   : $remote $branch"
git fetch -q "$remote" "refs/heads/$branch" || fatal "cannot fetch $branch from $remote"
branch_head=$(git rev-parse FETCH_HEAD)
if [ -z "$ref" ]; then
    commit=$branch_head
else
    commit=$(git rev-parse --verify -q "$ref^{commit}") || fatal "unknown revision: $ref"
    git merge-base --is-ancestor "$commit" "$branch_head" ||
        fatal "$(git rev-parse --short "$commit") is not in $branch of $remote (omit --ref to use the latest commit of $branch)"
fi
short=$(git rev-parse --short "$commit")
[ "$commit" = "$branch_head" ] || warn "$short is not the latest commit of $branch ($(git rev-parse --short "$branch_head"))"
git submodule status cci-src 2> /dev/null | grep -q . || warn "cci-src is not checked out (git submodule update --init)"

version=$(git show "$commit:$version_header" |
          sed -n "s/^#define $version_macro \"\([^\"]*\)\".*/\1/p")
echo "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' ||
    fatal "cannot read $version_macro from $version_header (got '$version')"
tag=$version
info "release : $repo $tag (commit $short: $(git log -1 --format=%s "$commit"))"

# ---- tag --------------------------------------------------------------------
# the commit of the tag: "<tag>^{}" (peeled) for an annotated tag, "<tag>" otherwise
remote_tag=$(git ls-remote --tags "$remote" |
             awk -v t="refs/tags/$tag" '$2 == t "^{}" { p = $1 } $2 == t { l = $1 }
                                        END { print (p != "" ? p : l) }')
if [ -n "$remote_tag" ]; then
    [ "$remote_tag" = "$commit" ] ||
        fatal "tag $tag in $remote points to ${remote_tag:0:7}, not to $short"
    push_tag=0
    info "tag     : $tag exists in $remote"
else
    if local_tag=$(git rev-parse --verify -q "refs/tags/$tag^{commit}"); then
        [ "$local_tag" = "$commit" ] ||
            fatal "local tag $tag points to ${local_tag:0:7}, not to $short (git tag -d $tag)"
    fi
    push_tag=1
    info "tag     : $tag will be created on $short and pushed to $remote"
fi

# ---- draft release ----------------------------------------------------------
release_state=none
if [ $dry_run -eq 0 ] && is_draft=$(gh release view "$tag" --repo "$repo" --json isDraft --jq .isDraft 2> /dev/null); then
    [ "$is_draft" = true ] ||
        fatal "release $tag of $repo is already published; files are uploaded only to a draft"
    release_state=draft
    info "release : draft $tag exists; the Linux files will be uploaded (replaced)"
else
    info "release : a draft release $tag will be created"
fi

if [ $dry_run -eq 0 ] && [ $yes -eq 0 ]; then
    printf 'Continue? [y/N] '
    read -r answer
    case "$answer" in y|Y|yes|YES) ;; *) fatal "cancelled" ;; esac
fi

# ---- archive ----------------------------------------------------------------
output_dir=$root_dir/script/release
check_args=()
if [ $check -eq 1 ]; then
    check_args=(--check)
    [ -n "$check_php_config" ] && check_args+=("$check_php_config")
fi
"$root_dir/script/release.sh" --ref "$commit" --output "$output_dir" "${check_args[@]}"

files=("$output_dir/php_${ext_name}-${tag}-src.tgz" "$output_dir/php_${ext_name}-${tag}-src.tgz.sha256")
for f in "${files[@]}"; do
    [ -f "$f" ] || fatal "$f not found"
done
(cd "$output_dir" && sha256sum -c --quiet "php_${ext_name}-${tag}-src.tgz.sha256") ||
    fatal "checksum mismatch"

if [ $dry_run -eq 1 ]; then
    info "dry run : not pushing the tag and not uploading:"
    printf '          %s\n' "${files[@]}"
    exit 0
fi

# ---- push the tag -----------------------------------------------------------
if [ $push_tag -eq 1 ]; then
    git rev-parse --verify -q "refs/tags/$tag" > /dev/null || git tag "$tag" "$commit"
    git push "$remote" "refs/tags/$tag"
    info "tag     : pushed $tag"
fi

# ---- upload -----------------------------------------------------------------
if [ $release_state = draft ]; then
    gh release upload "$tag" --repo "$repo" --clobber "${files[@]}"
else
    notes_args=(--notes "")
    [ -n "$notes_file" ] && notes_args=(--notes-file "$notes_file")
    gh release create "$tag" --repo "$repo" --draft --verify-tag \
        --title "$tag" "${notes_args[@]}" "${files[@]}"
fi

echo
info "uploaded to the draft release $tag of $repo:"
gh release view "$tag" --repo "$repo" --json assets --jq '.assets[] | "          \(.name)  \(.size)"'
echo
info "next    : script\\publish.ps1 on Windows (checkout of tag $tag), then publish the draft:"
info "          gh release edit $tag --repo $repo --draft=false --prerelease"
