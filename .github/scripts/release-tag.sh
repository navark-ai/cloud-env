#!/usr/bin/env bash
# Tags the versions merged into main. Run by .github/workflows/release.yml on every push
# to main, with the tags fetched (fetch-depth: 0).
#
# Every CLOUD_ENV_VERSION that a commit of main set in environment-setup.sh since the
# latest stable tag, and that is newer than it, gets its tag on that commit (the merge of
# its release pull request), then a GitHub release with the notes of its pull requests
# and the reminder to update the Claude environment. A pending run that GitHub replaced
# with a newer one therefore loses no version, and a rerun creates a release a failed run
# left out.
#
# Env: GITHUB_SHA, GITHUB_REPOSITORY, GH_TOKEN, GITHUB_STEP_SUMMARY (optional).
set -euo pipefail

setup=environment-setup.sh
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

stable_tags() { git tag -l 'v*' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true; }
newest() { printf '%s\n' "$@" | sort -V | tail -n1; }

latest=$(stable_tags | sort -V | tail -n1)
current=$(grep -oE '^CLOUD_ENV_VERSION=v[0-9]+\.[0-9]+\.[0-9]+$' "$setup" | cut -d= -f2 || true)

if [[ -z "$current" ]]; then
  echo "::error::${setup} sets no CLOUD_ENV_VERSION=vX.Y.Z."
  exit 1
fi

if [[ -n "$latest" ]] && ! git rev-parse -q --verify "refs/tags/${current}" > /dev/null \
  && [[ "$(newest "$latest" "$current")" != "$current" ]]; then
  echo "::error::${setup} sets ${current}, which is not newer than ${latest}."
  exit 1
fi

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

# The versions set on the first-parent history of main since the latest tag, oldest first.
range="$GITHUB_SHA"
[[ -n "$latest" ]] && range="${latest}..${GITHUB_SHA}"
versions=$(git log --first-parent --diff-merges=first-parent --reverse -p --format= "$range" -- "$setup" \
  | grep -oE '^\+CLOUD_ENV_VERSION=v[0-9]+\.[0-9]+\.[0-9]+$' | cut -d= -f2 | awk '!seen[$0]++' || true)

released=()

for tag in $versions; do
  if git rev-parse -q --verify "refs/tags/${tag}" > /dev/null; then
    continue
  fi
  if [[ -n "$latest" && "$(newest "$latest" "$tag")" != "$tag" ]]; then
    continue
  fi

  commit=$(git log --first-parent --diff-merges=first-parent --reverse --format=%H \
    -G "^CLOUD_ENV_VERSION=${tag//./\\.}$" "$range" -- "$setup" | awk 'NR == 1')
  commit="${commit:-$GITHUB_SHA}"

  git tag -a "$tag" -m "cloud-env ${tag}" "$commit"
  git push -q origin "refs/tags/${tag}"
  echo "Tagged ${tag} on ${commit}."
  released+=("$tag")
done

# A GitHub release for every tag this workflow created that has none yet: the ones just
# tagged, and those a failed or replaced run left out.
candidates=$(git for-each-ref --sort=v:refname --format='%(refname:short) %(taggername)' 'refs/tags/v*' \
  | awk '$2 == "github-actions[bot]" { print $1 }' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true)
repository="${GITHUB_REPOSITORY:-navark-ai/cloud-env}"

for tag in $candidates; do
  if gh release view "$tag" > /dev/null 2>&1; then
    continue
  fi

  previous=$(stable_tags | sort -V | awk -v tag="$tag" '$0 == tag { print prev; exit } { prev = $0 }')
  reminder="> [!WARNING]
> **Update the version in the Claude environment.** Nothing changes for the sessions until then. On claude.ai/code, edit the Navark environment, paste the [\`environment-setup.sh\` of ${tag}](https://github.com/${repository}/blob/${tag}/environment-setup.sh) in **Setup script**, and save. The next session of every project builds a new snapshot with ${tag}."

  args=(--title "cloud-env ${tag}" --notes "$reminder" --generate-notes --verify-tag)
  [[ -n "$previous" ]] && args+=(--notes-start-tag "$previous")
  [[ "$tag" == "$(stable_tags | sort -V | tail -n1)" ]] && args+=(--latest)

  gh release create "$tag" "${args[@]}"
  echo "Released ${tag}."

  echo "::warning title=Update the Claude environment to ${tag}::Edit the Navark environment on claude.ai/code and paste the environment-setup.sh of ${tag} in Setup script. Until then, the sessions keep the previous version."
  {
    echo "## cloud-env ${tag} is tagged"
    echo
    echo "> [!WARNING]"
    echo "> Update the version in the Claude environment: on claude.ai/code, edit the Navark environment, paste the \`environment-setup.sh\` of ${tag} in **Setup script**, and save. Until then, the sessions keep the previous version. The next session of every project then builds a new snapshot."
    echo
  } >> "$summary"
done

if [[ ${#released[@]} -eq 0 ]]; then
  echo "No new version."
fi
