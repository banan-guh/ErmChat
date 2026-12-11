#!/usr/bin/env bash
# Cuts a release: checks CHANGELOG.md, drafts the GitHub release notes for
# editing while format, analyze and test run in the background, then bumps
# pubspec on develop, fast-forwards main to it, tags, publishes, closes the
# fixed-next issues and watches the store build. Nothing is pushed unless
# the preflight passes.
# Usage: tool/release.sh [x.y.z] [build]   (default: the next patch and build)
set -euo pipefail
cd "$(dirname "$0")/.."
REPO=banan-guh/ErmChat

die() { echo "release: $*" >&2; exit 1; }
ask() { read -r -p "$1 [y/N] " a; [[ $a == [yY]* ]]; }

[[ -z "$(git status --porcelain)" ]] || die "working tree is not clean"
gh auth status > /dev/null 2>&1 || die "gh is not signed in"
git fetch -q origin
# Releases come from develop; the preflight below checks the tree that ships.
git switch -q develop || die "cannot switch to develop"

# Tests are the slow half of the preflight, so a passing run is reused for
# identical code. The key covers the content of the files that decide them:
# a version bump or a notes edit reruns nothing, any source change does.
CODE_KEY="$(git ls-files -s -- lib test pubspec.lock | sha256sum | cut -d' ' -f1)"
TEST_CACHE="$(git rev-parse --git-dir)/release-test-ok"
if [[ -f $TEST_CACHE && "$(cat "$TEST_CACHE")" == "$CODE_KEY" ]]; then
  TEST_CACHED=1
else
  TEST_CACHED=0
fi

# Tags come from GitHub: local ones can be stale after a history rewrite.
remote_tags() {
  git ls-remote --tags --refs origin 'v*' | sed 's|.*refs/tags/||' | sort -V
}
PREV="$(remote_tags | tail -1)"
git fetch -q origin "refs/tags/$PREV:refs/tags/$PREV" ||
  die "local $PREV differs from GitHub's"
CUR="$(git show origin/main:pubspec.yaml | sed -nE 's/^version:[[:space:]]*//p' | head -1)"
NAME="${CUR%%+*}"
BUILD="${CUR##*+}"
IFS=. read -r MAJOR MINOR PATCH <<< "$NAME"
VERSION="${1:-$MAJOR.$MINOR.$((PATCH + 1))}"
TAG="v$VERSION"
NEXT_BUILD="${2:-$((BUILD + 1))}"
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must be x.y.z"
[[ $NEXT_BUILD =~ ^[0-9]+$ ]] || die "build must be a number"
((NEXT_BUILD > BUILD)) || die "build must be higher than $BUILD"
remote_tags | grep -qx "$TAG" && die "$TAG already exists"

# CHANGELOG.md is the Play and TestFlight notes. CI checks the same rules.
CHANGELOG="$(git show develop:CHANGELOG.md)"
[[ -n $CHANGELOG ]] || die "CHANGELOG.md is empty"
CHARS="$(git show develop:CHANGELOG.md | wc -m)"
((CHARS <= 500)) || die "CHANGELOG.md is $CHARS characters; Play allows 500"
git diff --quiet "$PREV" develop -- CHANGELOG.md &&
  die "CHANGELOG.md is unchanged since $PREV"
ITEMS="$(grep -c '^- ' <<< "$CHANGELOG" || true)"
if ((ITEMS < 3)); then
  ask "CHANGELOG.md lists $ITEMS changes, under the floor of 3. Release anyway?" ||
    exit 1
fi

echo "$PREV -> $TAG (build $NEXT_BUILD)"
echo
echo "$CHANGELOG"
echo

# The draft: commit titles since the last release, sorted into the usual
# sections, and the issues waiting on this release.
titles() {
  git log --no-merges --format=%s "$PREV..develop" |
    sed -nE "s/^($1): (.*)/- \2/p"
}
section() { [[ -z $2 ]] || printf '%s\n\n%s\n\n' "$1" "$2"; }
# A big release is written by hand: its categories come as bare headings.
COMMITS="$(git rev-list --count --no-merges "$PREV..develop")"
category() {
  if ((COMMITS >= 20)); then printf '%s\n\n' "$1"; else section "$1" "$2"; fi
}
FIXES="$(titles fix)"
FEATS="$(titles feat)"
ALSO="$(titles 'perf|refactor|style')"
ISSUES="$(gh issue list -R "$REPO" --label fixed-next --state open \
  --json number,title -q '.[] | "\(.number)\t\(.title)"')"
ISSUE_LINES="$(cut -f1,2 --output-delimiter=', ' <<< "$ISSUES" |
  sed -E '/^$/d; s/^/- issue #/')"
[[ $VERSION == *.0 ]] && INTRO="feature drop." || INTRO="small patch:"

NOTES="$(git rev-parse --git-dir)/RELEASE_NOTES-$TAG.md"
{
  echo "// Lines starting with // are dropped. Write the intro, trim the lists."
  echo "// CHANGELOG.md:"
  sed 's|^|//   |' <<< "$CHANGELOG"
  ((COMMITS < 20)) || echo "// $COMMITS commits since $PREV: git log $PREV..develop"
  echo "$INTRO"
  echo
  echo "---"
  echo "### What Happened: ###"
  category "Architecture / Correctness Fixes" "$FIXES"
  category "New Features" "$FEATS"
  category "Also Fixed" "$ALSO"
  section "issues (fixed):" "$ISSUE_LINES"
  echo
  echo "**Full Changelog**: https://github.com/$REPO/compare/$PREV...$TAG"
} > "$NOTES"

# Preflight runs while the notes are edited, so a release does not wait on
# it twice. Publish waits for all three; a failure prints the log and stops.
LOGS="$(mktemp -d)"
trap 'rm -rf "$LOGS"' EXIT
echo "release: preflight running in the background"
(
  git ls-files '*.dart' | grep -v '^lib/l10n/app_localizations' |
    xargs -r dart format --output=none --set-exit-if-changed
) > "$LOGS/format.log" 2>&1 &
FORMAT_PID=$!
flutter analyze > "$LOGS/analyze.log" 2>&1 &
ANALYZE_PID=$!
if ((TEST_CACHED)); then
  echo "release: tests already passed for this code; no rerun"
else
  flutter test > "$LOGS/test.log" 2>&1 &
  TEST_PID=$!
fi

"${EDITOR:-nano}" "$NOTES"
sed -i '/^\/\//d' "$NOTES"
echo
cat "$NOTES"
echo

# The gate: no tag, push or release until the tree that ships is clean.
wait_check() {
  local pid=$1 name=$2 log=$3
  if wait "$pid"; then
    echo "release: $name ok"
    return 0
  fi
  echo "release: $name failed" >&2
  tail -n 60 "$log" >&2
  return 1
}
# The test run is the long one: meter it from the reporter's progress lines
# instead of leaving the terminal silent. Not a TTY falls back to plain wait.
wait_test() {
  local pid=$1 log=$2 spin='|/-\' i=0 line head count name start=$SECONDS
  if [[ ! -t 1 ]]; then
    wait_check "$pid" test "$log"
    return
  fi
  while kill -0 "$pid" 2>/dev/null; do
    line="$(grep -aE '^[0-9]{2}:[0-9]{2} \+[0-9]+' "$log" 2>/dev/null | tail -1)"
    if [[ -n $line ]]; then
      head="${line%%: *}"
      count="${head##* }"
      name="${line#*: }"
      name="${name#*: }"
      printf '\r\033[Krelease: test %s %3ss %s  %.64s' "${spin:i++%4:1}" "$((SECONDS - start))" "$count" "$name"
    else
      printf '\r\033[Krelease: test %s %3ss starting' "${spin:i++%4:1}" "$((SECONDS - start))"
    fi
    sleep 0.5
  done
  printf '\r\033[K'
  wait "$pid"
  if (($? == 0)); then
    echo "release: test ok"
    return 0
  fi
  echo "release: test failed" >&2
  tail -n 60 "$log" >&2
  return 1
}
preflight_test() {
  if ((TEST_CACHED)); then
    echo "release: test ok (cached)"
    return 0
  fi
  wait_test "$TEST_PID" "$LOGS/test.log" || return 1
  printf '%s\n' "$CODE_KEY" > "$TEST_CACHE"
}
echo "release: waiting for the preflight"
wait_check "$FORMAT_PID" format "$LOGS/format.log" &&
  wait_check "$ANALYZE_PID" analyze "$LOGS/analyze.log" &&
  preflight_test ||
  die "preflight failed; nothing pushed"

ask "Publish $TAG with these notes?" || die "stopped; nothing changed"

# Main only fast-forwards to develop. Weblate's merges land on main, so
# develop takes them first, and the push refuses anything but a fast-forward.
git switch -q develop
git merge -q --ff-only origin/develop || die "develop has diverged from GitHub's"
if ! git merge -q --no-edit origin/main; then
  git merge --abort
  die "main does not merge cleanly into develop"
fi
# F-Droid reads "What's new" from fastlane changelogs keyed by the split APK
# version code (build * 10 + ABI). Keep only the current release's files.
mkdir -p fastlane/metadata/android/en-US/changelogs
rm -f fastlane/metadata/android/en-US/changelogs/*.txt
for abi in 1 2 3; do
  printf '%s\n' "$CHANGELOG" \
    > "fastlane/metadata/android/en-US/changelogs/$((NEXT_BUILD * 10 + abi)).txt"
done
git add -A fastlane/metadata/android/en-US/changelogs
# Re-cutting the same build after a rollback regenerates identical files;
# an empty commit would abort the script before the version bump.
if git diff --cached --quiet; then
  echo "release: f-droid changelogs already current"
else
  git commit -q -m "chore: add f-droid changelogs"
fi
sed -i -E "s/^version:.*/version: $VERSION+$NEXT_BUILD/" pubspec.yaml
git commit -q -am "Version $TAG"
# Local main must fast-forward before anything is pushed, so a stale branch
# cannot silently drop commits.
git fetch -q . develop:main ||
  die "local main cannot fast-forward to develop; nothing pushed"
git tag "$TAG"
git push -q origin develop develop:main "$TAG"
gh release create "$TAG" -R "$REPO" --title "$TAG beta" --notes-file "$NOTES" \
  --verify-tag || die "GitHub release was not created; notes are in $NOTES"

while IFS=$'\t' read -r number _; do
  [[ -n $number ]] || continue
  gh issue close "$number" -R "$REPO" --comment "Out in $TAG."
  gh issue edit "$number" -R "$REPO" --remove-label fixed-next > /dev/null
done <<< "$ISSUES"

ask "Watch the store build?" || exit 0
sleep 10
RUN="$(gh run list -R "$REPO" -w main.yml --branch "$TAG" -L 1 \
  --json databaseId -q '.[0].databaseId')"
[[ -n $RUN ]] || die "no build found for $TAG"
until gh run watch "$RUN" -R "$REPO" --exit-status; do
  ask "The build failed. Rerun the failed jobs?" || exit 1
  gh run rerun "$RUN" -R "$REPO" --failed
  sleep 10
done
echo "$TAG is out."
