#!/usr/bin/env bash
set -euo pipefail

action=$(cd "$(dirname "$0")/.." && pwd)/release.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HOME="$tmp" GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export GITHUB_REPOSITORY=example/package VERSION=2025.29.0 PREVIOUS_VERSION=2025.28.0 IS_DRAFT=true
export PATH="$tmp:$PATH"
cd "$tmp"
git init -q --bare remote.git
git init -q -b main source
cd source
git config user.name Tester
git config user.email test@example.org
git remote add origin ../remote.git
git commit -qm initial --allow-empty
first=$(git rev-parse HEAD)
git tag "$PREVIOUS_VERSION"
tag="refs/tags/$VERSION"
branch=refs/heads/2025.29.x
remote() { git --git-dir=../remote.git "$@"; }

cat > "$tmp/gh" <<'SH'
#!/usr/bin/env bash
set -eu
echo "$*" >> calls
case "$*" in
    "api --paginate repos/example/package/releases?per_page=100 --jq "*)
        [[ ! -e fail-lookup ]] || { echo "lookup failed" >&2; exit 1; }
        if [[ -e race ]]; then git --git-dir=../remote.git update-ref "$race_ref" "$race_sha"; fi
        cat releases ;;
    "api repos/example/package/releases/generate-notes "*)
        [[ ! -e fail-notes ]] || exit 1
        echo "Generated notes" ;;
    "api repos/example/package/releases/42 --jq .draft")
        if [[ -e published ]]; then echo false; else echo true; fi ;;
    "api --method POST repos/example/package/releases "*|"api --method PATCH repos/example/package/releases/42 "*)
        echo "Release saved" ;;
    *) echo "Unexpected gh command" >&2; exit 1 ;;
esac
SH
chmod +x "$tmp/gh"

run() {
    : > calls
    bash "$action" > output 2>&1 || { cat output; exit 1; }
}
reject() {
    local before
    before=$(remote show-ref)
    : > calls
    if bash "$action" > output 2>&1; then echo "Expected failure"; exit 1; fi
    grep -qF "$1" output
    [[ $(remote show-ref) == "$before" ]]
    [[ $(wc -l < calls) == 1 ]]
}

: > releases
run
[[ $(remote rev-parse "$tag") == "$first" && $(remote rev-parse "$branch") == "$first" ]]
grep -qF "previous_tag_name=$PREVIOUS_VERSION" calls
grep -q 'POST .*body=Generated notes .*draft=true' calls
echo 'PASS new draft and previous version'

printf '%s\t42\ttrue\n' "$VERSION" > releases
git commit -qm refresh --allow-empty
second=$(git rev-parse HEAD)
run
[[ $(remote rev-parse "$tag") == "$second" && $(remote rev-parse "$branch") == "$second" ]]
grep -q 'PATCH .*releases/42 .*body=Generated notes' calls
if grep -q 'PATCH .*draft=true' calls; then exit 1; fi
echo 'PASS draft refresh in place'

touch published
: > calls
if bash "$action" > output 2>&1; then exit 1; fi
grep -q 'Draft state changed' output
if grep -q 'PATCH' calls; then exit 1; fi
rm published
echo 'PASS draft published during refresh is not edited'

export IS_DRAFT=false
run
grep -q 'PATCH .*releases/42 .*draft=false .*make_latest=true' calls
printf '%s\t42\tfalse\n' "$VERSION" > releases
remote update-ref "$branch" "$first"
run
[[ $(wc -l < calls) == 1 && $(remote rev-parse "$branch") == "$first" ]]
echo 'PASS publish and retry without changing the branch'

git tag -a -m release annotated
git push -q origin refs/tags/annotated
printf 'annotated\t42\tfalse\n' > releases
VERSION=annotated run
[[ $(wc -l < calls) == 1 && $(remote rev-parse 'refs/tags/annotated^{}') == "$second" ]]
printf 'missing\t42\tfalse\n' > releases
VERSION=missing reject 'missing commit'
printf '%s\t42\tfalse\n' "$VERSION" > releases
echo 'PASS annotated release tags and missing published tags'

IS_DRAFT=true reject 'already published'
git commit -qm hotfix --allow-empty
reject 'Choose a new version'
: > releases
reject 'has no matching draft'
touch fail-lookup
reject 'lookup failed'
rm fail-lookup
echo 'PASS conflicting releases, unowned tags and failed lookups stop before writes'

export VERSION=2025.29.1
touch fail-notes
if bash "$action" > output 2>&1; then exit 1; fi
rm fail-notes
[[ $(remote rev-parse "refs/tags/$VERSION") == $(git rev-parse HEAD) ]]
run
grep -q 'POST .*draft=false .*make_latest=true' calls
echo 'PASS hotfix retry after a failed release request'

export VERSION=2025.29.2 race_ref="$branch" race_sha="$first"
git commit -qm next --allow-empty
touch race
if bash "$action" > output 2>&1; then exit 1; fi
[[ $(remote rev-parse "$branch") == "$first" ]]
if remote show-ref --verify --quiet "refs/tags/$VERSION"; then exit 1; fi
echo 'PASS concurrent change prevents both ref updates'
