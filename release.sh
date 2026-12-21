#!/usr/bin/env bash
set -euo pipefail

fail() {
    echo "::error::$1" >&2
    exit 1
}

[[ "$IS_DRAFT" == true || "$IS_DRAFT" == false ]] || fail "Expected draft to be true or false."
tag="refs/tags/$VERSION"
branch="refs/heads/$VERSION.x"
if [[ "$VERSION" =~ ^([0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
    branch="refs/heads/${BASH_REMATCH[1]}.x"
fi
git check-ref-format "$tag"
git check-ref-format "$branch"
sha=$(git rev-parse HEAD)

# Read the remote refs, including the peeled commit for annotated tags.
refs=$(git ls-remote origin "$tag" "$tag^{}" "$branch")
ref_sha() {
    awk -v ref="$1" '$2 == ref { print $1 }' <<< "$refs"
}
tag_sha=$(ref_sha "$tag")
tag_commit=$(ref_sha "$tag^{}")
tag_commit=${tag_commit:-$tag_sha}
branch_sha=$(ref_sha "$branch")

# A failed lookup must never be treated as permission to replace a release.
api="repos/$GITHUB_REPOSITORY/releases"
releases=$(gh api --paginate "$api?per_page=100" --jq '.[] | [.tag_name, .id, .draft] | @tsv')
release_id=""
while IFS=$'\t' read -r version id draft; do
    [[ "$version" == "$VERSION" ]] || continue
    [[ -z "$release_id" ]] || fail "Multiple releases match $VERSION."
    [[ "$id" =~ ^[0-9]+$ ]] || fail "Invalid release ID."
    if [[ "$draft" == false ]]; then
        [[ "$tag_commit" == "$sha" ]] || fail "$VERSION is published at a different or missing commit. Choose a new version."
        [[ "$IS_DRAFT" == false ]] || fail "$VERSION is already published. Choose a new draft version."
        echo "$VERSION is already published at $sha. Nothing to do."
        exit 0
    fi
    [[ "$draft" == true ]] || fail "Unknown release state for $VERSION."
    release_id=$id
done <<< "$releases"

if [[ -n "$tag_sha" && "$tag_commit" != "$sha" && -z "$release_id" ]]; then
    fail "Tag $VERSION belongs to another commit and has no matching draft."
fi

# Only a draft may move its tag. Update both refs together, never delete either.
leases=("--force-with-lease=$branch:$branch_sha")
updates=("$sha:$branch")
if [[ "$tag_commit" != "$sha" ]]; then
    leases+=("--force-with-lease=$tag:$tag_sha")
    updates+=("$sha:$tag")
fi
git push --atomic "${leases[@]}" origin "${updates[@]}"

notes_args=(-f "tag_name=$VERSION" -f "target_commitish=$sha")
if [[ -n "$PREVIOUS_VERSION" ]] && git show-ref --verify --quiet "refs/tags/$PREVIOUS_VERSION"; then
    notes_args+=(-f "previous_tag_name=$PREVIOUS_VERSION")
fi
notes=$(gh api "$api/generate-notes" "${notes_args[@]}" --jq '.body')

# Editing the draft in place keeps its URL and any attached assets.
method=POST
if [[ -n "$release_id" ]]; then
    method=PATCH
    api="$api/$release_id"
    [[ $(gh api "$api" --jq '.draft') == true ]] || fail "Draft state changed. Retry $VERSION."
fi
args=(-f "tag_name=$VERSION" -f "target_commitish=$sha" -f "name=$VERSION" -f "body=$notes")
if [[ "$IS_DRAFT" == false ]]; then
    args+=(-F draft=false -f make_latest=true)
elif [[ "$method" == POST ]]; then
    args+=(-F draft=true)
fi
gh api --method "$method" "$api" "${args[@]}" --jq '.html_url'
