#!/usr/bin/perl
# Offline: prove tests/feed-forecasters.t
# Characterization tests for feed-update's forecaster pipeline: read_bets, repeat_of validation,
# live quote checks, candidate extraction, person tallying, render_bets verdicts, and forecasters.xml.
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
my $out = "$tmp/out";
make_path($out);
copy("$FindBin::Bin/../sbin/feed-common.pl", "$tmp/feed-common.pl") or die $!;
my $job = "$FindBin::Bin/../sbin/feed-update";
my $driver = "$tmp/driver.pl";
my $notes = "$tmp/notes.tsv";
my $bets = "$tmp/bets.txt";
write_file($notes, '');

my @cols = qw(id made by claim quote url archive market price price_at side p source due outcome settled evidence factor running_e edited fermi fermi_url sha256 revises repeat_of correction);
sub bet_row {
	my (%r) = @_;
	return join("\t", map { $r{$_} // '' } @cols);
}

write_file($bets, join("\n",
	join("\t", @cols),
	# 1. Resolved bet by Zvi, live quote present in feed
	bet_row(
		id => '11111111', made => '2026-01-10T12:00:00Z', by => 'Zvi', claim => 'First resolved claim',
		quote => 'I predict 70% chance', url => 'https://thezvi.wordpress.com/post-1',
		archive => 'https://web.archive.org/web/20260110120000/https://thezvi.wordpress.com/post-1',
		market => 'https://manifold.markets/q/m1', price => '0.50', price_at => '2026-01-10T11:00Z',
		p => '0.70', source => 'https://manifold.markets/q/m1', due => '2026-02-01',
		outcome => 'yes', settled => '2026-02-01', evidence => 'https://manifold.markets/q/m1',
		factor => '1.4', running_e => '1.4', fermi => 'Within bounds', fermi_url => 'https://example.invalid/f1',
		sha256 => '0123456789abcdef0123',
	),
	# 2. Valid repeat_of by Zvi on same market, settled yes (should not increment scored or show factor)
	bet_row(
		id => '22222222', made => '2026-01-15T12:00:00Z', by => 'Zvi', claim => 'Repeat claim on same market',
		quote => 'Still 70% chance', url => 'https://thezvi.wordpress.com/post-2',
		archive => 'https://web.archive.org/web/20260115120000/https://thezvi.wordpress.com/post-2',
		market => 'https://manifold.markets/q/m1', price => '0.55', price_at => '2026-01-15T11:00Z',
		p => '0.70', source => 'https://manifold.markets/q/m1', due => '2026-02-01',
		outcome => 'yes', settled => '2026-02-01', evidence => 'https://manifold.markets/q/m1',
		factor => '1.2', running_e => '1.4', fermi => 'Same check', fermi_url => 'https://example.invalid/f1',
		sha256 => 'abcdef0123456789abcd', revises => '11111111', repeat_of => '11111111', correction => 'Clarified wording',
	),
	# 3. Overdue open bet by gwern with missing quote in live feed + invalid repeat_of (different person)
	bet_row(
		id => '33333333', made => '2026-01-05T08:30:00Z', by => 'gwern', claim => 'Overdue open claim',
		quote => 'Original vanished quote', url => 'https://gwern.substack.com/p/post-3',
		archive => 'https://web.archive.org/web/20260105083000/https://gwern.substack.com/p/post-3',
		market => 'https://manifold.markets/q/m1', price => '0.005', price_at => '2026-01-05T08:00Z',
		side => 'no', source => 'https://manifold.markets/q/m1', due => '2020-01-01',
		outcome => 'open', fermi => 'Plausible', fermi_url => 'https://example.invalid/f3',
		sha256 => 'fedcba9876543210fedc', repeat_of => '11111111',
	),
	# 4. Void bet by wmf
	bet_row(
		id => '44444444', made => '2026-01-20T09:00:00Z', by => 'wmf', claim => 'Voided claim',
		quote => 'Will happen', url => 'https://news.ycombinator.com/item?id=444',
		archive => 'https://web.archive.org/web/20260120090000/https://news.ycombinator.com/item?id=444',
		market => 'https://polymarket.com/event/v1', price => '0.995', price_at => '2026-01-20T08:00Z',
		p => '0.995', source => 'https://polymarket.com/event/v1', due => '2026-03-01',
		outcome => 'void', settled => '2026-03-02', evidence => 'https://polymarket.com/event/v1',
		fermi => 'N/A', fermi_url => 'https://example.invalid/f4', sha256 => 'aaaa1111bbbb2222cccc',
	),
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
{
	no warnings qw(redefine once);
	*fetch_url = sub {
		my ($url) = @_;
		if ($url =~ m{stallman\.org|export\.arxiv\.org|terrytao\.wordpress\.com|columbia\.edu|hnrss\.org/bestcomments}) {
			return "<rss><channel><item><title>Reading item</title><link>https://example.invalid/" . length($url) . "</link><pubDate>$pub</pubDate><description>Body.</description></item></channel></rss>";
		}
		if ($url =~ m{thezvi\.wordpress\.com}) {
			return "<rss><channel>"
				. "<item><title>Post 1</title><link>https://thezvi.wordpress.com/post-1</link><pubDate>$pub</pubDate><description>Intro. I   predict\n70% chance of this.</description></item>"
				. "<item><title>New Claim Post</title><link>https://thezvi.wordpress.com/new-claim</link><pubDate>$pub</pubDate><description>Context before. I confidently predict that widgets double next year.</description></item>"
				. "<item><title>Market Link Post</title><link>https://thezvi.wordpress.com/market-only</link><pubDate>$pub</pubDate><description>Look at https://manifold.markets/q/new for details.</description></item>"
				. "</channel></rss>";
		}
		if ($url =~ m{gwern\.substack\.com}) {
			return "<rss><channel><item><title>Post 3</title><link>https://gwern.substack.com/p/post-3</link><pubDate>$pub</pubDate><description>Completely edited text without the quote.</description></item></channel></rss>";
		}
		return '<rss version="2.0"><channel></channel></rss>' if $url =~ m{lesswrong\.com/feed};
		return '';
	};
}
my $result = do $job;
die $@ if $@;
die $! unless defined $result;
DRIVER

my $rc = system($^X, "-I$FindBin::Bin/lib", $driver, $job, "$out/feed.xml", $notes, $bets);
is($rc, 0, 'feed-update succeeds');

my $html = read_file("$out/forecasters.html");
like($html, qr{<tr><td>Zvi</td><td>2</td><td>2</td><td>1</td><td>1\.4</td></tr>}, 'Zvi tally counts 2 bets, 2 settled, 1 scored (repeat excluded)');
like($html, qr{<tr><td>gwern</td><td>1</td><td>0</td><td>0</td><td></td></tr>}, 'gwern tally has 1 open bet');
like($html, qr{<tr><td>wmf</td><td>1</td><td>1</td><td>0</td><td></td></tr>}, 'wmf tally counts void as settled but not scored');
like($html, qr{Still in its feed at .*, and the quote is still there\.}, 'live check ignores whitespace differences for present quote');
like($html, qr{Still in its feed at .*, but the quote is no longer in the text\.}, 'live check reports missing quote');
like($html, qr{Open: the due date has passed and the source has not resolved\.}, 'overdue open bet message');
like($html, qr{Void: the source cancelled or only partly resolved it}, 'void bet message');
like($html, qr{Not scored separately: uses the same recorded market as <a href="#bet-11111111">bet 11111111</a>\.}, 'valid repeat_of note rendered');
like($html, qr{Revises <a href="#bet-11111111">bet 11111111</a>\.}, 'revises link rendered');
like($html, qr{<p>Correction: Clarified wording</p>}, 'correction rendered');
like($html, qr{archive\.org snapshot 2026-01-10}, 'archive snapshot date formatted');
like($html, qr{0\.5%}, 'extreme low probability formatted with one decimal');
like($html, qr{99\.5%}, 'extreme high probability formatted with one decimal');
# Bet 33333333 had repeat_of=11111111 with different author (gwern vs Zvi) -> repeat_of must be stripped.
my ($card3) = $html =~ m{(<li id="bet-33333333">.*?</li>)}s;
unlike($card3, qr{Not scored separately}, 'mismatched-author repeat_of is ignored');

my $xml = read_file("$out/forecasters.xml");
like($xml, qr{<guid isPermaLink="false">bet-11111111</guid>}, 'XML has made item for bet 1');
like($xml, qr{<guid isPermaLink="false">bet-11111111-yes</guid>.*Factor against the market: 1\.4\. Running score of Zvi: 1\.4\.}, 'XML has settled item with factor for bet 1');
like($xml, qr{<guid isPermaLink="false">bet-22222222-yes</guid>.*Not scored separately: uses the same recorded market as bet 11111111\.}, 'XML settled repeat omits factor');
like($xml, qr{<guid isPermaLink="false">bet-44444444-void</guid>.*Void: no change to the running score\.}, 'XML void item message');

my $txt = read_file("$out/forecasters.txt");
unlike($txt, qr{https://thezvi\.wordpress\.com/post-1}, 'already recorded bet URL excluded from candidates');
like($txt, qr{https://thezvi\.wordpress\.com/new-claim\t.*I confidently predict}, 'claim_rule candidate extracted');
like($txt, qr{https://thezvi\.wordpress\.com/market-only\tlinks a market$}, 'market-link candidate extracted');

done_testing;
