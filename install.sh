#!/bin/sh
# One path: render the managed files into a stage tree, show how the live
# system differs from it, then copy what differs. --check stops after the diff.
set -eu
cd "$(dirname "$0")"
check=${1-}
case ${check} in '' | --check) ;; *) echo 'usage: sh install.sh [--check]' >&2; exit 2 ;; esac
[ "$(id -u)" -eq 0 ] || { echo 'install.sh needs root.' >&2; exit 1; }
. ./local.conf
: "${ADMIN_USER:?local.conf needs ADMIN_USER}" "${FORWARD_TO:?local.conf needs FORWARD_TO}"
: "${ADMIN_KEY:?local.conf needs ADMIN_KEY}" "${DEPLOY_KEY:?local.conf needs DEPLOY_KEY}"
[ -n "$(printf '%s\n' "${ADMIN_KEY}" | sed '/^[[:space:]]*$/d')" ] || { echo 'local.conf needs ADMIN_KEY' >&2; exit 1; }
[ -n "$(printf '%s\n' "${DEPLOY_KEY}" | sed '/^[[:space:]]*$/d')" ] || { echo 'local.conf needs DEPLOY_KEY' >&2; exit 1; }
d=teoyujie.org
dkim_key=$(sed -n 's/.* -k \([^" ]*\).*/\1/p' etc/smtpd.conf)
umask 022
# mktemp makes the folder for its owner alone, so the private files staged in it stay private.
w=$(mktemp -d)
trap 'rm -rf "${w}"' EXIT
t=${w}/root
: > "${w}/changed"
# The paths of an install that stopped before its restarts. Their services start again on the next install.
pending=/var/db/server-install-pending

# put MODE SOURCE TARGET stages a file of the repo. gen MODE TARGET stages its input.
put() { install -D -m "$1" "$2" "${t}$3"; }
gen() { mkdir -p "${t}${2%/*}"; cat > "${t}$2"; chmod "$1" "${t}$2"; }

for f in sbin/*; do put 755 "${f}" "/usr/local/${f}"; done
find www -type f > "${w}/www"
while read -r f; do put 644 "${f}" "/var/www/htdocs/server/${f#www/}"; done < "${w}/www"
while read -r mode source target; do put "${mode}" "etc/${source}" "${target}"; done <<EOF
600 pf.conf /etc/pf.conf
600 doas.conf /etc/doas.conf
644 sysctl.conf /etc/sysctl.conf
644 sshd_config /etc/ssh/sshd_config
644 httpd.conf /etc/httpd.conf
600 relayd.conf /etc/relayd.conf
644 acme-client.conf /etc/acme-client.conf
644 smtpd.conf /etc/mail/smtpd.conf
644 unbound.conf /var/unbound/etc/unbound.conf
644 crontab /etc/crontab
640 hostname.vio0 /etc/hostname.vio0
644 dhcpleased.conf /etc/dhcpleased.conf
644 resolv.conf /etc/resolv.conf
EOF
echo "${d}" | gen 644 /etc/myname
printf '%s\n' "${ADMIN_KEY}" | sed '/^[[:space:]]*$/d; s#^[[:space:]]*#from="10.8.0.0/24" #' | gen 644 "/etc/ssh/authorized_keys/${ADMIN_USER}"
[ -s "${t}/etc/ssh/authorized_keys/${ADMIN_USER}" ] || { echo 'local.conf needs ADMIN_KEY' >&2; exit 1; }
deploy_key=$(printf '%s\n' "${DEPLOY_KEY}" | sed '/^[[:space:]]*$/d; q')
[ -n "${deploy_key}" ] || { echo 'local.conf needs DEPLOY_KEY' >&2; exit 1; }
echo "from=\"10.8.0.0/24\",restrict,command=\"/usr/local/sbin/deploy-only\" ${deploy_key}" | gen 644 /etc/ssh/authorized_keys/deploy
for a in contact postmaster ${ALIASES-}; do echo "${a}@${d} ${FORWARD_TO}"; done | gen 644 /etc/mail/virtual
{
	sed '/^# BEGIN teoyujie.org/,/^# END teoyujie.org/d' /etc/mail/aliases
	echo '# BEGIN teoyujie.org (install.sh writes this block)'
	echo 'root: contact'
	echo "contact: ${FORWARD_TO}"
	for a in ${ALIASES-}; do echo "${a}: contact"; done
	echo '# END teoyujie.org'
} | gen 644 /etc/mail/aliases
{ grep -v ssh-alert /etc/syslog.conf; printf 'auth.info\t|/usr/local/sbin/ssh-alert\n'; } | gen 644 /etc/syslog.conf
# The server keeps its WireGuard key. A new server makes one.
{
	key=$(awk '$1 == "wgkey" { print $2 }' /etc/hostname.wg0 2>/dev/null) || key=
	echo "wgkey ${key:-$(openssl rand -base64 32)}"
	echo 'wgport 51820'
	echo 'inet 10.8.0.1/24'
	for p in ${WG_PEERS-}; do
		IFS=: read -r name ip pub psk <<-EOF
		${p}
		EOF
		echo "wgpeer ${pub} wgaip ${ip}/32${psk:+ wgpsk ${psk}} wgdescr ${name}"
	done
	echo up
} | gen 600 /etc/hostname.wg0

# The diff. Each differing file goes on the list that the copy and the service actions read.
(cd "${t}" && find . -type f) | sed 's/^\.//' | sort > "${w}/files"
while read -r f; do
	next="$(stat -f %Lp "${t}${f}") root"
	if [ ! -e "${f}" ]; then
		echo "new: ${f}"
	elif ! cmp -s "${f}" "${t}${f}"; then
		case ${f} in
		/etc/hostname.wg0) echo "changed, content private: ${f}" ;;
		*) diff -u -L "${f} (live)" -L "${f} (next)" "${f}" "${t}${f}" || [ "$?" -eq 1 ] ;;
		esac
	elif [ "$(stat -f '%Lp %Su' "${f}")" != "${next}" ]; then
		echo "mode and owner: ${f} is $(stat -f '%Lp %Su' "${f}"), next ${next}"
	else
		continue
	fi
	echo "${f}" >> "${w}/changed"
done < "${w}/files"
# These two folders hold only what the repo puts there.
for dir in /usr/local/sbin /var/www/htdocs/server; do
	[ ! -d "${dir}" ] || find "${dir}" -type f
done > "${w}/live"
while read -r f; do
	[ -e "${t}${f}" ] || { echo "remove: ${f}"; echo "${f}" >> "${w}/changed"; }
done < "${w}/live"
# Such a file can match the repo already while its service still runs the old config.
if [ -s "${pending}" ]; then
	while read -r f; do
		grep -qxF "${f}" "${w}/changed" || { echo "restart pending from an install that stopped: ${f}"; echo "${f}" >> "${w}/changed"; }
	done < "${pending}"
fi

# A change of WireGuard over SSH would cut the session that makes it.
# An install stops here, before ensure makes anything. A check goes on, to show the whole plan.
wg=0
if [ -e /etc/hostname.wg0 ] && ! cmp -s /etc/hostname.wg0 "${t}/etc/hostname.wg0"; then
	case $(tty || :) in /dev/ttyC* | /dev/console) wg=1 ;; *) wg=3; echo 'The WireGuard peers would change. Run install.sh on the console of the server.' ;; esac
fi
[ "${wg}" -ne 3 ] || [ -n "${check}" ] || exit 3

# ensure WHAT TEST MAKE runs MAKE unless TEST holds. With --check it only names WHAT.
ensure() {
	if eval "$2" > /dev/null 2>&1; then return; fi
	echo "make: $1" | tee -a "${w}/changed"
	[ -n "${check}" ] || eval "$3"
}
folder() { ensure "folder $3 of $1, mode $2" "[ \"\$(stat -f '%Su %Lp' $3)\" = '$1 $2' ]" "install -d -o $1 -m $2 $3"; }

ensure "user ${ADMIN_USER}" "id ${ADMIN_USER}" "useradd -m -G wheel -s /bin/ksh ${ADMIN_USER}"
ensure "doas password of ${ADMIN_USER}" "grep -q '^${ADMIN_USER}:[^*]' /etc/master.passwd" "passwd ${ADMIN_USER}"
ensure 'user deploy' 'id deploy' 'useradd -m -s /bin/sh deploy'
ensure 'user _feed' 'id _feed' 'useradd -d /var/empty -s /sbin/nologin -c "Feed jobs" _feed'
ensure 'package opensmtpd-filter-dkimsign' "pkg_info -qe 'opensmtpd-filter-dkimsign-*'" 'pkg_add -I opensmtpd-filter-dkimsign'
folder root 755 /etc/ssh/authorized_keys
folder "${ADMIN_USER}" 700 "/home/${ADMIN_USER}/.ssh"
folder root 755 /home/deploy/.ssh
folder deploy 755 /var/www/web
folder _feed 755 /var/www/feed
folder root 755 /var/www/files
folder root 755 /var/www/status
folder "${ADMIN_USER}" 755 /var/www/files/f
folder _dkimsign 700 /etc/mail/dkim
ensure 'site folder' '[ -d /var/www/web/site ]' 'install -d -o deploy -m 755 /var/www/web/site'
ensure 'TLS key and a one-day certificate, which acme-client replaces' "[ -e /etc/ssl/${d}.fullchain.pem ]" \
	"(umask 077; openssl ecparam -genkey -name secp384r1 -out /etc/ssl/private/${d}.key) && openssl req -x509 -new -key /etc/ssl/private/${d}.key -days 1 -subj /CN=${d} -out /etc/ssl/${d}.fullchain.pem"
ensure 'TLS key and a one-day certificate for Lattice, which acme-client replaces' "[ -e /etc/ssl/lattice.${d}.fullchain.pem ]" \
	"(umask 077; openssl ecparam -genkey -name secp384r1 -out /etc/ssl/private/lattice.${d}.key) && openssl req -x509 -new -key /etc/ssl/private/lattice.${d}.key -days 1 -subj /CN=lattice.${d} -out /etc/ssl/lattice.${d}.fullchain.pem"
ensure 'SRS key' '[ -e /etc/mail/srs.conf ]' '(umask 077; echo "srs key $(openssl rand -hex 32)" > /etc/mail/srs.conf)'
ensure 'DKIM key' "[ -e ${dkim_key} ]" "(umask 077; openssl genrsa -out ${dkim_key} 2048 2> /dev/null) && chown _dkimsign ${dkim_key}"
ensure 'empty DNS blocklist' '[ -e /var/unbound/etc/blocklist.conf ]' 'install -m 644 /dev/null /var/unbound/etc/blocklist.conf'
ensure 'DNSSEC root key' '[ -e /var/unbound/db/root.key ]' 'unbound-anchor || [ -s /var/unbound/db/root.key ]; chown _unbound /var/unbound/db/root.key'
ensure 'httpd, relayd, smtpd and unbound start at boot' '[ "$(rcctl ls on | grep -cxE "httpd|relayd|smtpd|unbound")" -eq 4 ]' 'rcctl enable httpd relayd smtpd unbound'
ensure 'process accounting on: it marks a program that breaks its pledge or its unveil' 'rcctl ls on | grep -qx accounting' 'rcctl enable accounting && accton /var/account/acct'

# The staged configs must load before any of them is copied.
bad=0
valid() {
	"$@" > "${w}/out" 2>&1 || { echo "config check failed: $*"; cat "${w}/out"; bad=1; [ -n "${check}" ] || exit 1; }
}
valid sshd -t -f "${t}/etc/ssh/sshd_config"
valid httpd -n -f "${t}/etc/httpd.conf"
# relayd loads its certificates while it checks. A check runs before ensure makes them, so a missing one gets a stand-in here.
cp "${t}/etc/relayd.conf" "${w}/relayd.conf"
for name in ${d} lattice.${d}; do
	[ ! -e "/etc/ssl/${name}.fullchain.pem" ] || continue
	(umask 077; openssl ecparam -genkey -name secp384r1 -out "${w}/${name}.key" 2> /dev/null)
	openssl req -x509 -new -key "${w}/${name}.key" -days 1 -subj "/CN=${name}" -out "${w}/${name}.pem"
	sed -i -e "s#/etc/ssl/${name}.fullchain.pem#${w}/${name}.pem#" -e "s#/etc/ssl/private/${name}.key#${w}/${name}.key#" "${w}/relayd.conf"
done
valid relayd -n -f "${w}/relayd.conf"
# smtpd reads its tables while it checks, and on a new server they are only in the stage tree yet.
sed "s#file:/etc/mail/#file:${t}/etc/mail/#" "${t}/etc/mail/smtpd.conf" > "${w}/smtpd.conf"
valid smtpd -n -f "${w}/smtpd.conf"
valid unbound-checkconf "${t}/var/unbound/etc/unbound.conf"
valid acme-client -n -f "${t}/etc/acme-client.conf"
valid pfctl -nf "${t}/etc/pf.conf"
if [ "${bad}" -ne 0 ]; then
	exit 1
fi
[ -s "${w}/changed" ] || echo 'No drift.'
[ "${wg}" -ne 3 ] || exit 3
[ -z "${check}" ] || exit 0

# The list goes to disk before the first copy, and leaves it only once every service has started again.
grep '^/' "${w}/changed" > "${pending}" || :
# The copy. mkdir -p leaves a folder that is already there as it is; install -D would reset its mode.
while read -r f; do
	case ${f} in
	/*) if [ -e "${t}${f}" ]; then mkdir -p "${f%/*}"; install -S -m "$(stat -f %Lp "${t}${f}")" "${t}${f}" "${f}"; else rm -f "${f}"; fi ;;
	*) ;;
	esac
done < "${w}/changed"
find /var/www/htdocs/server -depth -type d -empty -exec rmdir {} +

# wg0 comes first: smtpd and unbound listen on its address.
if [ "${wg}" -eq 1 ]; then ifconfig wg0 destroy; fi
if ! ifconfig wg0 > /dev/null 2>&1; then sh /etc/netstart wg0; fi

# Each service starts again only when a file of its own changed.
while read -r paths action; do
	if grep -qE "^(${paths})" "${w}/changed"; then eval "${action}"; fi
done <<EOF
/etc/myname hostname ${d}
/etc/sysctl.conf sysctl -q \$(grep -vE '^[[:space:]]*(#|\$)' /etc/sysctl.conf)
/etc/pf.conf pfctl -f /etc/pf.conf
/etc/dhcpleased.conf rcctl restart dhcpleased
/etc/hostname.vio0 sh /etc/netstart vio0
/etc/ssh/ rcctl restart sshd
/etc/syslog.conf|/usr/local/sbin/ssh-alert rcctl restart syslogd
/etc/httpd.conf rcctl restart httpd
/etc/relayd.conf rcctl restart relayd
/etc/mail/ rcctl restart smtpd
/var/unbound/ rcctl restart unbound
EOF
# A run that stopped half way can leave a service down with no file left to change.
for service in httpd relayd smtpd unbound; do rcctl check "${service}" > /dev/null || rcctl start "${service}"; done
rm -f "${pending}"
[ -s /var/unbound/etc/blocklist.conf ] || /usr/local/sbin/blocklist-update
echo "Done. WireGuard public key of the server: $(ifconfig wg0 | awk '$1 == "wgpubkey" { print $2 }')"
