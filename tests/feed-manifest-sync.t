#!/usr/bin/perl
# Offline: prove tests/feed-manifest-sync.t
# Proves /feeds-manifest.json stays in sync after feed-update, sg-update --render, and partial feed-update failure.
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(decode_json);
use POSIX qw(strftime);
use Test::More;
use Time::Local qw(timegm);
use lib "$FindBin::Bin/lib";
use TestFiles;

my $tmp = tempdir(CLEANUP => 1);
my $out = "$tmp/out";
make_path($out);
copy("$FindBin::Bin/../sbin/feed-common.pl", "$tmp/feed-common.pl") or die $!;

my $feed_job = "$FindBin::Bin/../sbin/feed-update";
my $sg_job = "$FindBin::Bin/../sbin/sg-update";
my $driver = "$tmp/driver.pl";
my $notes_reading = "$tmp/reading-notes.tsv";
my $notes_policy = "$tmp/policy-notes.tsv";
my $bets = "$tmp/bets.txt";
write_file($notes_reading, '');
write_file($notes_policy, '');
write_file($bets, "id\tmade\n");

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
my $version = $ENV{FIXTURE_VERSION} // 'v1';
my $fail_forecasters = $ENV{FIXTURE_FAIL_FORECASTERS} // 0;
my $sg_pub = 'Sun, 29 Nov 2026';
{
	no warnings qw(redefine once);
	*fetch_url = sub {
		my ($url) = @_;
		if ($url =~ m{gov\.sg/}) {
			return "<rss><channel><item><title>Policy notice $version</title><link>https://example.invalid/sg</link><pubDate>$sg_pub</pubDate></item></channel></rss>";
		}
		if ($url =~ m{stallman\.org|export\.arxiv\.org|terrytao\.wordpress\.com|columbia\.edu|hnrss\.org/bestcomments}) {
			return "<rss><channel><item><title>Reading $version</title><link>https://example.invalid/$version/" . length($url) . "</link><pubDate>$pub</pubDate><description>Body $version</description></item></channel></rss>";
		}
		return '' if $fail_forecasters;
		if ($url =~ m{hnrss\.org/threads|lesswrong\.com/feed}) {
			return "<rss><channel><item><title>Forecaster $version</title><link>https://example.invalid/f/$version/" . length($url) . "</link><pubDate>$pub</pubDate><description>I predict 70% chance.</description></item></channel></rss>";
		}
		return '';
	};
}
my $result = do $job;
die $@ if $@;
die $! unless defined $result;
DRIVER

sub verify_manifest {
	my ($label, @expected) = @_;
	my $raw = read_file("$out/feeds-manifest.json");
	my $data = decode_json($raw);
	my %by_path = map { $_->{path} => $_ } @{ $data->{files} };
	for my $name (@expected) {
		my $entry = $by_path{"/$name"};
		ok(defined $entry, "$label: manifest lists /$name");
		my $content = read_file("$out/$name");
		is($entry->{bytes}, length($content), "$label: /$name byte count matches file");
		is($entry->{sha256}, sha256_hex($content), "$label: /$name sha256 matches file");
	}
}

# 1. Full feed-update writes reading.txt, forecasters.txt, and matching manifest.
{
	local $ENV{FIXTURE_VERSION} = 'v1';
	local $ENV{FIXTURE_FAIL_FORECASTERS} = 0;
	is(system($^X, "-I$FindBin::Bin/lib", $driver, $feed_job, "$out/feed.xml", $notes_reading, $bets), 0, 'initial feed-update succeeds');
	verify_manifest('after feed-update', 'reading.txt', 'forecasters.txt');
}

# 2. sg-update full run updates singapore-policy-actionables.txt and syncs manifest.
{
	local $ENV{FIXTURE_VERSION} = 'v1';
	is(system($^X, "-I$FindBin::Bin/lib", $driver, $sg_job, $out, $notes_policy), 0, 'sg-update fetch succeeds');
	verify_manifest('after sg-update fetch', 'reading.txt', 'forecasters.txt', 'singapore-policy-actionables.txt');
}

# 3. sg-update --render changes singapore-policy-actionables.txt and immediately updates manifest.
{
	use Digest::MD5 qw(md5_hex);
	my $id = substr md5_hex('https://example.invalid/sg'), 0, 8;
	my $before = read_file("$out/singapore-policy-actionables.txt");
	write_file($notes_policy, "$id\t10\tActionable resident note.\n");
	utime 0, 0, "$out/singapore-policy-actionables.txt" or die $!;
	is(system($^X, "-I$FindBin::Bin/lib", $driver, $sg_job, '--render', $out, $notes_policy), 0, 'sg-update --render succeeds');
	isnt(read_file("$out/singapore-policy-actionables.txt"), $before, 'sg-update --render updated singapore-policy-actionables.txt');
	verify_manifest('after sg-update --render', 'reading.txt', 'forecasters.txt', 'singapore-policy-actionables.txt');
}

# 4. Partial feed-update failure: reading.txt updates, forecasters fail and die, manifest STILL matches new reading.txt.
{
	local $ENV{FIXTURE_VERSION} = 'v2';
	local $ENV{FIXTURE_FAIL_FORECASTERS} = 1;
	my $before = read_file("$out/reading.txt");
	my $rc = system("'$^X' '-I$FindBin::Bin/lib' '$driver' '$feed_job' '$out/feed.xml' '$notes_reading' '$bets' 2>/dev/null");
	isnt($rc, 0, 'partial feed-update fails when all forecasters fail');
	isnt(read_file("$out/reading.txt"), $before, 'partial feed-update still published new reading.txt');
	verify_manifest('after partial feed-update failure', 'reading.txt', 'forecasters.txt', 'singapore-policy-actionables.txt');
}

done_testing;
