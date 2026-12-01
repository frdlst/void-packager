#!/bin/bash
# update.sh: for each listed package with a newer upstream version, or whose
# published build needs sonames no longer in common/shlibs, bump the template
# (or revbump it) on update/<pkg> (fresh from the current HEAD) and open or
# refresh an auto-merging PR. update.sh <pkg> does a single package.
# Runs as `builder` from the void-packages root, on master. Needs GH_TOKEN.
set -euo pipefail

if [ $# -eq 0 ]; then
	rc=0
	for pkg in $(grep -v '^[[:space:]]*#' "$(dirname "$0")/../packages.txt"); do
		# Separate process per package: set -e is ignored inside `|| rc=1` contexts.
		"$0" "$pkg" || { echo "::error::$pkg: update failed"; rc=1; }
		git checkout -qf master
	done
	exit $rc
fi

pkg=$1
template=srcpkgs/$pkg/template

# Git snapshots (_git=<repo>, optional _ref=, default HEAD) are versioned by
# the UTC committer date of the ref's commit, pinned in _commit=.
git=$(sed -n 's/^_git=//p' "$template")
if [ -n "$git" ]; then
	ref=$(sed -n 's/^_ref=//p' "$template")
	tmp=$(mktemp -d)
	trap 'rm -rf "$tmp"' EXIT
	git -C "$tmp" init -q
	git -C "$tmp" fetch -q --depth 1 --filter=tree:0 "$git" "${ref:-HEAD}"
	read -r commit new < <(TZ=UTC git -C "$tmp" log -1 --format='%H %cd' \
		--date=format-local:%Y%m%d.%H%M%S FETCH_HEAD)
	[ "$commit" != "$(sed -n 's/^_commit=//p' "$template")" ] || new=
else
	new=$(./xbps-src update-check "$pkg" | sed -n "s/^$pkg-.* -> $pkg-//p" | sort -V | tail -n1)
fi
if [ -n "$new" ]; then
	echo "$pkg: updating to $new"
	title="$pkg: update to $new."
	git checkout -qB "update/$pkg" master
	sed -i -e "s/^version=.*/version=$new/" -e "s/^revision=.*/revision=1/" "$template"
	[ -z "$git" ] || sed -i "s/^_commit=.*/_commit=$commit/" "$template"

	# xgensum can't handle per-arch checksums inside case blocks, so for every arch
	# hash each distfile and swap in the new sum. `show` (unlike show-avail) works
	# for nocross packages; archs without distfiles contribute nothing.
	# shortcut: plain sha256 only, no "@" content checksums; extend if a listed package uses them.
	declare -A sums
	for profile in common/cross-profiles/*.sh; do
		arch=$(basename "$profile" .sh)
		mapfile -t urls < <(./xbps-src -a "$arch" show "$pkg" | sed -n 's/^distfiles:\t*//p')
		mapfile -t old < <(./xbps-src -a "$arch" show "$pkg" | sed -n 's/^checksum:\t*//p')
		[ ${#urls[@]} -eq ${#old[@]} ] || { echo "$pkg/$arch: distfiles/checksum count mismatch" >&2; exit 1; }
		for i in "${!urls[@]}"; do
			u=${urls[i]%%>*}
			[ -n "${sums[$u]:-}" ] || sums[$u]=$(curl -fsSL "$u" | sha256sum | cut -d' ' -f1)
			sed -i "s/${old[i]}/${sums[$u]}/" "$template"
		done
	done
	[ ${#sums[@]} -gt 0 ] || { echo "$pkg: no distfiles found" >&2; exit 1; }
else
	# Upstream soname bumps break the published build without a new version.
	# Only check what the template would build: a newer template is pending a build.
	idx=$(mktemp -d)
	trap 'rm -rf "${tmp:-}" "$idx"' EXIT
	curl -fsSL -o "$idx/x86_64-repodata" https://github.com/frdlst/void-packager/releases/download/repo/x86_64-repodata
	show=$(./xbps-src show "$pkg")
	rev=$(sed -n 's/^revision:\t*//p' <<<"$show")
	want=$(sed -n 's/^version:\t*//p' <<<"$show")_$rev
	missing=
	for p in $(sed -n 's/^\(pkgname\|subpackages\):\t*//p' <<<"$show"); do
		q=(xbps-query -i --repository="$idx" -R "$p")
		[ "$("${q[@]}" -p pkgver 2>/dev/null)" = "$p-$want" ] || continue
		missing+=$("${q[@]}" -p shlib-requires |
			awk 'NR == FNR { if (!/^#/) have[$1]; next } !($1 in have) { printf " %s", $1 }' common/shlibs -)
	done
	if [ -z "$missing" ]; then
		echo "$pkg: up to date"
		exit 0
	fi
	echo "$pkg: revbump, published build needs$missing"
	title="$pkg: revbump for soname bumps."
	git checkout -qB "update/$pkg" master
	sed -i "s/^revision=.*/revision=$((rev + 1))/" "$template"
fi

# Only the template: setup.sh's set_mirror.sh leaves etc/xbps.d modified.
git commit -qm "$title" -- "$template"
git push -qf origin "update/$pkg"

repo=$GITHUB_REPOSITORY
num=$(gh pr list -R "$repo" --head "update/$pkg" --state open --json number -q '.[0].number')
if [ -n "$num" ]; then
	gh pr edit "$num" -R "$repo" --title "$title"
else
	gh pr create -R "$repo" --base master --head "update/$pkg" --title "$title" \
		--body "Automated update by [void-packager](https://github.com/frdlst/void-packager)."
fi
# Waits for the required `build` check (ruleset on master).
gh pr merge "update/$pkg" -R "$repo" --auto --rebase
