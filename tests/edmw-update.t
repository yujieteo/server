#!/usr/bin/perl
# Offline: prove tests/edmw-update.t
# Characterization tests for edmw-update's parsing, page selection, ranking, choosing, and state I/O.
use strict;
use warnings;
use File::Copy qw(copy);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use lib "$FindBin::Bin/lib";
use TestFiles;

my $tmp = tempdir(CLEANUP => 1);
copy("$FindBin::Bin/../sbin/feed-common.pl", "$tmp/feed-common.pl") or die $!;
my $src = read_file("$FindBin::Bin/../sbin/edmw-update");
$src =~ s{^require "\$FindBin::Bin/feed-common\.pl";\n}{}m;
$src =~ s/\nmy \$now = time;.*//s;
my $lib = "$tmp/edmw-lib.pl";
write_file($lib, "$src\n1;\n");

my $now = 1_780_000_000;
my $out = `$^X -I"$FindBin::Bin/lib" -e '
	use strict;
	use warnings;
	require "\$ARGV[0]/feed-common.pl";
	require "\$ARGV[1]";
	my \$now = \$ARGV[2];

	# 1. threads_in: skips sticky, handles K count and pageJump
	my \$list_html = qq{
		<div class="structItem structItem--thread structItem-status--sticky ">
			<a href="/threads/sticky.1/" data-tp-primary="on">Sticky</a>
			<span class="structItem-startDate"><time data-time="} . (\$now - 100) . qq{"></time></span>
			<dt>Replies</dt><dd>500</dd>
		</div>
		<div class="structItem structItem--thread ">
			<a href="/threads/hot-topic.42/" data-tp-primary="on">Hot &amp; Busy Topic</a>
			<span class="structItem-startDate"><time data-time="} . (\$now - 3600) . qq{"></time></span>
			<span class="structItem-pageJump"><a href="page-2">2</a><a href="page-75">75</a></span>
			<dt>Replies</dt><dd>1.5K</dd>
		</div>
	};
	my \@threads = threads_in(\$list_html);
	print "threads=", scalar(\@threads), "|", \$threads[0]{id}, "|", \$threads[0]{replies}, "|", \$threads[0]{last}, "|", \$threads[0]{title}, "\n";

	# 2. pages_for: small span vs large span
	print "pages_small=", join(",", pages_for({ last => 3 }, 20)), "\n";
	print "pages_large=", join(",", pages_for({ last => 20 }, 200)), "\n";

	# 3. comments_in: counts <bdi> and "and N others"
	my \$page_html = qq{
		<article class="message message--post " data-author="Alice" data-content="post-101">
			<time data-time="} . (\$now - 300) . qq{" itemprop="datePublished"></time>
			<a class="reactionsBar-link"><bdi>u1</bdi><bdi>u2</bdi> and 6 others</a>
			<div class="bbWrapper"><blockquote>Quoted text</blockquote><p>Actual insightful reply with plenty of characters to pass threshold.</p></div></article>
	};
	my \@comments = comments_in(\$page_html);
	print "comments=", scalar(\@comments), "|", \$comments[0]{reactions}, "|", \$comments[0]{body}, "\n";

	# 4. ranked: fresh thread uses total replies, older thread uses delta, stale/blocked skipped
	my \@snaps = (
		{ time => \$now - 72000, id => 10, replies => 100, start => \$now - 5 * 86400, last => 6, path => "/threads/old.10/", title => "Steady topic" },
		{ time => \$now - 600,   id => 10, replies => 145, start => \$now - 5 * 86400, last => 8, path => "/threads/old.10/", title => "Steady topic" },
		{ time => \$now - 600,   id => 11, replies => 30,  start => \$now - 3600,      last => 2, path => "/threads/new.11/", title => "New topic" },
		{ time => \$now - 600,   id => 12, replies => 999, start => \$now - 40 * 86400, last => 50, path => "/threads/ancient.12/", title => "Ancient chit chat" },
	);
	my \@r = ranked(\$now, \\\@snaps);
	print "ranked=", join(",", map { "\$_->{id}:\$_->{gain}" } \@r), "\n";

	# 5. choose: picks comments and threads; returns undef when scanned > 0 and nothing fetched
	my \$picked = choose(\$now, [{ id => 11, path => "/threads/new.11/", title => "New topic", gain => 30, last => 1 }], [], { "11 1" => \$page_html });
	print "chosen=", scalar(\@\$picked), "|", join("|", map { \$_->{title} } \@\$picked), "\n";
	my \$failed = choose(\$now, [{ id => 11, path => "/threads/new.11/", title => "New topic", gain => 30, last => 1 }], [], { "11 1" => "" });
	print "failed=", (defined \$failed ? "defined" : "undef"), "\n";
' "$tmp" "$lib" "$now"`;

like($out, qr/^threads=1\|42\|1500\|75\|Hot & Busy Topic$/m, 'threads_in skips sticky, expands K via last*20, and unescapes title');
like($out, qr/^pages_small=2,3$/m, 'pages_for returns contiguous range for small span');
like($out, qr/^pages_large=10,15,20$/m, 'pages_for samples 3 pages across large span');
like($out, qr/^comments=1\|8\|Actual insightful reply with plenty of characters to pass threshold\.$/m, 'comments_in counts reactions and strips blockquote');
like($out, qr/^ranked=10:45,11:30$/m, 'ranked computes delta vs fresh gain and excludes threads older than 30 days');
like($out, qr/^chosen=2\|New topic \(\+30 replies\)\|New comment by Alice in "New topic"$/m, 'choose returns thread and comment picks');
like($out, qr/^failed=undef$/m, 'choose returns undef when no scanned thread page loaded');

done_testing;
