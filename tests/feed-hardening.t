#!/usr/bin/perl
# Offline: prove tests/feed-hardening.t
# Regression tests for fetch_url bounds, LessWrong outage warning, render_bets escaping,
# valid empty RSS/Atom cache replacement, long comment title parsing, and edmw quote stripping.
use strict;
use warnings;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use POSIX qw(strftime);
use Test::More;
use lib "$FindBin::Bin/lib";
use TestFiles;

my $tmp = tempdir(CLEANUP => 1);
copy("$FindBin::Bin/../sbin/feed-common.pl", "$tmp/feed-common.pl") or die $!;

# 1. fetch_url size cap and alarm timeout in feed-common.pl.
{
	my $fake_ftp = "$tmp/fake-ftp";
	write_file($fake_ftp, <<'SH');
#!/bin/sh
for arg do url=$arg; done
case $url in
	*ok*) printf 'hello world' ;;
	*huge*) dd if=/dev/zero bs=4096 count=20 2>/dev/null ;;
	*hang*) sleep 10 ;;
esac
SH
	chmod 0755, $fake_ftp or die $!;
	my $res = `$^X -I"$FindBin::Bin/lib" -e '
		require "\$ARGV[0]/feed-common.pl";
		local our \$ftp_bin = "\$ARGV[1]";
		local our \$max_fetch_bytes = 8192;
		my \$ok = fetch_url("https://example.invalid/ok", 5, 5);
		my \$huge = fetch_url("https://example.invalid/huge", 5, 5);
		my \$t0 = time;
		my \$hang = fetch_url("https://example.invalid/hang", 5, 1);
		my \$elapsed = time - \$t0;
		print join("|", \$ok, length(\$huge), length(\$hang), \$elapsed <= 4 ? "fast" : "slow");
	' "$tmp" "$fake_ftp"`;
	is($res, 'hello world|0|0|fast', 'fetch_url returns normal payload, aborts oversize payload, and aborts hung upstream via alarm');
}

# 2. feed-update tests: render_bets escaping, LessWrong outage warning, empty RSS vs failed fetch, long comment title.
my $out = "$tmp/out";
make_path($out);
my $feed_job = "$FindBin::Bin/../sbin/feed-update";
my $driver = "$tmp/driver.pl";
my $notes = "$tmp/notes.tsv";
my $bets = "$tmp/bets.txt";
write_file($notes, '');
write_file($bets, join("\t", qw(id made by claim quote url archive market price price_at side p source due outcome settled evidence factor running_e edited fermi fermi_url sha256 revises repeat_of correction)) . "\n"
	. join("\t",
		'deadbeef', '2026-11-01T00:00Z', 'Zvi', 'Claim <script>', 'Quote',
		'https://example.invalid/bet1', 'https://web.archive.org/web/20261101000000/https://example.invalid/bet1',
		'https://manifold.markets/q/1', '0.50', '2026-11-01T00:00Z',
		'<a href="x">yes</a>', '', 'https://manifold.markets/q/1',
		'2026-12-31"<b>due</b>', '<b>yes</b>', '2026-11-02', 'https://manifold.markets/q/1',
		'1.5', '1.5', '<img src=x>', 'Fermi ok', 'https://example.invalid/fermi',
		'<svg>0123456789abcdef', '', '', ''
	) . "\n");

write_file($driver, <<'DRIVER');
use strict;
use warnings;
use FindBin;
use POSIX ();
BEGIN { *CORE::GLOBAL::sleep = sub { 0 } }
require "$FindBin::Bin/feed-common.pl";
my $job = shift @ARGV;
my $now = time;
my $pub = POSIX::strftime('%a, %d %b %Y %H:%M:%S +0000', gmtime($now - 3600));
my $phase = $ENV{FIXTURE_PHASE} // 1;
my $long_thread = 'Very long thread title ' . ('word ' x 70) . 'tail';
{
	no warnings qw(redefine once);
	*fetch_url = sub {
		my ($url) = @_;
		if ($url =~ m{hnrss\.org/bestcomments}) {
			return qq{<rss><channel><item><title>New comment by Alice in "$long_thread"</title><link>https://news.ycombinator.com/item?id=999</link><pubDate>$pub</pubDate><description>Insightful comment body.</description></item></channel></rss>};
		}
		if ($url =~ m{stallman\.org}) {
			return "<rss><channel><item><title>Stallman old item</title><link>https://stallman.org/old</link><pubDate>$pub</pubDate><description>Old.</description></item></channel></rss>" if $phase == 1;
			return '<rss version="2.0"><channel></channel></rss>' if $phase == 2; # valid empty RSS
			return ''; # failed fetch
		}
		if ($url =~ m{export\.arxiv\.org|terrytao\.wordpress\.com|columbia\.edu}) {
			return "<rss><channel><item><title>Keep $phase</title><link>https://example.invalid/" . length($url) . "</link><pubDate>$pub</pubDate><description>Body.</description></item></channel></rss>";
		}
		# Phase 1: all lesswrong.com fail, external blogs + forecaster-gwern succeed -> must still warn on LessWrong!
		if ($url =~ m{lesswrong\.com/feed}) {
			return '' if $phase == 1;
			return '<rss version="2.0"><channel></channel></rss>';
		}
		if ($url =~ m{thezvi\.wordpress\.com|hnrss\.org/threads\?id=gwern}) {
			return "<rss><channel><item><title>Blog post</title><link>https://example.invalid/blog/" . length($url) . "</link><pubDate>$pub</pubDate><description>I predict 60% chance.</description></item></channel></rss>";
		}
		return '';
	};
}
my $result = do $job;
die $@ if $@;
die $! unless defined $result;
DRIVER

sub run_feed {
	my ($phase) = @_;
	local $ENV{FIXTURE_PHASE} = $phase;
	my $err = "$tmp/err-$phase";
	my $rc = system("'$^X' '-I$FindBin::Bin/lib' '$driver' '$feed_job' '$out/feed.xml' '$notes' '$bets' 2>'$err'");
	return ($rc, read_file($err));
}

my ($rc1, $err1) = run_feed(1);
is($rc1, 0, 'phase 1: feed-update succeeds');
like($err1, qr/feed-update: no LessWrong feed worked/, 'phase 1: warns when 100% of lesswrong.com feeds fail even though external blogs and forecaster-gwern succeeded');

my $reading1 = read_file("$out/reading.html");
like($reading1, qr{<p>Alice on Hacker News: Insightful comment body\.</p>}, 'phase 1: long comment title parsed before headline truncation');
like($reading1, qr{Stallman old item}, 'phase 1: initial Stallman item present');

my $fc_html = read_file("$out/forecasters.html");
unlike($fc_html, qr/<a href="x">yes<\/a>|<b>due<\/b>|<b>YES<\/b>|<img src=x>|<svg>/, 'render_bets escapes side, edited, outcome, due, and sha256');
like($fc_html, qr/&lt;A HREF=&quot;X&quot;&gt;YES&lt;\/A&gt;/, 'render_bets escaped side');
like($fc_html, qr/&lt;B&gt;YES&lt;\/B&gt;/, 'render_bets escaped outcome');
like($fc_html, qr/2026-12-31&quot;&lt;b&gt;due&lt;\/b&gt;/, 'render_bets escaped due');
like($fc_html, qr/&lt;img src=x&gt;/, 'render_bets escaped edited');
like($fc_html, qr/<code>&lt;svg&gt;0123456789a/, 'render_bets escaped sha256');

# Phase 2: Stallman returns valid empty <rss>; cached old item must NOT be resurrected, and LessWrong empty <rss> stops warning.
my ($rc2, $err2) = run_feed(2);
is($rc2, 0, 'phase 2: feed-update succeeds');
unlike($err2, qr/no LessWrong feed worked/, 'phase 2: valid empty LessWrong feeds do not trigger outage warning');
unlike(read_file("$out/reading.html"), qr{Stallman old item}, 'phase 2: valid empty <rss> clears stale cached items instead of resurrecting them');

# Phase 3: Re-seed Stallman with an item, then verify failed fetch ('') still falls back to cache.
{
	my $pub = strftime('%a, %d %b %Y %H:%M:%S +0000', gmtime(time - 3600));
	write_file("$out/cache/Stallman-s-political-notes", "<rss><channel><item><title>Cached fallback item</title><link>https://stallman.org/cached</link><pubDate>$pub</pubDate><description>Cached.</description></item></channel></rss>");
	my ($rc3, $err3) = run_feed(3);
	is($rc3, 0, 'phase 3: feed-update succeeds on failed fetch fallback');
	like(read_file("$out/reading.html"), qr{Cached fallback item}, 'phase 3: failed fetch still falls back to cached copy');
}

# 3. edmw-update strips double quotes from author and thread title in comment items.
{
	my $edmw_src = read_file("$FindBin::Bin/../sbin/edmw-update");
	$edmw_src =~ s{^require "\$FindBin::Bin/feed-common\.pl";\n}{}m;
	$edmw_src =~ s/\nmy \$now = time;.*//s;
	my $edmw_test = "$tmp/edmw-lib.pl";
	write_file($edmw_test, "$edmw_src\n1;\n");
	my $title = `$^X -I"$FindBin::Bin/lib" -e '
		require "\$ARGV[0]/feed-common.pl";
		require "\$ARGV[1]";
		my \$now = time;
		my \$threads = [{ id => 1, path => "/threads/t.1/", title => qq{Quoted "Topic" Name}, gain => 30, last => 1 }];
		my \$html = qq{<article class="message message--post " data-author="Bob &quot;B&quot;" data-content="post-42">}
			. qq{<time data-time="} . (\$now - 60) . qq{" itemprop="datePublished"></time>}
			. qq{<a class="reactionsBar-link"><bdi>u1</bdi><bdi>u2</bdi><bdi>u3</bdi><bdi>u4</bdi><bdi>u5</bdi></a>}
			. qq{<div class="bbWrapper">This is a sufficiently long comment body with plenty of words to pass length checks.</div></article>};
		my \$picks = choose(\$now, \$threads, [], { "1 1" => \$html });
		my (\$c) = grep { \$_->{title} =~ /^New comment by / } @\$picks;
		print \$c->{title};
	' "$tmp" "$edmw_test"`;
	is($title, 'New comment by Bob B in "Quoted Topic Name"', 'edmw-update strips double quotes from author and thread title');
}

done_testing;
