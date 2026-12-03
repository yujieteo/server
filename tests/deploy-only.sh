#!/bin/sh
# Exercise sbin/deploy-only against a disposable /var/www/web root.
set -eu

root=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'chmod -R u+rwX "$tmp" 2>/dev/null || :; rm -rf -- "$tmp"' EXIT HUP INT TERM
mkdir -p "$tmp/web/site"
printf '%s\n' 'initial' > "$tmp/web/site/index.html"
printf '%s\n' 'stale' > "$tmp/web/site/old.html"

# Relocate only /var/www/web; keep all deploy-only logic intact.
sed "s@/var/www/web@$tmp/web@g" "$root/sbin/deploy-only" > "$tmp/deploy-only"
chmod +x "$tmp/deploy-only"

run_deploy() {
	cmd=$1
	tarball=$2
	SSH_ORIGINAL_COMMAND="$cmd" sh "$tmp/deploy-only" < "$tarball"
}

make_tar() {
	src=$1
	out=$2
	(cd "$src" && COPYFILE_DISABLE=1 tar -czf "$out" .)
}

# 1. Normal deploy replaces site and removes old files.
mkdir -p "$tmp/good/sub"
printf '%s\n' 'v2' > "$tmp/good/index.html"
printf '%s\n' 'hello' > "$tmp/good/sub/page.html"
make_tar "$tmp/good" "$tmp/good.tgz"
run_deploy site "$tmp/good.tgz"
[ "$(cat "$tmp/web/site/index.html")" = 'v2' ]
[ "$(cat "$tmp/web/site/sub/page.html")" = 'hello' ]
[ ! -e "$tmp/web/site/old.html" ]
[ ! -e "$tmp/web/.deploy.lock" ]

# 2. Bad command is refused.
if run_deploy sh "$tmp/good.tgz" 2>"$tmp/err"; then
	echo 'expected bad command to fail' >&2
	exit 1
fi
grep -q "use 'site'" "$tmp/err"

# 3. Symlink in tarball is rejected and live site stays intact.
mkdir -p "$tmp/sym"
printf '%s\n' 'evil' > "$tmp/sym/index.html"
ln -s /etc/passwd "$tmp/sym/leak"
make_tar "$tmp/sym" "$tmp/sym.tgz"
if run_deploy site "$tmp/sym.tgz" 2>"$tmp/err"; then
	echo 'expected symlink tarball to fail' >&2
	exit 1
fi
grep -q 'only regular files and folders' "$tmp/err"
[ "$(cat "$tmp/web/site/index.html")" = 'v2' ]
[ ! -e "$tmp/web/site.new" ]
[ ! -e "$tmp/web/.deploy.lock" ]

# 4. Missing index.html is rejected and live site stays intact.
mkdir -p "$tmp/noindex"
printf '%s\n' 'only other' > "$tmp/noindex/other.html"
make_tar "$tmp/noindex" "$tmp/noindex.tgz"
if run_deploy site "$tmp/noindex.tgz" 2>"$tmp/err"; then
	echo 'expected missing index.html to fail' >&2
	exit 1
fi
grep -q 'missing index.html' "$tmp/err"
[ "$(cat "$tmp/web/site/index.html")" = 'v2' ]
[ ! -e "$tmp/web/site.new" ]
[ ! -e "$tmp/web/.deploy.lock" ]

# 5. Recovery from leftover 0555 directories in site.new / site.old, and deploying a 0555 dir inside tarball.
mkdir -p "$tmp/web/site.new/ro" "$tmp/web/site.old/ro"
printf '%s\n' 'leftover' > "$tmp/web/site.new/ro/f"
printf '%s\n' 'leftover' > "$tmp/web/site.old/ro/f"
chmod 555 "$tmp/web/site.new/ro" "$tmp/web/site.new" "$tmp/web/site.old/ro" "$tmp/web/site.old"

mkdir -p "$tmp/ro_src/locked"
printf '%s\n' 'v3' > "$tmp/ro_src/index.html"
printf '%s\n' 'ok' > "$tmp/ro_src/locked/a.txt"
chmod 555 "$tmp/ro_src/locked"
make_tar "$tmp/ro_src" "$tmp/ro.tgz"
chmod 755 "$tmp/ro_src/locked"

run_deploy site "$tmp/ro.tgz"
[ "$(cat "$tmp/web/site/index.html")" = 'v3' ]
[ "$(cat "$tmp/web/site/locked/a.txt")" = 'ok' ]
[ -w "$tmp/web/site/locked" ]
[ ! -e "$tmp/web/site.old" ]

# 6. Concurrent deploy is rejected when lock exists, leaving live site intact.
mkdir "$tmp/web/.deploy.lock"
if run_deploy site "$tmp/good.tgz" 2>"$tmp/err"; then
	echo 'expected locked deploy to fail' >&2
	exit 1
fi
grep -q 'another deploy is running' "$tmp/err"
[ "$(cat "$tmp/web/site/index.html")" = 'v3' ]
rmdir "$tmp/web/.deploy.lock"

printf '%s\n' 'deploy-only: all safety checks passed'
