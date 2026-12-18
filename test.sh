#!/bin/sh
# Two sets of checks, one for each place a fault can show:
#   sh test.sh [DEPLOY_KEY]   on the server, as root, from the source folder (./apply --test runs it).
#                             With DEPLOY_KEY it also deploys test pages, which replaces the site.
#   sh test.sh --outside [ADDRESS]   on any other machine: what the internet sees, and what a VPN peer sees.
#                             ADDRESS tests a server that DNS does not point at yet.
cd "$(dirname "$0")" || exit 1
fails=0
t() {
	label=$1
	shift
	if "$@" > /dev/null 2>&1; then echo "ok   ${label}"; else echo "FAIL ${label}"; fails=$((fails + 1)); fi
}
not() {
	! "$@"
}
is_eq() {
	want=$1
	shift
	got=$("$@")
	[ "${got}" = "${want}" ]
}
# Both sets ask the web server the same questions: the server at its public address, an outside machine by name.
get() {
	printf 'GET %s HTTP/1.0\r\nHost: %s\r\n\r\n' "$2" "$1" |
		openssl s_client -quiet -connect "${web}:443" -servername "$1" 2> /dev/null | tr -d '\r'
}
status() {
	# The sleep keeps stdin open: the nc of macOS can quit at its end, before the answer comes.
	if [ "$1" = 80 ]; then { printf 'GET %s HTTP/1.0\r\nHost: %s\r\n\r\n' "$3" "$2"; sleep 1; } | nc -w 10 "${web}" 80 | tr -d '\r'; else get "$2" "$3"; fi |
		awk 'NR == 1 { s = $2 } /^Location:/ { l = $2 } END { print s, l }'
}
# grep reads to the end: a client that stops early can leave openssl waiting.
has_header() {
	get teoyujie.org "$1" | grep -i "^$2"
}
has_body() {
	get teoyujie.org "$1" | grep -F "$2"
}
# relayd picks the certificate by the name the client asks for.
certificate_names() {
	openssl s_client -connect "${web}:443" -servername "$1" < /dev/null 2> /dev/null | openssl x509 -noout -subject | grep -q "CN *= *$2\$"
}
web_checks() {
	for u in / /.well-known/security.txt /contact.gpg /.well-known/openpgpkey/hu/dj3498u4hyyarh35rkjfnghbjxug6b19; do
		t "web: ${u}" is_eq '200 ' status 443 teoyujie.org "${u}"
	done
	t "web: a missing page is 404" is_eq '404 ' status 443 teoyujie.org /no-such-page.html
	# The site build makes the error pages. Test pages from a test deploy have none, so on the server this needs the folder.
	if [ ! -d /var/www/web ] || [ -f /var/www/web/site/errdocs/404.html ]; then
		t "web: a missing page has the site's look" has_body /no-such-page.html 'href="/style.css"'
		t "web: /f/ errors have the site's look" has_body /f/ 'href="/style.css"'
	fi
	t "web: HSTS is on" has_header / 'Strict-Transport-Security: max-age=31536000'
	t "web: nosniff is on" has_header / X-Content-Type-Options:
	t "web: no referrer" has_header / "Referrer-Policy: no-referrer"
	t "web: no framing by others" has_header / "X-Frame-Options: SAMEORIGIN"
	t "web: pages load only from this site" has_header / "Content-Security-Policy: default-src 'self'"
	t "web: no page may run an inline script or style" not has_header / "Content-Security-Policy:.*unsafe-inline"
	# Only the speed reader connects to another host, and only to arxiv.org. The site build makes that page, so on the server this needs it.
	t "web: other pages connect only to this site" not has_header / "Content-Security-Policy:.*connect-src"
	if [ ! -d /var/www/web ] || [ -f /var/www/web/site/speed-read/index.html ]; then
		t "web: the speed reader may get a paper from arxiv.org" has_header /speed-read/ "Content-Security-Policy: default-src 'self'; connect-src 'self' https://arxiv.org;"
		t "web: the speed reader may run no inline script or style" not has_header /speed-read/ "Content-Security-Policy:.*unsafe-inline"
	fi
	t "web: feed pages run no script" has_header /reading.html "Content-Security-Policy: default-src 'none'"
	t "web: feed files may be reused for five minutes" has_header /reading.txt "Cache-Control: max-age=300, must-revalidate"
	t "web: the feed manifest is served" has_header /feeds-manifest.json "Content-Type: application/json; charset=utf-8"
	t "web: reading feed declares RSS UTF-8" has_header /feed.xml "Content-Type: application/rss+xml; charset=utf-8"
	t "web: HTML pages declare UTF-8" has_header / "Content-Type: text/html; charset=utf-8"
	t "web: responses advertise byte ranges" has_header / "Accept-Ranges: bytes"
	t "web: pages advertise posts Atom feed via Link" has_header / 'Link: </atom.xml>; rel="alternate"; type="application/atom+xml"'
	t "web: pages advertise sitemap via Link" has_header / 'Link: </sitemap.xml>; rel="sitemap"; type="application/xml"'
	if [ ! -d /var/www/web ] || [ -f /var/www/web/site/atom.xml ]; then
		t "web: posts Atom feed declares Atom UTF-8" has_header /atom.xml "Content-Type: application/atom+xml; charset=utf-8"
		t "web: posts Atom feed allows CORS" has_header /atom.xml 'Access-Control-Allow-Origin: \*'
	fi
	if [ ! -d /var/www/web ] || [ -f /var/www/web/site/llms.txt ]; then
		t "web: llms.txt declares UTF-8" has_header /llms.txt "Content-Type: text/plain; charset=utf-8"
		t "web: llms.txt allows CORS" has_header /llms.txt 'Access-Control-Allow-Origin: \*'
	fi
	if [ ! -d /var/www/web ] || [ -f /var/www/web/site/api/datapackage.json ]; then
		t "web: /api/ advertises datapackage.json via Link" has_header /api/ 'Link: </api/datapackage.json>; rel="describedby"; type="application/json"'
		t "web: /api/ allows CORS" has_header /api/ 'Access-Control-Allow-Origin: \*'
	fi
	t "web: a cached feed keeps the security headers" has_header /reading.txt "X-Content-Type-Options: nosniff"
	t "web: www to bare" is_eq '301 https://teoyujie.org/a' status 443 www.teoyujie.org /a
	t "web: HTTP to HTTPS" is_eq '301 https://teoyujie.org/a' status 80 teoyujie.org /a
	t "web: HTTP to HTTPS for Lattice" is_eq '301 https://lattice.teoyujie.org/a' status 80 lattice.teoyujie.org /a
	t "web: ACME on HTTP for Lattice" is_eq '404 ' status 80 lattice.teoyujie.org /.well-known/acme-challenge/x
	t "web: ACME on HTTP" is_eq '404 ' status 80 teoyujie.org /.well-known/acme-challenge/x
	t "web: MTA-STS policy" is_eq '200 ' status 443 mta-sts.teoyujie.org /.well-known/mta-sts.txt
	t "web: no file list" not is_eq '200 ' status 443 teoyujie.org /f/
	t "web: /forecasts/ redirects to /forecasters.html" is_eq '301 https://teoyujie.org/forecasters.html' status 443 teoyujie.org /forecasts/
	t "web: /sg-notes.tsv redirects to /notes/policy.txt" is_eq '301 https://teoyujie.org/notes/policy.txt' status 443 teoyujie.org /sg-notes.tsv
	t "web: retired pages return 410" is_eq '410 ' status 443 teoyujie.org /khan-stacks-drill/
	t "web: the site keeps its own certificate" certificate_names teoyujie.org teoyujie.org
	t "web: www keeps the site's certificate" certificate_names www.teoyujie.org teoyujie.org
	t "lattice: relayd serves the Lattice certificate" certificate_names lattice.teoyujie.org lattice.teoyujie.org
}
finish() {
	if [ "${fails}" -eq 0 ]; then echo "all tests passed"; exit 0; fi
	echo "${fails} tests failed"
	exit 1
}

if [ "${1-}" = --outside ]; then
	web=${2:-teoyujie.org}
	open() {
		nc -z -w 8 "$@"
	}
	banner() {
		nc -w 8 "$@" < /dev/null | grep -qE '^(220|550) '
	}
	certificate_lasts() {
		openssl s_client -connect "$1" -servername teoyujie.org < /dev/null 2> /dev/null | openssl x509 -noout -checkend 1209600
	}
	# A name is tested over each address family. An address has one family, and -n only stops nc looking it up.
	families='-4 -6'
	[ -z "${2-}" ] || families=-n
	for family in ${families}; do
		via="IPv${family#-}"
		[ "${family}" != -n ] || via=address
		# A machine with no IPv6 route cannot judge the IPv6 address. The line stays visible.
		if [ "${family}" = -6 ] && ! open -6 2620:fe::fe 443 2> /dev/null; then echo "SKIP IPv6: this machine has no IPv6 route"; continue; fi
		for port in 80 443; do t "${via}: port ${port} is open" open "${family}" "${web}" "${port}"; done
		t "${via}: port 25 answers as a mail server" banner "${family}" "${web}" 25
		for port in 22 53 465 587; do t "${via}: port ${port} is closed" not open "${family}" "${web}" "${port}"; done
	done
	# openssl has no connect timeout, so on a dead server each check below would wait minutes.
	open "${web}" 443 2> /dev/null || finish
	t "TLS: the certificate lasts 14 days or more" certificate_lasts "${web}:443"
	t "TLS: version 1.2 is refused" not sh -c "openssl s_client -tls1_2 -connect ${web}:443 < /dev/null 2>&1 | grep -q 'Cipher is [A-Z]'"
	if openssl s_client -help 2>&1 | grep -q -- '-groups'; then
		t "TLS: port 443 negotiates X25519MLKEM768" sh -c "openssl s_client -tls1_3 -groups X25519MLKEM768 -connect ${web}:443 -servername teoyujie.org < /dev/null 2>&1 | grep -q 'Cipher is [A-Z]'"
		t "TLS: port 443 refuses P-256-only key exchange" not sh -c "openssl s_client -tls1_3 -groups P-256 -connect ${web}:443 -servername teoyujie.org < /dev/null 2>&1 | grep -q 'Cipher is [A-Z]'"
	else
		echo "SKIP TLS group checks: local openssl lacks -groups"
	fi
	# DANE senders check the key of the mail server against this record. Web and mail share the key.
	tlsa_matches() {
		key=$(openssl s_client -connect "${web}:443" -servername teoyujie.org < /dev/null 2> /dev/null |
			openssl x509 -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256 | sed 's/.* //')
		dig +short TLSA _25._tcp.teoyujie.org | tr -d ' ' | tr 'A-F' 'a-f' | grep -qx "311${key}"
	}
	t "DNS: the TLSA record matches the TLS key" tlsa_matches
	web_checks
	# Every text feed listed in /feeds-manifest.json must match the served bytes and SHA-256.
	manifest_matches() {
		mtmp=$(mktemp -d)
		rc=0
		printf 'GET /feeds-manifest.json HTTP/1.0\r\nHost: teoyujie.org\r\n\r\n' |
			openssl s_client -quiet -connect "${web}:443" -servername teoyujie.org 2> /dev/null |
			awk 'body { print } !body && ($0 == "" || $0 == "\r") { body = 1 }' > "${mtmp}/manifest.json"
		awk '
			{
				s = $0
				while (match(s, /"path"[[:space:]]*:[[:space:]]*"[^"]+"[[:space:]]*,[[:space:]]*"bytes"[[:space:]]*:[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*"sha256"[[:space:]]*:[[:space:]]*"[0-9a-f]{64}"/)) {
					m = substr(s, RSTART, RLENGTH)
					p = m; sub(/.*"path"[[:space:]]*:[[:space:]]*"/, "", p); sub(/".*/, "", p)
					b = m; sub(/.*"bytes"[[:space:]]*:[[:space:]]*/, "", b); sub(/[^0-9].*/, "", b)
					h = m; sub(/.*"sha256"[[:space:]]*:[[:space:]]*"/, "", h); sub(/".*/, "", h)
					print p, b, h
					s = substr(s, RSTART + RLENGTH)
				}
			}' "${mtmp}/manifest.json" > "${mtmp}/entries"
		if [ ! -s "${mtmp}/entries" ]; then
			rm -rf "${mtmp}"
			return 1
		fi
		while read -r mpath want_bytes want_sha; do
			case ${mpath} in /*) ;; *) rc=1; break ;; esac
			printf 'GET %s HTTP/1.0\r\nHost: teoyujie.org\r\n\r\n' "${mpath}" |
				openssl s_client -quiet -connect "${web}:443" -servername teoyujie.org 2> /dev/null |
				awk 'body { print } !body && ($0 == "" || $0 == "\r") { body = 1 }' > "${mtmp}/body"
			got_bytes=$(wc -c < "${mtmp}/body" | tr -d ' ')
			got_sha=$(openssl dgst -sha256 "${mtmp}/body" | sed 's/.* //')
			if [ "${got_bytes}" != "${want_bytes}" ] || [ "${got_sha}" != "${want_sha}" ]; then
				rc=1
				break
			fi
		done < "${mtmp}/entries"
		rm -rf "${mtmp}"
		return "${rc}"
	}
	t "web: the feed manifest bytes and SHA-256 match the served files" manifest_matches
	# health-check writes the time it ran and the mail it could not send. Mail cannot report its own failure.
	health_is_good() {
		# shellcheck disable=SC2046
		set -- $(get teoyujie.org /health.txt | tail -n 1)
		[ "${2-} ${3-}" = 'stuck=0 lost=0' ] && [ $(($(date +%s) - $1)) -lt 93600 ]
	}
	t "health: the daily check ran in the last 26 hours, and no mail is stuck or lost" health_is_good
	if open 10.8.0.1 22 2> /dev/null; then
		t "VPN: the resolver blocks a listed name" sh -c 'dig @10.8.0.1 use-application-dns.net | grep -q NXDOMAIN'
		t "VPN: the resolver answers for other names" sh -c 'dig +short @10.8.0.1 openbsd.org | grep -q .'
	else
		echo "SKIP VPN: this machine does not reach 10.8.0.1"
	fi
	finish
fi

[ $# -le 1 ] || { echo "usage: sh test.sh [DEPLOY_KEY] | sh test.sh --outside [ADDRESS]" >&2; exit 2; }
. ./local.conf
web=$(ifconfig egress | awk '$1 == "inet" { print $2; exit }')
as() {
	user=$1
	shift
	su -s /bin/sh "${user}" -c "$*"
}

t "live equals rendered: install.sh --check finds no drift" sh -c 'out=$(sh install.sh --check) && [ "${out}" = "No drift." ]'
t "root's own crontab holds none of these jobs" not sh -c 'crontab -l | grep -q /usr/local/sbin'
t "sshd: no root login" sh -c "sshd -T | grep -qix 'permitrootlogin no'"
t "sshd: keys only" sh -c "sshd -T | grep -qix 'authenticationmethods publickey'"
t "sshd: KexAlgorithms requires post-quantum hybrid" sh -c "sshd -T | grep -qix 'kexalgorithms mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com'"
t "sshd: Ciphers requires 256-bit AEAD" sh -c "sshd -T | grep -qix 'ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com'"
t "sshd: deploy runs only deploy-only" sh -c "sshd -T -C user=deploy,host=x,addr=10.8.0.2 | grep -qix 'forcecommand /usr/local/sbin/deploy-only'"
t "sshd: deploy gets no forwarding, terminal or rc file" is_eq 4 sh -c "sshd -T -C user=deploy,host=x,addr=10.8.0.2 | grep -ciE '^(allowtcpforwarding|allowagentforwarding|permittty|permituserrc) no$'"
t "sshd: streamlocal forwarding disabled" sh -c "sshd -T | grep -qix 'allowstreamlocalforwarding no'"
t "admin keys: VPN only" not grep -qv '^from="10.8.0.0/24" ssh-' "/etc/ssh/authorized_keys/${ADMIN_USER:?}"

deploy_ssh() {
	ssh -i "$1" -o StrictHostKeyChecking=accept-new -o BatchMode=yes deploy@10.8.0.1 "$2"
}
deploy_pages() {
	tar -czf - -C "${p}" index.html | deploy_ssh "$1" site
}
deploy_replaces() {
	touch /var/www/web/site/old.html && deploy_pages "$1" && [ ! -e /var/www/web/site/old.html ]
}
# The refusal itself, not any failure: an empty tar stream fails too.
deploy_refuses() {
	deploy_ssh "$1" "$2" < /dev/null 2>&1 | grep -q "use 'site'"
}
if [ -n "${1:-}" ]; then
	p=$(mktemp -d)
	echo test > "${p}/index.html"
	t "deploy: site" deploy_pages "$1"
	t "deploy: old files go away" deploy_replaces "$1"
	t "deploy: no shell" deploy_refuses "$1" sh
	t "deploy: no other folder" deploy_refuses "$1" apps/../x
	rm -rf "${p}"
fi

web_checks
d=$(openssl rand -hex 16)
mkdir "/var/www/files/f/${d}" && echo test > "/var/www/files/f/${d}/a.txt"
t "web: file link" is_eq '200 ' status 443 teoyujie.org "/f/${d}/a.txt"
t "web: search engines do not index file links" has_header "/f/${d}/a.txt" "X-Robots-Tag: noindex"
t "web: file links are sandboxed" has_header "/f/${d}/a.txt" "Content-Security-Policy: default-src 'none'; sandbox"
rm -r "/var/www/files/f/${d}"

# Lattice runs on the desktop, behind relayd. These checks need the desktop on, so they say SKIP when it does not answer.
# lattice_get HEADERS: the status and Location of GET / with these extra headers (each ends in \r\n).
lattice_get() {
	printf 'GET / HTTP/1.0\r\nHost: lattice.teoyujie.org\r\n%b\r\n' "$1" |
		openssl s_client -quiet -connect "${web}:443" -servername lattice.teoyujie.org 2> /dev/null | tr -d '\r' |
		awk 'NR == 1 { s = $2 } tolower($1) == "location:" { l = $2 } END { print s, l }'
}
if nc -z -w 3 10.8.0.4 18490 2> /dev/null; then
	t "lattice: a stranger gets the gateway's sign-in page" is_eq '303 /__gateway/login?next=/' lattice_get 'Accept: text/html\r\n'
	# Without "http websockets", relayd itself refuses the upgrade with 403. The gateway asks a stranger to sign in.
	t "lattice: relayd lets a WebSocket upgrade through to the gateway" is_eq '401 ' lattice_get \
		"Connection: Upgrade\\r\\nUpgrade: websocket\\r\\nSec-WebSocket-Version: 13\\r\\nSec-WebSocket-Key: $(openssl rand -base64 16)\\r\\n"
	t "pf: relayd reaches the Lattice gateway" as _relayd 'nc -z -w 8 10.8.0.4 18490'
else
	echo "SKIP lattice: the gateway on the desktop does not answer"
fi

# Each user writes its own folder and no other. A feed job, once confined, reaches nothing else at all.
# The confined checks run as nobody: health-check reports each such refusal of the feed user as a fault.
confined="require '/usr/local/sbin/feed-common.pl'; confine('/var/www/feed');"
# The kill (P) and refused-file (U) marks of the user nobody so far, so the check counts only this run's.
marks() {
	lastcomm perl | awk '$3 == "nobody" && $2 ~ /P/ { p++ } $3 == "nobody" && $2 ~ /U/ { u++ } END { print p + 0, u + 0 }'
}
marks_before=$(marks)
t "feed user: writes the feed folder" as _feed 'touch /var/www/feed/.test && rm /var/www/feed/.test'
t "feed user: cannot write the site" not as _feed 'touch /var/www/web/site/.test'
t "deploy user: cannot write the feed folder" not as deploy 'touch /var/www/feed/.test-deploy'
t "web server: cannot write the site or the feed folder" not as www 'touch /var/www/web/site/.test || touch /var/www/feed/.test-www'
t "feed job: cannot write outside its folder" not as nobody "perl -e \"${confined} open(F, '>', '/tmp/.test') or exit 1\""
t "feed job: cannot read outside its folder" not as nobody "perl -e \"${confined} open(F, '<', '/etc/passwd') or exit 1\""
t "feed job: runs no program but ftp" not as nobody "perl -e \"${confined} exec('/bin/sh', '-c', 'true'); exit 1\""
# Once a job parses, the kernel kills it for running any program: status 134.
killed() {
	as nobody "$1"
	[ "$?" -eq 134 ]
}
t "feed job: the kernel kills it if it runs a program once it parses" killed "perl -e \"${confined} fetched(); exec('/usr/bin/ftp', '-h')\""

marked_again() {
	sleep 1
	# shellcheck disable=SC2046
	set -- ${marks_before} $(marks)
	[ "$3" -gt "$1" ] && [ "$4" -gt "$2" ]
}
t "feed job: accounting records the kill and the refused file" marked_again

mail_to() {
	printf 'From: test@example.org\nSubject: test.sh\n\ntest\n' | smtp -C -s "smtp://$1" -F test@example.org "$2" 2>&1 | grep -q "$3"
}
forwards() {
	grep -c "to=<${FORWARD_TO:?}> rcpt=<contact@teoyujie.org>.* result=\"Ok\"" /var/log/maillog
}
# The relay to the mailbox can take a quarter of a minute, so the check waits for this run's message.
forwarded() {
	for _ in $(jot 30); do
		[ "$(forwards)" -gt "$1" ] && return 0
		sleep 2
	done
	return 1
}
mail_before=$(forwards)
for a in contact postmaster ${ALIASES-}; do
	t "mail: ${a}@ is accepted" mail_to "${web}" "${a}@teoyujie.org" ' 250 '
done
for a in root "nobody-${d}"; do
	t "mail: ${a}@ is refused" mail_to "${web}" "${a}@teoyujie.org" 'RCPT: 550'
done
t "mail: VPN to contact@ is accepted" mail_to 10.8.0.1 contact@teoyujie.org ' 250 '
t "mail: VPN to another domain is refused" mail_to 10.8.0.1 test@example.net 'RCPT: 550'
t "mail: forwarded to the mailbox" forwarded "${mail_before}"
t "mail: each listener for this server's own mail signs with DKIM" not sh -c "grep '^listen' /etc/mail/smtpd.conf | grep -v 'tag internet' | grep -qv dkimsign"
t "mail: leaves only over checked TLS" grep -q '^action "outbound" relay srs tls$' /etc/mail/smtpd.conf
t "mail: STARTTLS works with TLS 1.3" sh -c "openssl s_client -starttls smtp -tls1_3 -connect ${web}:25 < /dev/null 2>&1 | grep -q 'Cipher is [A-Z]'"
t "mail: STARTTLS negotiates X25519MLKEM768" sh -c "openssl s_client -starttls smtp -tls1_3 -groups X25519MLKEM768 -connect ${web}:25 < /dev/null 2>&1 | grep -q 'Cipher is [A-Z]'"
t "mail: STARTTLS refuses TLS 1.2" not sh -c "openssl s_client -starttls smtp -tls1_2 -connect ${web}:25 < /dev/null 2>&1 | grep -q 'Cipher is [A-Z]'"
t "TLS: port 443 negotiates X25519MLKEM768" sh -c "openssl s_client -tls1_3 -groups X25519MLKEM768 -connect ${web}:443 -servername teoyujie.org < /dev/null 2>&1 | grep -q 'Cipher is [A-Z]'"
t "TLS: port 443 refuses P-256-only key exchange" not sh -c "openssl s_client -tls1_3 -groups P-256 -connect ${web}:443 -servername teoyujie.org < /dev/null 2>&1 | grep -q 'Cipher is [A-Z]'"

# A busy queue can log the alert mail some seconds later.
alert_mails_exceed() {
	for _ in $(jot 15); do
		[ "$(grep -c 'from=<_syslogd@' /var/log/maillog)" -gt "$1" ] && return 0
		sleep 1
	done
	return 1
}
before=$(grep -c 'from=<_syslogd@' /var/log/maillog)
logger -p auth.info -t sshd "Accepted publickey for test from 192.0.2.1 port 1 ssh2"
t "SSH alert for an unknown address" alert_mails_exceed "${before}"
p=$(mktemp -d)
printf '%s\n' '#!/bin/sh' "echo \"\$2\" >> ${p}/sent" 'cat > /dev/null' > "${p}/mail"
chmod +x "${p}/mail"
for log_line in 'Invalid user x: Accepted y from 203.0.113.9 port 4000' \
	'Failed password for invalid user x: Accepted y from 203.0.113.9 port 4000 ssh2' \
	'Connection closed by invalid user x]: Accepted y from 203.0.113.9 port 4000 [preauth]' \
	'Disconnected from invalid user x]: Accepted y from 203.0.113.9 port 4000 [preauth]' \
	'Accepted publickey for test from 192.0.2.1 port 1 ssh2'; do
	echo "Oct 29 12:00:00 server sshd-session[1]: ${log_line}"
done | PATH="${p}:${PATH}" /usr/local/sbin/ssh-alert
t "SSH alert: a user name cannot make a false alert" is_eq 'SSH login from 192.0.2.1' cat "${p}/sent"
rm -r "${p}"

pf_public_only() {
	! pfctl -sr | grep '^pass in' | grep -vE '^pass in on egress .*to \(egress\) port = (25|80|443|51820)( |$)|^pass in on egress .*proto [a-z0-9-]*icmp|^pass in on wg0 '
}
blocked_packets() {
	pfctl -sl | awk '$1 == "outbound" { n += $3 } END { print n + 0 }'
}
# The connection fails, and the rule that health-check watches counts it.
blocked() {
	before=$(blocked_packets)
	! as "$1" "nc -z -w 3 $2 $3" && [ "$(blocked_packets)" -gt "${before}" ]
}
logged_packets() {
	tcpdump -ner /var/log/pflog outbound 2> /dev/null | wc -l
}
# The packets this run blocked reach the file. pflogd writes its buffer only on a later signal or tick,
# which can take a few seconds, and just after newsyslog turns the file over it holds no old packets.
logged() {
	for _ in $(jot 10); do
		# The pflogd process that writes the file runs as _pflogd: both processes get the signal to flush.
		pkill -ALRM -x pflogd
		sleep 3
		[ "$(logged_packets)" -gt "$1" ] && return 0
	done
	return 1
}
start=$(blocked_packets)
logged_before=$(logged_packets)
t "pf: the internet reaches only the public services on the public addresses" pf_public_only
t "pf: the flood table exists" pfctl -t flood -T show
# By address: confined users without DNS must not pass a blocked lookup off as a blocked connection.
internet=$(host -t A cdn.openbsd.org | awk '/has address/ { print $4; exit }')
t "pf: the feed user reaches HTTPS" as _feed 'nc -z -w 8 cdn.openbsd.org 443'
t "pf: the feed user reaches loopback DNS" as _feed 'nc -z -w 3 127.0.0.1 53'
t "pf: the feed user reaches no other port" blocked _feed cdn.openbsd.org 80
t "pf: the feed user reaches no VPN peer" blocked _feed 10.8.0.2 22
t "pf: the feed user reaches no loopback mail" blocked _feed 127.0.0.1 25
t "pf: the feed user reaches no loopback web" blocked _feed 127.0.0.1 8080
t "pf: the web server user reaches nothing" blocked www "${internet}" 443
t "pf: the web server user reaches no loopback mail" blocked www 127.0.0.1 25
t "pf: the web server user reaches no loopback DNS" blocked www 127.0.0.1 53
t "pf: the web server user reaches no loopback web" blocked www 127.0.0.1 8080
t "pf: the mail user reaches only mail servers" blocked _smtpd cdn.openbsd.org 443
t "pf: the mail user reaches loopback DNS" as _smtpd 'nc -z -w 3 127.0.0.1 53'
t "pf: the mail user reaches no loopback mail" blocked _smtpd 127.0.0.1 25
t "pf: the mail user reaches no loopback web" blocked _smtpd 127.0.0.1 8080
t "pf: relayd reaches httpd on loopback" as _relayd 'nc -z -w 3 127.0.0.1 8080'
t "pf: relayd reaches no other VPN peer" blocked _relayd 10.8.0.2 22
t "pf: relayd reaches no loopback mail" blocked _relayd 127.0.0.1 25
t "pf: relayd reaches no loopback DNS" blocked _relayd 127.0.0.1 53
t "pf: relayd reaches nothing on the internet" blocked _relayd "${internet}" 443
t "pf: the deploy user reaches nothing" blocked deploy "${internet}" 443
t "pf: the deploy user reaches no loopback mail" blocked deploy 127.0.0.1 25
t "pf: the deploy user reaches no loopback DNS" blocked deploy 127.0.0.1 53
t "pf: the deploy user reaches no loopback web" blocked deploy 127.0.0.1 8080
t "pf: the DKIM signer reaches nothing" blocked _dkimsign "${internet}" 443
t "pf: the DKIM signer reaches no loopback mail" blocked _dkimsign 127.0.0.1 25
t "pf: the DKIM signer reaches no loopback DNS" blocked _dkimsign 127.0.0.1 53
t "pf: the DKIM signer reaches no loopback web" blocked _dkimsign 127.0.0.1 8080
t "pf: blocked packets are in the log" logged "${logged_before}"
# These checks made the count that health-check reports. Clear it, unless it held a real one before.
[ "${start}" -ne 0 ] || pfctl -z

wg_has_all_peers() {
	have=$(ifconfig wg0 | grep -c wgpeer)
	want=$(echo "${WG_PEERS:?}" | wc -w | tr -d ' ')
	[ "${have}" -eq "${want}" ]
}
no_such_name() {
	[ -n "$1" ] && dig @10.8.0.1 "$1" | grep -q NXDOMAIN
}
t "VPN: wg0 has all peers" wg_has_all_peers
t "VPN: peers reach each other through the server" is_eq 1 sysctl -n net.inet.ip.forwarding
blocked_name=$(awk -F'"' '/ always_nxdomain$/ { print $2; exit }' /var/unbound/etc/blocklist.conf)
t "DNS: blocklist loaded" no_such_name "${blocked_name}"
t "DNS: Firefox is told to use this resolver" no_such_name use-application-dns.net
t "DNS: other names resolve" sh -c 'dig +short @10.8.0.1 openbsd.org | grep -q .'
t "DNS: the resolver checks DNSSEC" sh -c 'dig @10.8.0.1 +dnssec teoyujie.org SOA | grep -q "flags:.* ad[ ;]"'
health_check_ok() {
	out=$(/usr/local/sbin/health-check 2>&1) || return 1
	# In a fresh VM, patches, one-day certs and public DNS differ from the live server;
	# local services, firewall, VPN and feeds must still be clean.
	! printf '%s\n' "${out}" | grep -qE '^(disk |not running:|the firewall is off|pf blocked |.*broke their limits|wg0 is down|.*is missing|.*has not been rebuilt|.*has not loaded)'
}
t "health-check reports no local service, firewall, VPN or feed faults" health_check_ok
t "health-check publishes the time it ran" sh -c '[ $(($(date +%s) - $(cut -d" " -f1 /var/www/status/health.txt))) -lt 60 ]'
finish
