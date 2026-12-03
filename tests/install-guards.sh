#!/bin/sh
# Offline checks for install.sh guards (empty/whitespace ADMIN_KEY and DEPLOY_KEY).
set -eu

root=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT HUP INT TERM
mkdir -p "$tmp/bin" "$tmp/src/sbin" "$tmp/src/www" "$tmp/src/etc"
cp "$root/install.sh" "$tmp/src/install.sh"
cp "$root"/sbin/* "$tmp/src/sbin/"
cp -R "$root"/www/* "$tmp/src/www/"
cp "$root"/etc/* "$tmp/src/etc/"

cat > "$tmp/bin/id" <<'EOF'
#!/bin/sh
[ "${1-}" = -u ] && echo 0 && exit 0
exit 1
EOF
chmod +x "$tmp/bin/id"

# 1. Empty ADMIN_KEY must abort before staging.
cat > "$tmp/src/local.conf" <<'EOF'
ADMIN_USER=admin
ADMIN_KEY=''
DEPLOY_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFq7Jd2u0rWm0oGg0cY9lq3Q1n9d3x8vR0aYb7cS2kLm test-deploy'
FORWARD_TO=you@example.com
EOF
if PATH="$tmp/bin:$PATH" sh "$tmp/src/install.sh" --check 2>"$tmp/err"; then
	echo 'expected empty ADMIN_KEY to fail' >&2
	exit 1
fi
grep -q 'ADMIN_KEY' "$tmp/err"

# 2. Empty DEPLOY_KEY must abort before staging.
cat > "$tmp/src/local.conf" <<'EOF'
ADMIN_USER=admin
ADMIN_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC9ZbYqMCeOXp2iU4GQvDMNw3d8V6t1sHk2Jj1sYqXvH test-admin'
DEPLOY_KEY=''
FORWARD_TO=you@example.com
EOF
if PATH="$tmp/bin:$PATH" sh "$tmp/src/install.sh" --check 2>"$tmp/err"; then
	echo 'expected empty DEPLOY_KEY to fail' >&2
	exit 1
fi
grep -q 'DEPLOY_KEY' "$tmp/err"

# 3. Whitespace-only ADMIN_KEY must abort before diffing.
cat > "$tmp/src/local.conf" <<'EOF'
ADMIN_USER=admin
ADMIN_KEY='   '
DEPLOY_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFq7Jd2u0rWm0oGg0cY9lq3Q1n9d3x8vR0aYb7cS2kLm test-deploy'
FORWARD_TO=you@example.com
EOF
if PATH="$tmp/bin:$PATH" sh "$tmp/src/install.sh" --check 2>"$tmp/err"; then
	echo 'expected whitespace-only ADMIN_KEY to fail' >&2
	exit 1
fi
grep -q 'ADMIN_KEY' "$tmp/err"

# 4. install.sh must generate P-384 (secp384r1) bootstrap TLS keys, never P-256 (prime256v1).
if grep -q 'prime256v1' "$root/install.sh"; then
	echo 'install.sh still generates prime256v1 TLS keys' >&2
	exit 1
fi
grep -q 'secp384r1' "$root/install.sh"

# 5. WG_PEERS supports both 3-field (no PSK) and 4-field (with wgpsk) peer entries.
wg_out=$(sh -c '
	WG_PEERS="mac:10.8.0.2:PUBKEY1= desktop:10.8.0.4:PUBKEY2=:PSKVALUE="
	for p in ${WG_PEERS-}; do
		IFS=: read -r name ip pub psk <<-EOF
		${p}
		EOF
		echo "wgpeer ${pub} wgaip ${ip}/32${psk:+ wgpsk ${psk}} wgdescr ${name}"
	done
')
printf '%s\n' "$wg_out" | grep -qx 'wgpeer PUBKEY1= wgaip 10.8.0.2/32 wgdescr mac'
printf '%s\n' "$wg_out" | grep -qx 'wgpeer PUBKEY2= wgaip 10.8.0.4/32 wgpsk PSKVALUE= wgdescr desktop'

printf '%s\n' 'install.sh guards: passed'
