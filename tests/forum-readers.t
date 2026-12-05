#!/usr/bin/perl
# Offline: prove tests/forum-readers.t
# Characterization tests for the forum-update readers not covered by tests/forum-update.t:
# tao, acx (two-step), lean-zulip, ea-forum, alignment-forum, mathstodon, and bluesky.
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

write_file($driver, <<'DRIVER');
use strict;
use warnings;
use FindBin;
use POSIX ();
BEGIN { *CORE::GLOBAL::sleep = sub { 0 } }
require "$FindBin::Bin/feed-common.pl";
my $job = shift @ARGV;
my $now = time;
my $iso_recent = POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($now - 3600));
my $rfc_recent = POSIX::strftime('%a, %d %b %Y %H:%M:%S +0000', gmtime($now - 3600));
my $long = 'This detailed technical comment is long enough to satisfy the minimum character threshold for selection. ' x 2;

my $tao = sprintf(
	'{"comments":['
	. '{"type":"pingback","author":{"name":"Terence Tao"},"post":{"title":"Ignored"},"URL":"https://terrytao.wordpress.com/p/0","date":"%s","like_count":50,"content":"<p>%s</p>"},'
	. '{"type":"comment","author":{"name":"Reader"},"post":{"title":"Post &amp; Proof"},"URL":"https://terrytao.wordpress.com/p/1#c1","date":"%s","like_count":20,"content":"<p>%s</p>"},'
	. '{"type":"comment","author":{"name":"Terence Tao"},"post":{"title":"Post &amp; Proof"},"URL":"https://terrytao.wordpress.com/p/1#c2","date":"%s","like_count":0,"content":"<p>%s</p>"}'
	. ']}',
	$iso_recent, $long, $iso_recent, $long, $iso_recent, $long,
);

my $acx_archive = sprintf(
	'[{"id":42,"slug":"sample-post","post_date":"%s","audience":"everyone","title":"ACX Thread"},'
	. '{"id":43,"slug":"paid-only","post_date":"%s","audience":"only_paid","title":"Paid Thread"}]',
	$iso_recent, $iso_recent,
);

my $acx_comments = sprintf(
	'{"comments":[{"id":100,"post_id":42,"deleted":true,"name":"Ghost","date":"%s","reaction_count":99,"body":"<p>%s</p>","children":['
	. '{"id":101,"post_id":42,"deleted":false,"name":"NestedAuthor","date":"%s","reaction_count":12,"body":"<p>%s</p>","children":[]}'
	. ']}]}',
	$iso_recent, $long, $iso_recent, $long,
);

my $zulip = sprintf(
	'{"messages":['
	. '{"stream_id":7,"id":555,"subject":"type class & stuff","display_recipient":"general","sender_full_name":"LeanUser","timestamp":%d,'
	. '"reactions":[1,2,3,4,5,6,7],"content":"@_**Someone** [said](https://x): ```quote\nquoted\n```\n> line\n@**Bob|12** [see](https://example.invalid) %s"}'
	. ']}',
	$now - 1800, $long,
);

my $ea_forum = '<rss><channel>'
	. "<item><title>Comment on First Take</title><link>https://forum.effectivealtruism.org/posts/a#1</link><dc:creator><![CDATA[EAuthor1]]></dc:creator><pubDate>$rfc_recent</pubDate><description><![CDATA[<p>$long</p> Discuss]]></description></item>"
	. "<item><title>Comment on Second Take</title><link>https://forum.effectivealtruism.org/posts/a#2</link><dc:creator><![CDATA[EAuthor2]]></dc:creator><pubDate>$rfc_recent</pubDate><description><![CDATA[<p>$long</p> Discuss]]></description></item>"
	. '</channel></rss>';

my $af = sprintf(
	'{"data":{"comments":{"results":[{"_id":"af1","baseScore":25,"postedAt":"%s","pageUrl":"https://www.alignmentforum.org/posts/x#af1","user":{"displayName":"AFUser"},"post":{"title":"Alignment Thread"},"htmlBody":"<p>%s</p>"}]}}}',
	$iso_recent, $long,
);

my $mathstodon = sprintf(
	'['
	. '{"spoiler_text":"cw","sensitive":false,"language":"en","content":"<p>%s</p>","account":{"display_name":"SkipCW"},"url":"https://mathstodon.xyz/@skip/1","created_at":"%s","favourites_count":99},'
	. '{"spoiler_text":"","sensitive":false,"language":"fr","content":"<p>%s</p>","account":{"display_name":"SkipFR"},"url":"https://mathstodon.xyz/@skip/2","created_at":"%s","favourites_count":98},'
	. '{"spoiler_text":"","sensitive":false,"language":"en","content":"<p>https://example.invalid/link %s</p>","account":{"display_name":"","acct":"math_handle"},"url":"https://mathstodon.xyz/@math_handle/3","created_at":"%s","favourites_count":20}'
	. ']',
	$long, $iso_recent, $long, $iso_recent, $long, $iso_recent,
);

my $bluesky = sprintf(
	'{"feed":['
	. '{"reason":{"$type":"repost"},"post":{"uri":"at://did:plc:1/app.bsky.feed.post/skip1","author":{"handle":"reposter.bsky.social","displayName":"Reposter"},"record":{"text":"%s","createdAt":"%s"},"likeCount":99}},'
	. '{"post":{"uri":"at://did:plc:2/app.bsky.feed.post/abc99","author":{"handle":"geo.bsky.social","displayName":""},"record":{"text":"%s","createdAt":"%s"},"likeCount":22}}'
	. ']}',
	$long, $iso_recent, $long, $iso_recent,
);

{
	no warnings qw(redefine once);
	*fetch_url = sub {
		my ($url) = @_;
		print STDERR "GET $url\n";
		return $tao if $url =~ m{terrytao\.wordpress\.com/comments};
		return $acx_archive if $url =~ m{astralcodexten\.com/api/v1/archive};
		return $acx_comments if $url =~ m{astralcodexten\.com/api/v1/post/42/comments};
		return $zulip if $url =~ m{leanprover\.zulipchat\.com/json/messages};
		return $ea_forum if $url =~ m{forum\.effectivealtruism\.org/feed\.xml};
		return $af if $url =~ m{alignmentforum\.org/graphql};
		return $mathstodon if $url =~ m{mathstodon\.xyz/api/v1/timelines/public};
		return $bluesky if $url =~ m{public\.api\.bsky\.app/xrpc/app\.bsky\.feed\.getFeed};
		return '';
	};
}
my $result = do $job;
die $@ if $@;
die $! unless defined $result;
DRIVER

sub run_job {
	my ($run) = @_;
	my $log = "$tmp/log-$run";
	my $status = system("'$^X' '-I$FindBin::Bin/lib' '$driver' '$FindBin::Bin/../sbin/forum-update' '$feed' 2> '$log'");
	return ($status, read_file($log));
}

sub items {
	my ($name) = @_;
	my @found = -e "$feed/forums/$name.xml" ? read_file("$feed/forums/$name.xml") =~ /<item>(.*?)<\/item>/gs : ();
	return @found;
}

my ($st1, $log1) = run_job(1);
is($st1, 0, 'run 1 succeeds');

my @tao = items('tao');
is(scalar @tao, 1, 'tao: one pick');
like($tao[0], qr{New comment by Terence Tao in &quot;Post &amp; Proof&quot;}, 'tao: author bonus beats higher like_count reader and skips pingback');

my @zulip = items('lean-zulip');
is(scalar @zulip, 1, 'lean-zulip: one pick');
like($zulip[0], qr{New comment by LeanUser in &quot;general &gt; type class &amp; stuff&quot;}, 'lean-zulip: formats stream and topic');
like($zulip[0], qr{<link>https://leanprover\.zulipchat\.com/#narrow/channel/7/topic/type\.20class\.20\.26\.20stuff/near/555</link>}, 'lean-zulip: dot-encodes topic in link');
unlike($zulip[0], qr/quoted|Someone/, 'lean-zulip: strips quote blocks and attribution');
like($zulip[0], qr/Bob see This detailed/, 'lean-zulip: unwraps mention and markdown link');

my @ea = items('ea-forum');
is(scalar @ea, 1, 'ea-forum: one pick');
like($ea[0], qr{New comment by EAuthor1 in &quot;First Take&quot;}, 'ea-forum: picks highest-ranked item first and strips Comment on prefix');
unlike($ea[0], qr/Discuss<\/description>/, 'ea-forum: strips trailing Discuss');

my @af = items('alignment-forum');
is(scalar @af, 1, 'alignment-forum: one pick');
like($af[0], qr{New comment by AFUser in &quot;Alignment Thread&quot;}, 'alignment-forum: reads GraphQL results');

my @ms = items('mathstodon');
is(scalar @ms, 1, 'mathstodon: one pick');
like($ms[0], qr{New comment by math_handle in &quot;This detailed}, 'mathstodon: skips CW/non-en, falls back to acct, strips leading URL from opening');

my @bsky = items('bluesky');
is(scalar @bsky, 1, 'bluesky: one pick');
like($bsky[0], qr{New comment by geo\.bsky\.social in &quot;This detailed}, 'bluesky: skips repost reason and falls back to handle');
like($bsky[0], qr{<link>https://bsky\.app/profile/geo\.bsky\.social/post/abc99</link>}, 'bluesky: constructs web post link from at:// URI');

is(scalar items('acx'), 0, 'acx run 1: no pick before archive is saved');
unlike($log1, qr{/api/v1/post/43/comments}, 'acx run 1: never queues paid-only post');

my ($st2, $log2) = run_job(2);
is($st2, 0, 'run 2 succeeds');
like($log2, qr{/api/v1/post/42/comments}, 'acx run 2: fetches comments for public archive post');
unlike($log2, qr{/api/v1/post/43/comments}, 'acx run 2: does not fetch comments for paid-only post');
my @acx = items('acx');
is(scalar @acx, 1, 'acx run 2: picks nested non-deleted child comment');
like($acx[0], qr{New comment by NestedAuthor in &quot;ACX Thread&quot;}, 'acx run 2: preserves archive thread title');
like($acx[0], qr{<link>https://www\.astralcodexten\.com/p/sample-post/comment/101</link>}, 'acx run 2: constructs comment link');

done_testing;
