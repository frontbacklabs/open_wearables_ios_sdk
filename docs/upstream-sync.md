# Sync the fork with upstream

The weekly Paperclip routine brings `the-momentum/open_wearables_ios_sdk:master`
into `frontbacklabs/open_wearables_ios_sdk:master` through a PR. Read the
[fork-wins rules](../AGENTS.md#fork-wins-rules-upstream-sync-guardrails) before
starting.

## Check for incoming work and an existing PR

Start from a fresh clone, in a new working directory:

```bash
git clone https://github.com/frontbacklabs/open_wearables_ios_sdk.git
cd open_wearables_ios_sdk
git remote add upstream https://github.com/the-momentum/open_wearables_ios_sdk.git && git fetch upstream
git rev-list --count origin/master..upstream/master
gh pr list --state open --search "Sync fork with upstream"
```

If the count is `0`, stop; there is no sync PR to open. Check open PRs on the
fork, not upstream; pass `--repo frontbacklabs/open_wearables_ios_sdk` if
GitHub CLI doesn't resolve the fork from the working directory. If there is
already an open sync PR, record its URL on the run issue and stop instead
of opening a duplicate. If any setup or lookup command fails, resolve it
before continuing.

Record the incoming commits and any workflows newly added by upstream. Compare
workflows to the merge base so fork-only workflow files aren't misidentified:

```bash
git log --oneline origin/master..upstream/master
git diff --name-only --diff-filter=A origin/master...upstream/master -- .github/workflows/
```

## Merge on a sync branch

```bash
git switch -c "sync/upstream-$(date +%F)" origin/master
git merge upstream/master
```

Make a real merge commit on the sync branch so the upstream history is retained;
never rebase or use wholesale `-X theirs` or `--theirs` to resolve shared files.
For conflicts, preserve every fork-wins behavior and integrate the compatible
upstream changes. Check the result against the rules even for files that
auto-merged. If a resolution or equivalence is ambiguous in a rule area, stop
and flag the relevant files, symbols, and decision on the run issue.

If the merge changes a divergence, update `AGENTS.md` in the same PR. When the
upstream ref has an equivalent implementation, take it and delete the obsolete
rule rather than carrying both. Before opening the PR, confirm the branch
contains the two-parent merge commit, `AGENTS.md`, and `docs/upstream-sync.md`.

### First scheduled sync under this procedure

Compare incoming upstream `0bdbfc1` with the unmerged fork branch
`feat/16-womens-health-types` (`623b4d6`), and record the comparison and decision
in the sync PR:

```bash
git range-diff 623b4d6^..623b4d6 0bdbfc1^..0bdbfc1
```

Upstream `0bdbfc1` is a superset: it includes the fork branch's women's-health
types, uses the common basal-temperature unit path, and adds pregnancy and
post-pregnancy bleeding plus menopausal state and post-menopause bleeding.
Upstream equivalent exists — take upstream and drop the unmerged alternative
from the sync (do not cherry-pick it). Keep the fork's zone-offset fallback in
`Sources/OpenWearablesHealthSDK/Internal/Types.swift` and its existing
`CHANGELOG.md` entries alongside the upstream changes.

## Build and test on macOS

From the package root, use Xcode with an installed iPhone simulator. Replace
`<iPhone>` below with a listed device name (for example, `iPhone 17`):

```bash
xcodebuild -list
xcodebuild -scheme OpenWearablesHealthSDK -showdestinations
xcodebuild test -scheme OpenWearablesHealthSDK -destination 'platform=iOS Simulator,name=<iPhone>'
```

`xcodebuild test` builds the SDK and runs `OpenWearablesHealthSDKTests`. The
package targets iOS 15+ and uses iOS frameworks including HealthKit and UIKit,
so host `swift test` is not the verification command. Use Xcode 27 with an
iOS 27 simulator to exercise the iOS 27-gated cases. Record the actual command,
destination, and result; if macOS verification is unavailable, say that it
was not run rather than treating a Linux check as equivalent.

## Open the sync PR

Recheck for an open sync PR using the search above before opening a new one.
Push only the sync branch and open a PR to `master` titled
**Sync fork with upstream (YYYY-MM-DD)**, using the date in the branch name.
Include:

- The incoming upstream commits (SHA and subject).
- The conflicts and their resolutions, and how each fork-wins rule was
  preserved, adapted, or retired. State explicitly if there were no conflicts.
- Any new upstream `.github/workflows/*` files, or state that there were none.
- Build and test evidence, including anything not run and why.

Do not merge the PR, create a tag, or cut a release from the routine. A human
reviews and merges the sync PR. After it lands, follow with a normal
`X+fbl.N` release: update `CHANGELOG.md`, `OpenWearablesHealthSDK.podspec`, and
`OpenWearablesHealthSDK.sdkVersion` for the release, then bump the `ren-swift`
SwiftPM revision pin to the released commit.
