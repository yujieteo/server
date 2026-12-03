#!/usr/bin/perl
# Offline: prove tests/forum-update.t
# Runs forum-update three times on saved answers, then feed-update on the files it wrote.
use strict;
use warnings;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use lib "$FindBin::Bin/lib";
use TestFiles;

my $tmp = tempdir(CLEANUP => 1);
my $feed = "$tmp/feed";
make_path($feed);
copy("$FindBin::Bin/../sbin/feed-common.pl", "$tmp/feed-common.pl") or die $!;
my $driver = "$tmp/driver.pl";

# Every forum but three answers nothing. MathOverflow answers gzip, as the real API does.
# Manifold needs the list of markets on one run and the comments of a market on the next.
# FIXTURE_RUN 3 takes MathOverflow away, to show that a forum that fails keeps its file.
write_file($driver, <<'DRIVER');
use strict;
use warnings;
use FindBin;
use IO::Compress::Gzip qw(gzip);
use POSIX ();
BEGIN { *CORE::GLOBAL::sleep = sub { 0 } }
require "$FindBin::Bin/feed-common.pl";
my $job = shift @ARGV;
my $now = time;
my $run = $ENV{FIXTURE_RUN};
sub answer {
	my ($score, $name, $title, $id, $body) = @_;
	return sprintf('{"owner":{"display_name":"%s"},"score":%d,"creation_date":%d,"link":"https://mathoverflow.net/a/%d","title":"%s","body":"%s"}', $name, $score, $now - 3600, $id, $title, $body);
}
my $long = 'This answer is long enough to be shown as an excerpt on the reading page of the site. ' x 2;
my $answers = '{"items":[' . join(',',
	answer(40, 'Ol&#225;k', 'Is this &quot;quoted&quot; title safe?', 1, "<p>$long<script>alert(1)</script> a &lt;b&gt; c</p>"),
	answer(30, 'Second', 'Second question', 2, "<p>$long</p>"),
	answer(3, 'Low', 'Too few votes', 3, "<p>$long</p>"),
	answer(90, 'Short', 'Too short', 4, '<p>Yes.</p>')) . '],"quota_remaining":200}';
my $markets = '[{"id":"abc123XY","creatorUsername":"carol","slug":"a-market","question":"A story"}]';
sub market_comment {
	my ($id, $name, $likes, $visibility) = @_;
	return sprintf('{"id":"%s","contractId":"abc123XY","visibility":"%s","userName":"%s","contractQuestion":"A story","createdTime":%d,"likes":%d,'
		. '"content":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"%s"}]}]}}', $id, $visibility, $name, ($now - 3600) * 1000, $likes, $long);
}
my $story = '[' . market_comment('c1', 'alice', 25, 'public') . ',' . market_comment('c2', 'bob', 99, 'unlisted') . ']';
my $shtetl = '<rss><channel>'
	. '<item><title>Comment on A post by Scott</title><link>https://scottaaronson.blog/?p=1#comment-2</link><dc:creator><![CDATA[Scott]]></dc:creator><pubDate>' . POSIX::strftime('%a, %d %b %Y %H:%M:%S +0000', gmtime($now - 7200)) . "</pubDate><content:encoded><![CDATA[<p>$long$long$long</p>]]></content:encoded></item>"
	. '<item><title>Comment on A post by Visitor</title><link>https://scottaaronson.blog/?p=1#comment-3</link><dc:creator><![CDATA[Visitor]]></dc:creator><pubDate>' . POSIX::strftime('%a, %d %b %Y %H:%M:%S +0000', gmtime($now - 7200)) . "</pubDate><content:encoded><![CDATA[<p>$long$long$long$long</p>]]></content:encoded></item>"
	. '</channel></rss>';
{
	no warnings qw(redefine once);
	*fetch_url = sub {
		my ($url) = @_;
		print STDERR "GET $url\n";
		if ($url =~ m{api\.stackexchange\.com/.*site=mathoverflow\.net}) {
			return '' if $run == 3;
			if ($run == 4) {
				# Gzip bomb: 12 MB of zeros compresses to ~12 KB; decoded() must reject it.
				my $bomb = "\0" x (12 << 20);
				my $packed;
				gzip(\$bomb, \$packed) or die;
				return $packed;
			}
			my $packed;
			gzip(\$answers, \$packed) or die;
			return $packed;
		}
		return $markets if $url =~ m{^https://api\.manifold\.markets/v0/search-markets};
		return $story if $url =~ m{^https://api\.manifold\.markets/v0/comments\?contractId=abc123XY&};
		return $shtetl if $url =~ m{scottaaronson\.blog};
		return '{"error_message":"down"}' if $url =~ m{api\.stackexchange\.com};
		# feed-update stops unless half of its own sources load, so those get one item each.
		return '<rss><channel><item><title>A post</title><link>https://example.invalid/' . length($url) . '</link><pubDate>' . POSIX::strftime('%a, %d %b %Y %H:%M:%S +0000', gmtime($now - 3 * 86400)) . '</pubDate><description>Text.</description></item></channel></rss>'
			if $url =~ m{stallman\.org|export\.arxiv\.org|terrytao\.wordpress\.com/feed|columbia\.edu|hnrss\.org/bestcomments};
		return '';
	};
}
my $result = do $job;
die $@ if $@;
die $! unless defined $result;
DRIVER

sub run_job {
	my ($run, $job, @args) = @_;
	local $ENV{FIXTURE_RUN} = $run;
	my $log = "$tmp/log-$run";
	my $status = system("'$^X' '-I$FindBin::Bin/lib' '$driver' '$FindBin::Bin/../sbin/$job' @args 2> '$log'");
	return ($status, read_file($log));
}
sub items {
	my ($name) = @_;
	my @found = -e "$feed/forums/$name.xml" ? read_file("$feed/forums/$name.xml") =~ /<item>(.*?)<\/item>/gs : ();
	return @found;
}
sub count {
	my @found = items(@_);
	return scalar @found;
}

my ($status, $log) = run_job(1, 'forum-update', $feed);
is($status, 0, 'run 1: job succeeds');
my @mo = items('mathoverflow');
is(scalar @mo, 1, 'run 1: one pick for a forum');
like($mo[0], qr{<title>New comment by Olák in &quot;Is this 'quoted' title safe\?&quot;</title>}, 'run 1: the answer with the most votes that is long enough, with names decoded');
like($mo[0], qr{<link>https://mathoverflow\.net/a/1</link>}, 'run 1: the pick links to the answer');
unlike($mo[0], qr/alert|<b>|<script/, 'run 1: markup from the forum does not reach the file');
like($mo[0], qr/a &lt;b&gt; c/, 'run 1: text that looks like markup is escaped');
is(count('manifold'), 0, 'run 1: a forum read in two steps has no pick yet');
unlike($log, qr{manifold\.markets/v0/comments}, 'run 1: no comment page is fetched before the list has been saved');
ok(-e "$feed/forums/manifold.xml", 'run 1: a forum that loaded with no pick still gets its file');
ok(!-e "$feed/forums/stats.xml", 'run 1: a forum that did not load gets no file');
my @shtetl = items('shtetl');
is(scalar @shtetl, 1, 'run 1: a blog with no votes gives a reply by its author');
like($shtetl[0], qr{New comment by Scott Aaronson in &quot;A post&quot;}, 'run 1: and never a longer comment by a visitor');

($status, $log) = run_job(2, 'forum-update', $feed);
is($status, 0, 'run 2: job succeeds');
@mo = items('mathoverflow');
is(scalar @mo, 2, 'run 2: a second pick joins the first');
like($mo[0], qr{https://mathoverflow\.net/a/2<}, 'run 2: the next best answer, and no answer twice');
like($log, qr{GET https://api\.manifold\.markets/v0/comments\?contractId=abc123XY&}, 'run 2: the comments of the saved market are fetched');
my @manifold = items('manifold');
is(scalar @manifold, 1, 'run 2: the two-step forum has its pick');
like($manifold[0], qr{New comment by alice in &quot;A story&quot;}, 'run 2: a comment that is not public is never picked');

my $kept = read_file("$feed/forums/mathoverflow.xml");
($status, $log) = run_job(3, 'forum-update', $feed);
is($status, 0, 'run 3: job succeeds when one forum fails');
is(read_file("$feed/forums/mathoverflow.xml"), $kept, 'run 3: the forum that failed keeps its file');
is(count('mathoverflow'), 2, 'run 3: and its picks');

($status, $log) = run_job(4, 'forum-update', $feed);
is($status, 0, 'run 4: job survives a gzip bomb from one forum');
is(read_file("$feed/forums/mathoverflow.xml"), $kept, 'run 4: gzip bomb is rejected and keeps previous file');

# A damaged state file must not put text into an address.
write_file("$feed/forums/state", "next\tmanifold\t../../etc/passwd\nnext\tmanifold\nnext\tacx\tx\ty\tz\nnext\tmanifold\t\$(id)\ta b\tc\npick\tmathoverflow\tnot-a-number\t1\thttps://x\tt\td\n" . read_file("$feed/forums/state"));
($status, $log) = run_job(2, 'forum-update', $feed);
is($status, 0, 'damaged state: job succeeds');
unlike($log, qr{passwd|\$\(id\)|/post/x/}, 'damaged state: no bad line reaches an address');

# feed-update shows the picks with the name of the forum.
my $bets = "$tmp/bets.txt";
write_file($bets, "id\tmade\n");
write_file("$tmp/notes.tsv", '');
($status, $log) = run_job(2, 'feed-update', "$feed/feed.xml", "$tmp/notes.tsv", $bets);
my $page = read_file("$feed/reading.html");
like($page, qr{<h3>Is this 'quoted' title safe\?</h3>.*?<p>Olák on MathOverflow: This answer is long enough}s, 'reading page: the pick, its author and the forum');
like($page, qr{<p>alice on Manifold: }, 'reading page: a second forum');
like($page, qr{<p>Scott Aaronson on Shtetl-Optimized: }, 'reading page: a third forum');

done_testing;
