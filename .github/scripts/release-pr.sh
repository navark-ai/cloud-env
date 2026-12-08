#!/usr/bin/env bash
# Keeps the release pull request in step with what main changed in the VM since the
# latest version. Run by .github/workflows/release.yml on every push to main, after the
# tag job, with the tags fetched (fetch-depth: 0).
#
# When main has a change of the VM since that version, it sets the next version in
# environment-setup.sh and stacks.json on release/next, then opens or refreshes the pull
# request from release/next to main, with the pull requests it releases. Otherwise it
# closes that pull request. Merging it is the release: the tag job tags the merge.
#
# A change of the VM is a commit that touches a file outside .github/, tests/ and
# README.md: only those need a release ("Change it" in the README).
#
# The next version follows the latest one, tagged or already merged:
#   minor  a pull request from a feat/ branch, or titled "feat"
#   patch  otherwise
# For a major or another number, edit both files in the pull request before merging.
#
# Env: GH_TOKEN, GITHUB_REPOSITORY, and RELEASE_APP (true when the Witify Release app pushes
# the branch and opens the pull request, so that the tests run on it).
set -euo pipefail

setup=environment-setup.sh
manifest=stacks.json
branch=release/next
base="${BASE_BRANCH:-main}"
repository="${GITHUB_REPOSITORY:-navark-ai/cloud-env}"

open_pr=$(gh pr list --base "$base" --head "$branch" --state open --json number --jq '.[0].number // empty')

close_pr() {
  echo "$1"
  if [[ -n "$open_pr" ]]; then
    gh pr close "$open_pr" --delete-branch --comment "$1"
  fi
  exit 0
}

# The latest version: the newest stable tag, or a newer version already merged whose tag
# the tag job has not created yet. Its commit is where the changes are counted from.
latest=$(git tag -l 'v*' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1 || true)
merged=$(grep -oE '^CLOUD_ENV_VERSION=v[0-9]+\.[0-9]+\.[0-9]+$' "$setup" | cut -d= -f2 || true)
current=$(printf '%s\n' "$latest" "$merged" | grep . | sort -V | tail -n1 || true)

if [[ -z "$current" ]]; then
  echo "::error::No tag and no CLOUD_ENV_VERSION=vX.Y.Z in ${setup}."
  exit 1
fi

if git rev-parse -q --verify "refs/tags/${current}" > /dev/null; then
  since="$current"
else
  since=$(git log --first-parent --diff-merges=first-parent --reverse --format=%H \
    -G "^CLOUD_ENV_VERSION=${current//./\\.}$" HEAD -- "$setup" | awk 'NR == 1')
fi

notes=$(mktemp)
bump=patch
count=0

for commit in $(git log --first-parent --reverse --format=%H "${since}..HEAD"); do
  changed=$(git diff --name-only "${commit}^1" "$commit" | grep -vE '^(\.github/|tests/|README\.md$)' || true)
  [[ -z "$changed" ]] && continue

  pr=$(gh api "repos/${repository}/commits/${commit}/pulls" \
    --jq '[.[] | select(.merged_at != null)][0] | select(. != null) | [.number, .head.ref, .title] | @tsv' 2> /dev/null || true)

  if [[ -n "$pr" ]]; then
    IFS=$'\t' read -r number head title <<< "$pr"
    [[ "$head" == "$branch" ]] && continue
    echo "- ${title} (#${number}, \`${head}\`)" >> "$notes"
    if [[ "$head" == feat/* || "$title" =~ ^[Ff]eat ]]; then
      bump=minor
    fi
  else
    echo "- $(git log -1 --format=%s "$commit") (${commit:0:7})" >> "$notes"
  fi
  count=$((count + 1))
done

if [[ "$count" -eq 0 ]]; then
  close_pr "No change of the VM since ${current}: nothing to release."
fi

IFS=. read -r major minor patch <<< "${current#v}"
if [[ "$bump" == minor ]]; then
  version="v${major}.$((minor + 1)).0"
else
  version="v${major}.${minor}.$((patch + 1))"
fi

echo "Latest version ${current}, next ${version} (${bump}), ${count} change(s) of the VM."

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

git checkout -q -B "$branch"
sed -i.bak -E "s/^CLOUD_ENV_VERSION=.*/CLOUD_ENV_VERSION=${version}/" "$setup"
sed -i.bak -E "s/^  \"version\": \"v[^\"]*\"/  \"version\": \"${version}\"/" "$manifest"
rm -f "${setup}.bak" "${manifest}.bak"

git commit -q -am "release: cloud-env ${version}"
git push -q --force origin "$branch"

if [[ "${RELEASE_APP:-false}" == true ]]; then
  tests_note="The tests run on this pull request at every refresh."
else
  tests_note="The tests do not run on this pull request: it is opened with \`GITHUB_TOKEN\`, and the changes it releases ran them in their own pull requests."
fi

body=$(mktemp)
{
  echo "Merging this pull request releases **cloud-env ${version}** (${bump}, after ${current}): the release workflow tags the merge commit and creates the GitHub release."
  echo
  echo "> [!WARNING]"
  echo "> **After the merge, update the version in the Claude environment.** Nothing changes for the sessions until then. On claude.ai/code, edit the Navark environment, paste the \`environment-setup.sh\` of ${version} in **Setup script**, and save. The next session of every project builds a new snapshot, so merge once the changes below are ready for every project."
  echo
  echo "The only changes are \`CLOUD_ENV_VERSION\` in \`${setup}\` and \`version\` in \`${manifest}\`. Every merge to \`${base}\` refreshes this pull request. For a major or another number, edit both just before merging. ${tests_note}"
  echo
  echo "## Changes of the VM"
  echo
  cat "$notes"
} > "$body"

if [[ -n "$open_pr" ]]; then
  gh pr edit "$open_pr" --title "release: cloud-env ${version}" --body-file "$body"
  echo "Refreshed pull request #${open_pr}."
else
  gh pr create --base "$base" --head "$branch" --title "release: cloud-env ${version}" --body-file "$body"
fi
