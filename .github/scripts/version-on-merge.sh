#!/usr/bin/env bash
# Runs after a pull request is merged into main.
#
#   - Normal PR (did not touch the <Version*> tags in the descriptor):
#       VersionRevision is incremented and committed back to main.
#   - Release PR (changed any <Version*> tag):
#       the version set in the PR is kept as-is, the commit is tagged with it
#       (e.g. 1.0.22.0) and a GitHub Release is created.
#
# Required environment:
#   PR_NUMBER, PR_BASE_SHA, PR_HEAD_SHA, MERGE_SHA
# Optional:
#   DESCRIPTOR   (default Descriptor/OMG.xml)
#   TARGET_BRANCH (default main)
#   REMOTE       (default origin)
#   SKIP_RELEASE (set to 1 to skip creating the GitHub Release)

set -euo pipefail

DESCRIPTOR="${DESCRIPTOR:-Descriptor/OMG.xml}"
TARGET_BRANCH="${TARGET_BRANCH:-main}"
REMOTE="${REMOTE:-origin}"
: "${PR_NUMBER:?}" "${PR_BASE_SHA:?}" "${PR_HEAD_SHA:?}" "${MERGE_SHA:?}"

FIELDS=(Major Minor Build Revision)

# Prints the descriptor version (Major.Minor.Build.Revision) at a commit,
# or of the working tree when no commit is given.
version_at() {
  local content
  if [[ $# -gt 0 ]]; then
    content=$(git show "$1:$DESCRIPTOR")
  else
    content=$(cat "$DESCRIPTOR")
  fi
  content=$(tr -d '\r' <<<"$content")
  local parts=() f v
  for f in "${FIELDS[@]}"; do
    v=$(sed -n "s#.*<Version$f>\([0-9][0-9]*\)</Version$f>.*#\1#p" <<<"$content" | head -n1)
    [[ -n "$v" ]] || { echo "::error::Version$f not found in $DESCRIPTOR" >&2; exit 1; }
    parts+=("$v")
  done
  (IFS=.; echo "${parts[*]}")
}

# Writes a Major.Minor.Build.Revision version into the working-tree descriptor.
# Only the numbers are replaced, so CRLF line endings are preserved.
write_version() {
  local IFS=. parts i
  read -r -a parts <<<"$1"
  for i in "${!FIELDS[@]}"; do
    sed -i -E "s#(<Version${FIELDS[$i]}>)[0-9]+(</Version${FIELDS[$i]}>)#\1${parts[$i]}\2#" "$DESCRIPTOR"
  done
}

version_gt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]; }

# Commits the descriptor on top of the latest main and pushes, retrying if
# main moved in the meantime. $1 = function that computes the new version
# from the current one, $2 = commit message prefix.
commit_on_main() {
  local compute="$1" message="$2" attempt current new
  for attempt in 1 2 3 4 5; do
    git fetch --quiet "$REMOTE" "$TARGET_BRANCH"
    git checkout --quiet -B "$TARGET_BRANCH" "$REMOTE/$TARGET_BRANCH"
    current=$(version_at)
    new=$("$compute" "$current")
    if [[ "$new" == "$current" ]]; then
      echo "Version already $current on $TARGET_BRANCH; nothing to commit."
      COMMITTED_SHA=$(git rev-parse HEAD)
      return 0
    fi
    write_version "$new"
    git add "$DESCRIPTOR"
    git commit --quiet -m "$message $new [skip ci]" -m "Triggered by #$PR_NUMBER."
    if git push --quiet "$REMOTE" "HEAD:$TARGET_BRANCH"; then
      echo "Pushed $current -> $new to $TARGET_BRANCH."
      COMMITTED_SHA=$(git rev-parse HEAD)
      return 0
    fi
    echo "Push rejected (attempt $attempt); $TARGET_BRANCH moved, retrying."
    sleep $((attempt * 3))
  done
  echo "::error::Could not push the version change to $TARGET_BRANCH." >&2
  exit 1
}

bump_revision() {
  local IFS=. p
  read -r -a p <<<"$1"
  echo "${p[0]}.${p[1]}.${p[2]}.$((p[3] + 1))"
}

# --- Is this a release PR? -------------------------------------------------
# Look only at the PR's own changes (merge-base...head), so changes that
# arrived on main in the meantime are not mistaken for an explicit version.
PR_DIFF=$(git diff "$PR_BASE_SHA...$PR_HEAD_SHA" -- "$DESCRIPTOR") || {
  echo "::error::Could not diff the PR ($PR_BASE_SHA...$PR_HEAD_SHA); is the PR head fetched?" >&2
  exit 1
}
if grep -Eq '^[+-][[:space:]]*<Version(Major|Minor|Build|Revision)>' <<<"$PR_DIFF"; then
  RELEASE_VERSION=$(version_at "$PR_HEAD_SHA")
  PREVIOUS_VERSION=$(version_at "$(git merge-base "$PR_BASE_SHA" "$PR_HEAD_SHA")")
  echo "Release PR: version set explicitly to $RELEASE_VERSION (was $PREVIOUS_VERSION)."

  # Safety checks before tagging.
  if git rev-parse -q --verify "refs/tags/$RELEASE_VERSION" >/dev/null; then
    echo "::error::Tag $RELEASE_VERSION already exists." >&2
    exit 1
  fi
  if ! version_gt "$RELEASE_VERSION" "$PREVIOUS_VERSION"; then
    echo "::error::Release version $RELEASE_VERSION is not higher than $PREVIOUS_VERSION." >&2
    exit 1
  fi
  LATEST_TAG=$(git tag --list | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1 || true)
  if [[ -n "$LATEST_TAG" ]] && ! version_gt "$RELEASE_VERSION" "$LATEST_TAG"; then
    echo "::error::Release version $RELEASE_VERSION is not higher than the latest release tag $LATEST_TAG." >&2
    exit 1
  fi

  # The merge can combine the PR's Major/Minor/Build with a Revision that the
  # bot bumped on main meanwhile (e.g. 1.0.22.3 instead of 1.0.22.0).
  # If so, restore the exact version from the PR and tag that commit instead.
  MERGED_VERSION=$(version_at "$MERGE_SHA")
  if [[ "$MERGED_VERSION" == "$RELEASE_VERSION" ]]; then
    TAG_SHA="$MERGE_SHA"
  else
    echo "Merged result has $MERGED_VERSION; restoring $RELEASE_VERSION."
    set_release() { echo "$RELEASE_VERSION"; }
    commit_on_main set_release "Set OMG version to"
    TAG_SHA="$COMMITTED_SHA"
  fi

  git tag -a "$RELEASE_VERSION" "$TAG_SHA" -m "OMG $RELEASE_VERSION (#$PR_NUMBER)"
  git push --quiet "$REMOTE" "refs/tags/$RELEASE_VERSION"
  echo "Tagged $TAG_SHA as $RELEASE_VERSION."

  if [[ "${SKIP_RELEASE:-0}" != 1 ]]; then
    NOTES_ARGS=(--generate-notes)
    [[ -n "$LATEST_TAG" ]] && NOTES_ARGS+=(--notes-start-tag "$LATEST_TAG")
    gh release create "$RELEASE_VERSION" --verify-tag --title "OMG $RELEASE_VERSION" "${NOTES_ARGS[@]}"
  fi
else
  echo "Normal PR: incrementing VersionRevision."
  commit_on_main bump_revision "Bump OMG version to"
fi
