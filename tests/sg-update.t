#!/usr/bin/perl
# Offline: prove tests/sg-update.t
# Characterization tests for sg-update's parsing, classification, scoring,
# deduplication, windowing, truncation, failure guards, render-only mode, and output formats.
use strict;
use warnings;
use Digest::MD5 qw(md5_hex);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use lib "$FindBin::Bin/lib";
use TestFiles;
use Time::Local qw(timegm);

my $tmp = tempdir(CLEANUP => 1);
copy("$FindBin::Bin/../sbin/feed-common.pl", "$tmp/feed-common.pl") or die $!;
my $job = "$FindBin::Bin/../sbin/sg-update";
my $driver = "$tmp/driver.pl";

write_file($driver, <<'DRIVER');
use strict;
use warnings;
use FindBin;
BEGIN { *CORE::GLOBAL::sleep = sub { 0 } }
require "$FindBin::Bin/feed-common.pl";
my $job = shift @ARGV;
my $fixtures_dir = $ENV{FIXTURE_DIR} // die 'FIXTURE_DIR required';
my $real_publish = \&publish;
{
	no warnings qw(redefine once);
	*fetch_url = sub {
		my ($url) = @_;
		die 'unexpected fetch in render-only mode' if $ENV{FIXTURE_RENDER};
		my $map = {
			'reach.gov.sg' => 'reach',
			'egazette.gov.sg' => 'gazette',
			'mof.gov.sg' => 'mof',
			'mom.gov.sg' => 'mom',
			'mti.gov.sg' => 'mti',
			'moh.gov.sg' => 'moh',
			'ura.gov.sg' => 'ura',
			'mha.gov.sg' => 'mha',
			'mddi.gov.sg' => 'mddi',
			'mse.gov.sg' => 'mse',
			'mot.gov.sg' => 'mot',
			'pmo.gov.sg' => 'pmo',
			'acra.gov.sg' => 'acra',
			'gov.sg/explainers' => 'govsg',
		};
		for my $host (sort keys %$map) {
			next unless index($url, $host) >= 0;
			my $file = "$fixtures_dir/$map->{$host}";
			return -e $file ? slurp($file) : '';
		}
		return '';
	};
	*publish = sub {
		$real_publish->(@_);
		if (defined $ENV{FIXTURE_TIME} && $_[0] =~ m{/sg-cache/}) {
			utime $ENV{FIXTURE_TIME}, $ENV{FIXTURE_TIME}, $_[0] or die $!;
		}
	};
}
my $result = do $job;
die $@ if $@;
die $! unless defined $result;
DRIVER

sub id_of {
	my ($link) = @_;
	return substr md5_hex($link), 0, 8;
}

sub rss_item {
	my ($title, $link, $pub_date, @cats) = @_;
	my $cats_xml = join '', map { "<category>$_</category>" } @cats;
	return "<item><title>$title</title><link>$link</link><pubDate>$pub_date</pubDate>$cats_xml</item>\n";
}

sub rss_doc {
	my (@items) = @_;
	return "<rss version=\"2.0\"><channel>\n" . join('', @items) . "</channel></rss>\n";
}

sub run_sg {
	my ($out_dir, $notes_file, $fixtures_dir, $time, $render) = @_;
	local $ENV{FIXTURE_DIR} = $fixtures_dir;
	local $ENV{FIXTURE_TIME} = $time;
	local $ENV{FIXTURE_RENDER} = $render ? 1 : 0;
	my @args = ($^X, "-I$FindBin::Bin/lib", $driver, $job, ($render ? '--render' : ()), $out_dir, $notes_file);
	my $pid = open my $pipe, '-|';
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		open STDERR, '>&', \*STDOUT;
		exec @args;
		exit 127;
	}
	local $/;
	my $output = <$pipe> // '';
	close $pipe;
	return ($?, $output);
}

sub parse_txt_rows {
	my ($txt) = @_;
	my @rows;
	for my $line (split /\n/, $txt) {
		next if $line eq '' || $line =~ /^#/;
		my @cols = split /\t/, $line, -1;
		my %row;
		@row{qw(id score date source kind lenses why title link note)} = @cols;
		push @rows, \%row;
	}
	return @rows;
}

# Fixed clock: 2026-12-05 01:10:00 SGT (2026-12-04 17:10:00 UTC).
my $now = timegm(0, 10, 17, 4, 11, 2026);

# --- Scenario 1: Full parsing, filtering, classification, scoring, dedup, sorting, pruning, rendering ---
{
	my $out = "$tmp/s1-out";
	my $fix = "$tmp/s1-fix";
	my $notes = "$tmp/s1-notes.tsv";
	make_path("$out/sg-cache", $fix);
	write_file("$out/sg-cache/obsolete-agency", "stale");

	# REACH: open within 120d (100d old, age capped at 5 -> -10), open outside 120d (dropped), closed within 28d.
	write_file("$fix/reach", rss_doc(
		rss_item('Public Feedback on CPF Housing Grant', 'https://example.invalid/reach-open-100d', 'Thu, 27 Aug 2026', 'Open'),
		rss_item('Too Old Open Consultation', 'https://example.invalid/reach-open-122d', 'Wed, 05 Aug 2026', 'Open'),
		rss_item('Closed Feedback Exercise', 'https://example.invalid/reach-closed', 'Fri, 04 Dec 2026', 'Closed'),
	));

	# Gazette: Bills Supplement -> bill, Acts Supplement -> law, Subsidiary Legislation -> law,
	# Government Gazette -> filtered out.
	write_file("$fix/gazette", rss_doc(
		rss_item('Income Tax (Amendment) Bill', 'https://example.invalid/gaz-bill', 'Sat, 05 Dec 2026', 'Bills Supplement'),
		rss_item('Employment Act 2026', 'https://example.invalid/gaz-act', 'Fri, 04 Dec 2026', 'Acts Supplement'),
		rss_item('Housing Regulations 2026', 'https://example.invalid/gaz-sls', 'Fri, 04 Dec 2026', 'Subsidiary Legislation Supplement'),
		rss_item('Routine Gazette Notice', 'https://example.invalid/gaz-drop', 'Sat, 05 Dec 2026', 'Government Gazette'),
	));

	# MOF: CDATA + HTML tags + entities + control chars, invalid RSS entries (empty title, http link,
	# bad date, unknown month, oversized link), non-REACH consultation (uncapped age + 28d window),
	# duplicate link that should win over MTI, future-dated item (dropped).
	my $long_link = 'https://example.invalid/' . ('a' x 2001);
	write_file("$fix/mof", rss_doc(
		rss_item("<![CDATA[  <b>GST &amp; Tax</b>\x07\tEnhancement   ]]>", 'https://example.invalid/mof-plain', 'Sat, 05 Dec 2026', 'Press Release'),
		rss_item('MOF Seeks Public Feedback on Budget', 'https://example.invalid/mof-consult-10d', 'Wed, 25 Nov 2026'),
		rss_item('MOF Seeks Public Feedback Too Old', 'https://example.invalid/mof-consult-35d', 'Sat, 31 Oct 2026'),
		rss_item('Shared Policy Launch', 'https://example.invalid/shared-link', 'Sat, 05 Dec 2026'),
		rss_item('Future Tax Announcement', 'https://example.invalid/mof-future', 'Sun, 06 Dec 2026'),
		rss_item('   ', 'https://example.invalid/mof-empty-title', 'Sat, 05 Dec 2026'),
		rss_item('Insecure HTTP Link', 'http://example.invalid/mof-http', 'Sat, 05 Dec 2026'),
		rss_item('Link With Spaces', 'https://example.invalid/has space', 'Sat, 05 Dec 2026'),
		rss_item('Oversized Link', $long_link, 'Sat, 05 Dec 2026'),
		rss_item('Unknown Month Date', 'https://example.invalid/mof-bad-month', 'Sat, 05 Foo 2026'),
		rss_item('Missing PubDate', 'https://example.invalid/mof-no-date', ''),
	));

	# MOM: HTML parser with valid item, invalid calendar date (Feb 31), and empty title.
	write_file("$fix/mom", join("\n",
		'<a id="ctl00_TitleLink" href="/newsroom/press-releases/2026/wage-guidelines">New <b>Wage</b> &amp; Hiring Deadline</a>',
		'<time datetime="2026-12-03">3 Dec 2026</time>',
		'<a id="ctl01_TitleLink" href="/newsroom/press-releases/2026/bad-date">Invalid Date Release</a>',
		'<time datetime="2026-02-31">31 Feb 2026</time>',
		'<a id="ctl02_TitleLink" href="/newsroom/press-releases/2026/empty-title">   </a>',
		'<time datetime="2026-12-04">4 Dec 2026</time>',
	));

	# MTI: duplicate link (must lose to MOF), reply with data bonus, release with data word (no data bonus).
	write_file("$fix/mti", rss_doc(
		rss_item('Shared Policy Launch Duplicate', 'https://example.invalid/shared-link', 'Sat, 05 Dec 2026'),
		rss_item('Reply to PQ on Breakdown of Foreign Workers', 'https://example.invalid/mti-reply-data', 'Sat, 05 Dec 2026'),
		rss_item('Breakdown of Trade Statistics', 'https://example.invalid/mti-release-data', 'Sat, 05 Dec 2026'),
	));

	# MOH: forum letter, speech (tag and title), ceremony penalty, tie-break items (same score & date).
	write_file("$fix/moh", rss_doc(
		rss_item('Clinic Subsidies Update', 'https://example.invalid/moh-letter', 'Sat, 05 Dec 2026', 'Forum Letter'),
		rss_item('Opening Remarks at the Gala Dinner', 'https://example.invalid/moh-speech-ceremony', 'Sat, 05 Dec 2026'),
		rss_item('Regular Notice Alpha', 'https://example.invalid/tie-a', 'Fri, 04 Dec 2026'),
		rss_item('Regular Notice Beta', 'https://example.invalid/tie-b', 'Fri, 04 Dec 2026'),
	));

	# URA: boundary dates (27d old kept, 29d old dropped) + all 3 lenses combined.
	write_file("$fix/ura", rss_doc(
		rss_item('Property Jobs and Housing Schemes', 'https://example.invalid/ura-3lenses', 'Sat, 05 Dec 2026'),
		rss_item('Boundary 27d Notice', 'https://example.invalid/ura-27d', 'Sun, 08 Nov 2026'),
		rss_item('Boundary 29d Notice', 'https://example.invalid/ura-29d', 'Fri, 06 Nov 2026'),
	));

	# gov.sg: explainer kind.
	write_file("$fix/govsg", rss_doc(
		rss_item('What to Know About Vouchers', 'https://example.invalid/govsg-explainer', 'Sat, 05 Dec 2026'),
	));

	# Notes: positive (+99 clamped to +60), negative (-15), zero (note text without 'note' in why).
	my $id_bill = id_of('https://example.invalid/gaz-bill');
	my $id_letter = id_of('https://example.invalid/moh-letter');
	my $id_explainer = id_of('https://example.invalid/govsg-explainer');
	write_file($notes, join("\n",
		"$id_bill\t99\tApplies to YA2027 filings.",
		"$id_letter\t-15\tClarification only; no action needed.",
		"$id_explainer\t0\tReference explainer; nothing to do.",
	) . "\n");

	my ($rc, $stderr) = run_sg($out, $notes, $fix, $now, 0);
	is($rc, 0, "scenario 1 succeeds (output: $stderr)");
	ok(!-e "$out/sg-cache/obsolete-agency", 'stale cache file pruned after fetch');
	ok(-e "$out/sg-cache/fetched", 'fetched stamp exists');

	my $txt = read_file("$out/singapore-policy-actionables.txt");
	my @rows = parse_txt_rows($txt);
	my %by_link = map { $_->{link} => $_ } @rows;

	# Filtering & deduplication checks
	ok(exists $by_link{'https://example.invalid/reach-open-100d'}, 'open REACH 100d kept in 120d window');
	ok(!exists $by_link{'https://example.invalid/reach-open-122d'}, 'open REACH 122d dropped outside 120d window');
	ok(exists $by_link{'https://example.invalid/gaz-bill'}, 'Gazette Bills Supplement kept');
	ok(exists $by_link{'https://example.invalid/gaz-act'}, 'Gazette Acts Supplement kept');
	ok(exists $by_link{'https://example.invalid/gaz-sls'}, 'Gazette Subsidiary Legislation kept');
	ok(!exists $by_link{'https://example.invalid/gaz-drop'}, 'Gazette Government Gazette dropped');
	ok(!exists $by_link{'https://example.invalid/mof-consult-35d'}, 'non-REACH consultation uses 28d window');
	ok(!exists $by_link{'https://example.invalid/mof-future'}, 'future-dated item dropped');
	ok(!exists $by_link{'https://example.invalid/mof-empty-title'}, 'empty title dropped');
	ok(!exists $by_link{'http://example.invalid/mof-http'}, 'non-https link dropped');
	ok(!exists $by_link{'https://example.invalid/has space'}, 'link with space dropped');
	ok(!exists $by_link{$long_link}, 'link > 2000 chars dropped');
	ok(!exists $by_link{'https://example.invalid/mof-bad-month'}, 'unknown month dropped');
	ok(!exists $by_link{'https://example.invalid/mof-no-date'}, 'missing pubDate dropped');
	ok(exists $by_link{'https://www.mom.gov.sg/newsroom/press-releases/2026/wage-guidelines'}, 'MOM valid press release parsed');
	ok(!exists $by_link{'https://www.mom.gov.sg/newsroom/press-releases/2026/bad-date'}, 'MOM invalid date dropped');
	ok(!exists $by_link{'https://www.mom.gov.sg/newsroom/press-releases/2026/empty-title'}, 'MOM empty title dropped');
	ok(exists $by_link{'https://example.invalid/ura-27d'}, '27d item kept in 28d window');
	ok(!exists $by_link{'https://example.invalid/ura-29d'}, '29d item dropped outside 28d window');

	# Deduplication: first source in @sources (MOF before MTI) wins
	is($by_link{'https://example.invalid/shared-link'}{source}, 'MOF', 'dedup keeps earlier source in @sources order');
	is($by_link{'https://example.invalid/shared-link'}{title}, 'Shared Policy Launch', 'dedup keeps earlier source title');

	# Normalization (plain): CDATA, HTML, entities, control chars, whitespace
	my $mof_plain = $by_link{'https://example.invalid/mof-plain'};
	is($mof_plain->{title}, 'GST & Tax Enhancement', 'plain strips CDATA, HTML, control chars, unescapes & collapses spaces');
	is($mof_plain->{kind}, 'release', 'default kind is release');
	is($mof_plain->{lenses}, 'money', 'money lens matched on GST & Tax');
	is($mof_plain->{score}, 52, 'release 25 + money 12 + action 15 = 52');
	is($mof_plain->{why}, 'release 25, money +12, action +15', 'exact why trace for release+lens+action');

	# MOM parsing + age + action + work lens
	my $mom_item = $by_link{'https://www.mom.gov.sg/newsroom/press-releases/2026/wage-guidelines'};
	is($mom_item->{title}, 'New Wage & Hiring Deadline', 'MOM title normalized');
	is($mom_item->{source}, 'MOM', 'MOM source set');
	is($mom_item->{date}, '2026-12-03', 'MOM date formatted in SGT');
	is($mom_item->{score}, 48, 'MOM release 25 + work 12 + action 15 + age -4 = 48');
	is($mom_item->{why}, 'release 25, work +12, action +15, age -4', 'exact MOM why trace');

	# REACH open age cap vs non-REACH consultation uncapped age
	my $reach_open = $by_link{'https://example.invalid/reach-open-100d'};
	is($reach_open->{kind}, 'consultation', 'REACH Open classified as consultation');
	is($reach_open->{lenses}, 'money,services', 'REACH lenses joined by comma in text');
	is($reach_open->{score}, 74, 'consultation 60 + money 12 + services 12 + capped age -10 = 74');
	is($reach_open->{why}, 'consultation 60, money +12, services +12, age -10', 'open REACH age capped at 5 days (-10)');

	my $mof_consult = $by_link{'https://example.invalid/mof-consult-10d'};
	is($mof_consult->{kind}, 'consultation', 'MOF title feedback classified as consultation');
	is($mof_consult->{score}, 52, 'consultation 60 + money 12 + uncapped age -20 = 52');
	is($mof_consult->{why}, 'consultation 60, money +12, age -20', 'non-REACH consultation age is NOT capped');

	# Reply data bonus vs release without data bonus
	my $reply_data = $by_link{'https://example.invalid/mti-reply-data'};
	is($reply_data->{kind}, 'reply', 'Reply to PQ classified as reply');
	is($reply_data->{score}, 42, 'reply 20 + work 12 + data 10 = 42');
	is($reply_data->{why}, 'reply 20, work +12, data +10', 'reply receives data +10 bonus');

	my $release_data = $by_link{'https://example.invalid/mti-release-data'};
	is($release_data->{kind}, 'release', 'non-PQ statistics notice is release');
	is($release_data->{score}, 37, 'release 25 + money 12 (no data bonus) = 37');
	is($release_data->{why}, 'release 25, money +12', 'non-reply does not get data bonus');

	# Speech + ceremony penalty
	my $ceremony = $by_link{'https://example.invalid/moh-speech-ceremony'};
	is($ceremony->{kind}, 'speech', 'Opening Remarks at the Gala Dinner classified as speech');
	is($ceremony->{score}, -25, 'speech 5 + ceremony -30 = -25');
	is($ceremony->{why}, 'speech 5, ceremony -30', 'ceremony penalty applied');

	# Gazette bill + clamped +60 note
	my $bill = $by_link{'https://example.invalid/gaz-bill'};
	is($bill->{kind}, 'bill', 'Gazette Bills Supplement classified as bill');
	is($bill->{score}, 122, 'bill 50 + money 12 + clamped note +60 = 122');
	is($bill->{why}, 'bill 50, money +12, note +60', 'note points clamped to +60');
	is($bill->{note}, 'Applies to YA2027 filings.', 'note text preserved');

	# Letter + negative note
	my $letter = $by_link{'https://example.invalid/moh-letter'};
	is($letter->{kind}, 'letter', 'Forum Letter category classified as letter');
	is($letter->{score}, 2, 'letter 5 + services 12 + note -15 = 2');
	is($letter->{why}, 'letter 5, services +12, note -15', 'negative note formatted with minus sign');

	# Explainer + zero-point note (note text shown, no 'note' in why)
	my $explainer = $by_link{'https://example.invalid/govsg-explainer'};
	is($explainer->{kind}, 'explainer', 'gov.sg classified as explainer');
	is($explainer->{score}, 27, 'explainer 15 + services 12 = 27');
	is($explainer->{why}, 'explainer 15, services +12', 'zero-point note omitted from why');
	is($explainer->{note}, 'Reference explainer; nothing to do.', 'zero-point note text still populated');

	# All 3 lenses combined
	my $three_lenses = $by_link{'https://example.invalid/ura-3lenses'};
	is($three_lenses->{lenses}, 'money,work,services', 'all 3 lenses matched in canonical order');
	is($three_lenses->{score}, 61, 'release 25 + 3*12 = 61');

	# Sorting order: score desc, then date desc, then id asc
	is($rows[0]{link}, 'https://example.invalid/gaz-bill', 'highest-scored item sorts first');
	is($rows[-1]{link}, 'https://example.invalid/ura-27d', 'lowest-scored item (-29) sorts last');
	is($rows[-2]{link}, 'https://example.invalid/moh-speech-ceremony', 'second-lowest-scored item (-25) sorts second to last');
	my @ties = grep { $_->{link} =~ m{/tie-[ab]$} } @rows;
	is(scalar @ties, 2, 'both tie-break items present');
	cmp_ok($ties[0]{id}, 'lt', $ties[1]{id}, 'equal score & date breaks ties by ascending id');
	# mof-plain (score 52, 2026-12-05) vs mof-consult-10d (score 52, 2026-11-25): newer date first
	my ($pos_plain) = grep { $rows[$_]{link} eq 'https://example.invalid/mof-plain' } 0 .. $#rows;
	my ($pos_consult) = grep { $rows[$_]{link} eq 'https://example.invalid/mof-consult-10d' } 0 .. $#rows;
	cmp_ok($pos_plain, '<', $pos_consult, 'equal score breaks ties by newer date first');

	# HTML, XML, and TXT rendering details
	my $html = read_file("$out/singapore-policy-actionables.html");
	like($html, qr{<title>Singapore policy actionables</title>}, 'HTML title present');
	like($html, qr{Fetched 05 Dec 2026\.}, 'HTML built date formatted in SGT');
	like($html, qr{<h3>GST &amp; Tax Enhancement</h3><span class="kind">52</span><p>2026-12-05 · Notice, MOF · money\. No summary yet\.</p>}, 'HTML escapes ampersand and formats label');
	like($html, qr{<h3>Income Tax \(Amendment\) Bill</h3><span class="kind">122</span><p>2026-12-05 · Bill, Gazette · money\. Applies to YA2027 filings\.</p>}, 'HTML shows note text');

	my $xml = read_file("$out/singapore-policy-actionables.xml");
	like($xml, qr{<lastBuildDate>Fri, 04 Dec 2026 17:10:00 GMT</lastBuildDate>}, 'RSS lastBuildDate in GMT');
	like($xml, qr{<item><title>GST &amp; Tax Enhancement</title><link>https://example\.invalid/mof-plain</link><guid isPermaLink="true">https://example\.invalid/mof-plain</guid><pubDate>Fri, 04 Dec 2026 16:00:00 GMT</pubDate><description>Score 52\. Notice, MOF · money\. No summary yet\.</description></item>}, 'RSS item escaped and formatted');

	like($txt, qr{^# Singapore primary documents, ranked by fixed rules\. Fetched 2026-12-05\. Top 120 of the last 28 days}m, 'TXT header date and window');
	like($txt, qr{^# Columns, split by tabs: id, score, date, source, kind, lenses, why, title, link, note\.}m, 'TXT column header');
	my $missing = grep { $_->{note} eq '' } @rows;
	like($txt, qr{^# Every document listed here needs a note\. \Q$missing\E of them have none yet}m, 'TXT missing-notes count matches empty note rows');

	# MOM mismatched links/dates count returns empty -> falls back to cached copy on next run
	write_file("$fix/mom", '<a id="ctl00_TitleLink" href="/newsroom/press-releases/2026/only-link">Lonely Link</a>');
	my ($rc_fb, $err_fb) = run_sg($out, $notes, $fix, $now, 0);
	is($rc_fb, 0, "MOM mismatch falls back cleanly (output: $err_fb)");
	my %after_fb = map { $_->{link} => $_ } parse_txt_rows(read_file("$out/singapore-policy-actionables.txt"));
	ok(exists $after_fb{'https://www.mom.gov.sg/newsroom/press-releases/2026/wage-guidelines'}, 'MOM cache fallback preserves previous press release');
	ok(!exists $after_fb{'https://www.mom.gov.sg/newsroom/press-releases/2026/only-link'}, 'MOM mismatched HTML rejected');
}

# --- Scenario 2: Page (40) vs Text (120) truncation caps ---
{
	my $out = "$tmp/s2-out";
	my $fix = "$tmp/s2-fix";
	my $notes = "$tmp/s2-notes.tsv";
	make_path($out, $fix);
	write_file($notes, '');

	my @many = map {
		rss_item("Notice $_", "https://example.invalid/many/$_", 'Sat, 05 Dec 2026')
	} (1 .. 130);
	for my $name (qw(mof mti moh ura mha mddi mse)) {
		write_file("$fix/$name", rss_doc(@many));
	}

	my ($rc, $stderr) = run_sg($out, $notes, $fix, $now, 0);
	is($rc, 0, "scenario 2 truncation run succeeds (output: $stderr)");

	my $html = read_file("$out/singapore-policy-actionables.html");
	my $xml = read_file("$out/singapore-policy-actionables.xml");
	my @rows = parse_txt_rows(read_file("$out/singapore-policy-actionables.txt"));
	my $html_count = () = $html =~ /<li><a /g;
	my $xml_count = () = $xml =~ /<item>/g;
	is($html_count, 40, 'HTML truncates to top 40 items');
	is($xml_count, 40, 'RSS truncates to top 40 items');
	is(scalar @rows, 120, 'TXT truncates to top 120 items');
}

# --- Scenario 3: Failure guards (quorum < 7/14 and empty window) ---
{
	my $out = "$tmp/s3-out";
	my $fix = "$tmp/s3-fix";
	my $notes = "$tmp/s3-notes.tsv";
	make_path($out, $fix);
	write_file($notes, '');
	write_file("$out/singapore-policy-actionables.txt", "OLD-SENTINEL\n");

	# Only 6 of 14 sources succeed (< half) -> must die and keep old pages.
	for my $name (qw(mof mti moh ura mha mddi)) {
		write_file("$fix/$name", rss_doc(rss_item("Item $name", "https://example.invalid/q/$name", 'Sat, 05 Dec 2026')));
	}
	my ($rc, $output) = run_sg($out, $notes, $fix, $now, 0);
	isnt($rc, 0, 'quorum failure exits non-zero when only 6 of 14 sources work');
	like($output, qr/sg-update: only 6 of 14 sources worked, the old pages stay/, 'quorum failure error message exact');
	is(read_file("$out/singapore-policy-actionables.txt"), "OLD-SENTINEL\n", 'quorum failure preserves old output');

	# 7 of 14 sources succeed, but all items are outside the 28-day window -> must die.
	for my $name (qw(mof mti moh ura mha mddi mse)) {
		write_file("$fix/$name", rss_doc(rss_item("Ancient $name", "https://example.invalid/old/$name", 'Thu, 01 Oct 2026')));
	}
	my ($rc_empty, $out_empty) = run_sg($out, $notes, $fix, $now, 0);
	isnt($rc_empty, 0, 'empty window exits non-zero');
	like($out_empty, qr/sg-update: no documents in the window, the old pages stay/, 'empty window error message exact');
	is(read_file("$out/singapore-policy-actionables.txt"), "OLD-SENTINEL\n", 'empty window preserves old output');
}

# --- Scenario 4: --render gating (first-run fallback, missing notes, up-to-date skip) ---
{
	my $out = "$tmp/s4-out";
	my $fix = "$tmp/s4-fix";
	my $notes = "$tmp/s4-notes.tsv";
	make_path($out, $fix);
	write_file($notes, '');
	for my $name (qw(mof mti moh ura mha mddi mse)) {
		write_file("$fix/$name", rss_doc(rss_item("Seed $name", "https://example.invalid/s4/$name", 'Sat, 05 Dec 2026')));
	}

	# No fetched stamp yet: --render falls back to fetching.
	my ($rc1, $err1) = run_sg($out, $notes, $fix, $now, 0);
	is($rc1, 0, "seed fetch succeeds (output: $err1)");
	unlink "$out/sg-cache/fetched" or die $!;
	{
		local $ENV{FIXTURE_DIR} = $fix;
		local $ENV{FIXTURE_TIME} = $now;
		local $ENV{FIXTURE_RENDER} = 0; # allow fetch_url since no stamp triggers fetch
		my $rc = system($^X, "-I$FindBin::Bin/lib", $driver, $job, '--render', $out, $notes);
		is($rc, 0, '--render without fetched stamp falls back to fetching');
		ok(-e "$out/sg-cache/fetched", '--render fallback created fetched stamp');
	}

	# Missing notes file in --render mode: exits 0 without rewriting output.
	write_file("$out/singapore-policy-actionables.txt", "KEEP-MISSING-NOTES\n");
	my ($rc_missing, $err_missing) = run_sg($out, "$tmp/does-not-exist.tsv", $fix, $now, 1);
	is($rc_missing, 0, "--render with missing notes exits 0 (output: $err_missing)");
	is(read_file("$out/singapore-policy-actionables.txt"), "KEEP-MISSING-NOTES\n", '--render with missing notes leaves output untouched');

	# Notes file ctime <= .txt mtime: exits 0 without rewriting output.
	my $future_mtime = time + 3600;
	utime $future_mtime, $future_mtime, "$out/singapore-policy-actionables.txt" or die $!;
	my ($rc_skip, $err_skip) = run_sg($out, $notes, $fix, $now, 1);
	is($rc_skip, 0, "--render skips when output mtime >= notes ctime (output: $err_skip)");
	is(read_file("$out/singapore-policy-actionables.txt"), "KEEP-MISSING-NOTES\n", '--render skip leaves output untouched');
}

done_testing;
