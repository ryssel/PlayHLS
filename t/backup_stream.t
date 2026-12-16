use strict; use warnings; no warnings 'redefine';
# Offline tests for filling missing live segments from the backup stream.
#   perl -It/stubs t/backup_stream.t ./HLSPLAY.pm ./HLSPL.pm
sub Slim::Utils::Misc::userAgentString {"x"}
sub Slim::Formats::Playlists::registerParser {}
sub Slim::Player::ProtocolHandlers::registerHandler {}
use Slim::Utils::Versions; use IO::Handle; use Time::HiRes; use POSIX (); use Scalar::Util ();

# m3u8Utils / HLSmpeg2 stand-ins: playlists are plain text, "MPEG-TS" segments are already ADTS
sub Plugins::PlayHLS::m3u8Utils::test_unzip_m3u8 { $_[0] }
sub Plugins::PlayHLS::m3u8Utils::tidym3u8body { grep { $_ ne '' } map { s/^\s+|\s+$//gr } split /\n/, $_[0] }
our $PARSED = 0;
sub Plugins::PlayHLS::HLSmpeg2::ParseMPEG2chunk { my $d = shift; $PARSED++; return \$d }

require $ARGV[0];
require $ARGV[1];
package main;
my $C = 'Plugins::PlayHLS::HLSPLAY';

my ($ok, $fail) = (0, 0);
sub t { my ($n, $c) = @_; if ($c) { $ok++; print "ok   $n\n" } else { $fail++; print "FAIL $n\n" } }
sub near { abs($_[0] - $_[1]) < ($_[2] // 1e-6) }

# --- HTTP stub: routes URL -> [status, body]; unknown URLs give 404
our %ROUTE; our @GETS;
*Plugins::PlayHLS::HLSPLAY::http_request = sub {
	my $cb = pop; my %a = @_; push @GETS, $a{GET};
	my $r = $ROUTE{$a{GET}};
	$r = shift @$r if ref $r eq 'ARRAY' && ref $r->[0] eq 'ARRAY';   # list of responses
	my ($st, $body) = $r ? @$r : (404, '');
	$cb->($body, { Status => $st, Reason => "r$st", URL => $a{GET} });
	return 1;
};

# --- ADTS frame: AAC LC, 48 kHz, stereo, payload = label
sub adts { my $p = shift; my $len = 7 + length $p;
	return pack('C7', 0xFF, 0xF1, (1 << 6) | (3 << 2) | 0, (2 << 6) | ($len >> 11), ($len >> 3) & 0xFF, (($len & 7) << 5) | 0x1F, 0xFC) . $p }
sub labels { my $d = shift; my @l; my $i = $C->can('_adtsFrames')->(\$d) or return; push @l, substr($d, $_->[0] + 7, $_->[1] - 7) for @{$i->{frames}}; @l }
my $FD = 1024 / 48000; my $SEG = 320 * $FD;   # 6.826666.. s
sub segdata { my $name = shift; join '', map { adts("$name:$_") } 0 .. 319 }

sub iso { my $t = shift; POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $t) }
sub playlist { my ($seq, $pdt, $n, $prefix) = @_;
	join "\n", '#EXTM3U', '#EXT-X-VERSION:3', "#EXT-X-MEDIA-SEQUENCE:$seq", '#EXT-X-TARGETDURATION:7',
		"#EXT-X-PROGRAM-DATE-TIME:" . iso($pdt), (map { ("#EXTINF:6.82667, no desc", "$prefix-" . ($seq + $_) . ".ts") } 0 .. $n - 1), '' }

# ---------------------------------------------------------------- unit tests
{
	my ($t, $q) = $C->can('_parsePDT')->('2026-12-16T08:30:11Z');
	t('PDT whole seconds', $t == 1797409811 && $q == 1);
	($t, $q) = $C->can('_parsePDT')->('2026-12-16T09:30:11.250+01:00');
	t('PDT fraction + offset', near($t, 1797409811.25) && near($q, 0.001));
	t('PDT garbage', !defined(($C->can('_parsePDT')->('yesterday'))[0]));
}
{
	my @lines = split /\n/, "#EXT-X-MEDIA-SEQUENCE:9\n#EXT-X-PROGRAM-DATE-TIME:2026-12-16T08:30:11Z\n#EXTINF:6.82667, no desc\na.ts\n#EXTINF:6.82667,\nhttp://x/b.ts\n";
	my $pl = $C->can('_parseSegments')->(\@lines, 'http://h/p/pl.m3u8');
	my $s = $pl->{segments};
	t('segments: chunknum = seq + 1', $s->[0]{chunknum} == 10 && $s->[1]{chunknum} == 11 && $pl->{next_chunknum} == 12);
	t('segments: relative url', $s->[0]{url} eq 'http://h/p/a.ts' && $s->[1]{url} eq 'http://x/b.ts');
	t('segments: pdt per segment', $s->[0]{pdt} == 1797409811 && near($s->[1]{pdt}, 1797409811 + 6.82667));
}
{   # timeline narrows with whole-second PDTs of different rounding, then jumps reset it
	my $tl = {}; my $T0 = 1797409800.37;   # true start of chunk 1
	for my $k (0 .. 40) {
		my @segs = map { my $n = $k + $_; { chunknum => $n + 1, pdt => undef, pdtq => 1, len => $SEG, lenq => 5e-6 } } 0 .. 9;
		my $first = $T0 + $k * $SEG; my $pdt = int($first);   # truncated PDT of first segment
		$segs[$_]{pdt} = $pdt + $_ * $SEG for 0 .. 9;
		@{$segs[0]}{'tag', 'tagq'} = ($pdt, 1);
		$C->can('_tlObserve')->($tl, \@segs);
	}
	my $err = $C->can('_tlError')->($tl); my $est = $C->can('_tlTime')->($tl, 45);
	t(sprintf('timeline narrows (+/- %.3f)', $err), $err < 0.1);
	t('timeline contains truth (bias = half interval at most)', $est - $err - 1e-9 <= $T0 + 44 * $SEG + 0.5 && $T0 + 44 * $SEG <= $est + $err);
	my @segs = map { { chunknum => 50 + $_, pdt => 1797500000 + $_ * $SEG, pdtq => 1, lenq => 5e-6 } } 0 .. 3;
	@{$segs[0]}{'tag', 'tagq'} = (1797500000, 1);
	$C->can('_tlObserve')->($tl, \@segs);
	t('timeline: unknown reference restarts', $tl->{n} == 1 && near($C->can('_tlError')->($tl), 0.5, 1e-3));
}
for my $v ([6.82667, 5e-6], [6.827, 5e-4]) {   # rounded EXTINF vs 6.826666.. real: a long run must not drift out of its own interval and restart
	my ($extinf, $lenq) = @$v;
	my $tl = {}; my $T0 = 1797409800.37; my $resets = 0; my $n = 0; my $bad = 0;
	for my $k (0 .. 600) {   # ~68 min at one observation per segment
		my $first = $T0 + $k * $SEG; my $pdt = int($first);
		my @segs = map { { chunknum => $k + $_ + 1, pdt => $pdt + $_ * $extinf, pdtq => 1, lenq => $lenq } } 0 .. 299;
		@{$segs[0]}{'tag', 'tagq'} = ($pdt, 1);
		$C->can('_tlObserve')->($tl, \@segs);
		$resets++ if $tl->{n} <= $n; $n = $tl->{n};
		my $truth = $T0 + ($k + 299) * $SEG; my $est = $C->can('_tlTime')->($tl, $k + 300); my $err = $C->can('_tlError')->($tl);
		my $bias = 299 * abs($extinf - $SEG);   # the PDT is for the first segment, the reference is 299 rounded EXTINFs later
		$bad++ if $k > 60 && ($truth < $est - $err - $bias - 0.002 || $truth > $est + $err || $err > 0.06);
	}
	t("timeline with EXTINF $extinf: no restart in 600 observations ($resets)", $resets == 0);
	t(sprintf("timeline with EXTINF $extinf: stays narrow and right (+/- %.3f, %d misses)", $C->can('_tlError')->($tl), $bad), $bad == 0);
}
for my $v ([6.4, 'floor'], [4.0, 'floor'], [6.4, 'round']) {   # a rounded PDT tag on every segment (e.g. 6.4 s or 4 s segments)
	my ($len, $how) = @$v;
	my $tl = {}; my $T0 = 1797409800.37; my ($resets, $n, $bad) = (0, 0, 0);
	for my $k (0 .. 200) {
		my $txt = "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:" . (1000 + $k) . "\n";
		for my $i (0 .. 5) {
			my $t = $T0 + ($k + $i) * $len; my $r = $how eq 'floor' ? int($t) : int($t + 0.5);
			$txt .= "#EXT-X-PROGRAM-DATE-TIME:" . POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $r) . "\n#EXTINF:" . sprintf('%.3f', $len) . ",\ns" . ($k + $i) . ".ts\n";
		}
		my @lines = split /\n/, $txt; shift @lines;
		my $pl = $C->can('_parseSegments')->(\@lines, 'http://h/pl.m3u8');
		$C->can('_tlObserve')->($tl, $pl->{segments});
		$resets++ if $tl->{n} <= $n; $n = $tl->{n};
		my $num = 1000 + $k + 3; my $truth = $T0 + ($k + 2) * $len;   # chunknum = seq + 1 + index
		my $est = $C->can('_tlTime')->($tl, $num); my $err = $C->can('_tlError')->($tl);
		my $bias = $how eq 'round' ? 0.5 : 0;   # [tag, tag+1) assumed; rounded tags shift the estimate by 0.5 s (same on both streams)
		$bad++ if $k > 5 && abs($est - $bias - $truth) > $err + 1e-6;   # truth inside the stated uncertainty
		$bad++ if $k > 5 && $len == 6.4 && $err > 0.11;                 # varied rounding narrows it (6.4 s repeats every 5: limit +/- 0.1)
	}
	my $spacing = do { my @l = split /\n/, "#EXT-X-MEDIA-SEQUENCE:1\n#EXT-X-PROGRAM-DATE-TIME:2026-12-16T08:30:00Z\n#EXTINF:6.400,\na\n#EXT-X-PROGRAM-DATE-TIME:2026-12-16T08:30:06Z\n#EXTINF:6.400,\nb\n";
		my $s = $C->can('_parseSegments')->(\@l, 'http://h/')->{segments}; $s->[1]{pdt} - $s->[0]{pdt} };
	t("PDT on every $len s segment ($how): no restarts ($resets), truth within +/- err, narrow ($bad bad)", $resets == 0 && $bad == 0);
	t("PDT on every segment: starts stay evenly spaced (6.4, not 6)", near($spacing, 6.4)) if $len == 6.4 && $how eq 'floor';
}
{
	my @l = split /\n/, "#EXT-X-MEDIA-SEQUENCE:1\n#EXT-X-PROGRAM-DATE-TIME:2026-12-16T08:30:00Z\n#EXTINF:6,\na\n#EXT-X-PROGRAM-DATE-TIME:2026-12-16T09:00:00Z\n#EXTINF:6,\nb\n";
	my $s = $C->can('_parseSegments')->(\@l, 'http://h/')->{segments};
	t('PDT jump (discontinuity) restarts the running time', near($s->[1]{pdt} - $s->[0]{pdt}, 1800));
}
{
	my $d = adts('a') . adts('bb'); my $i = $C->can('_adtsFrames')->(\$d);
	t('adts frames', $i && @{$i->{frames}} == 2 && $i->{rate} == 48000 && $i->{key} eq '1/3/2');
	my $bad = $d . "\x00"; t('adts trailing junk rejected', !$C->can('_adtsFrames')->(\$bad));
	my $ts = "\x47" . ("\x00" x 187); t('mpeg-ts rejected', !$C->can('_adtsFrames')->(\$ts));
}

# ---------------------------------------------------------------- stream tests
my $T = 1797409800;   # 08:30:00Z
my $N = 'https://cdn/live/s/pl.m3u8'; my $B = 'https://cdn/live/s-b/pl.m3u8';
package Song { sub owner { $_[0] } sub master { $_[0] } sub currentPlaylistUpdateTime {} sub duration {} }
package main;

sub stream {
	my %o = @_;
	%ROUTE = (); @GETS = ();
	# normal: seq 100, chunks 101..105 at T + i*SEG; backup: seq 50, starts 2 s earlier (whole-second PDT)
	$ROUTE{"https://cdn/live/s/n-" . (100 + $_) . ".ts"} = [200, segdata("N" . (101 + $_))] for 0 .. 4;
	$ROUTE{"https://cdn/live/s/n-102.ts"} = [404, ''];
	$ROUTE{"https://cdn/live/s/n-" . (100 + $_) . ".ts"} = [404, ''] for $o{normal_404} ? (0 .. 4) : ();
	my $bn = $o{backup_segments} // 6;
	$ROUTE{$B} = [200, playlist(50, $T - 2, $bn, 'b')] unless $o{no_backup_pl};
	$ROUTE{"https://cdn/live/s-b/b-" . (50 + $_) . ".ts"} = [200, segdata("B" . (51 + $_))] for 0 .. 5;
	$C->setBackupUrl("hlsplays://cdn/live/s/pl.m3u8|", $o{no_backup} ? undef : "hlsplays://cdn/live/s-b/pl.m3u8|");

	my $s = IO::Handle->new; bless $s, $C;
	${*$s}{_chunks} = []; ${*$s}{_played} = 0; ${*$s}{_pl_noupdate} = 0; ${*$s}{_media_sequence_no} = 0;
	${*$s}{song} = bless {}, 'Song'; ${*$s}{_tl} = {}; ${*$s}{_hls_transport} = $o{transport} // 'MPEG2TS-ADTS';
	if (my $bu = $C->backupUrlFor($N)) {
		${*$s}{_bk} = { url => $bu, tl => {}, segs => [], cache => {}, cacheq => [], waiters => [], next_poll => 9e9 };
	}
	Plugins::PlayHLS::HLSPLAY::_parsePL(playlist(100, $T, 5, 'n'), {}, $s, $N, 0);
	# a chunk being played ahead of them (audio buffered ahead of 103), unless the test wants 103 at the head
	unshift @{${*$s}{_chunks}}, { chunknum => 102, len => 6.82667, adts => 1, chunkref => \segdata('N102') } unless $o{at_head};
	return $s;
}
sub chunk { my ($s, $n) = @_; (grep { $_->{chunknum} == $n } @{${*$s}{_chunks}})[0] }
sub fail3 { my ($s, $c) = @_; for (2 .. 3) { delete $c->{retry_at}; $s->_fetchChunk($c) } }   # _parsePL made try 1

{   # 1 normal case: missing chunk 103 rebuilt from backup 53 (from 2.0 s) + 54
	my $s = stream(); my $c = chunk($s, 103);
	t('S1 live start keeps last 3 chunks', join(',', map { $_->{chunknum} } @{${*$s}{_chunks}}) eq '102,103,104,105');   # 102 = playing
	t('S1 first try failed', $c->{failcount} == 1 && $c->{retry_at});
	fail3($s, $c);
	my @l = labels(${$c->{chunkref} // \''});
	t('S1 chunk filled from backup', @l == 320);
	t('S1 starts at nearest frame to 2.0 s into backup segment 53', $l[0] eq 'B53:94' && $l[225] eq 'B53:319' && $l[226] eq 'B54:0' && $l[-1] eq 'B54:93');
	t('S1 not closed, chunk kept, flagged ADTS', !${*$s}{_close} && @{${*$s}{_chunks}} == 4 && $c->{adts} && !$c->{fetching});
	t('S1 normal segment not retried', (grep { $_ eq 'https://cdn/live/s/n-102.ts' } @GETS) == 3);

	# sysread passes it through without MPEG-TS parsing
	shift @{${*$s}{_chunks}};   # 102 played
	${*$s}{_pl_refetch} = undef; $PARSED = 0; my $buf = ''; my $n = $s->sysread($buf, 1 << 20);
	t('S1 sysread returns backup audio unparsed', $n && $PARSED == 0 && $buf eq ${$c->{chunkref}});
}
{   # 2 neighbouring missing chunk reuses cached backup segment
	my $s = stream(); fail3($s, chunk($s, 103));
	$ROUTE{"https://cdn/live/s/n-103.ts"} = [404, '']; my $c = chunk($s, 104); @GETS = ();
	delete @$c{qw(chunkref failcount)};   # fetched fine at start; now pretend it fails
	$s->_fetchChunk($c); fail3($s, $c);
	my @l = labels(${$c->{chunkref} // \''});
	t('S2 second chunk continues seamlessly', @l == 320 && $l[0] eq 'B54:94');
	t('S2 backup segment 54 from cache', !grep { /b-53\.ts/ } @GETS);
}
{   # 3 no backup in master -> skip as before
	my $s = stream(no_backup => 1); fail3($s, chunk($s, 103));
	t('S3 no backup: skipped', !chunk($s, 103) && ${*$s}{_played} == 103 && !${*$s}{_close});
}
{   # 4 backup playlist unavailable -> retries until the deadline, then skip
	my $s = stream(no_backup_pl => 1); my $c = chunk($s, 103); fail3($s, $c);
	t('S4 backup PL 404: waits for retry', chunk($s, 103) && $c->{retry_at} && !$c->{fetching});
	t('S4 deadline = audio ahead (102 playing: 6.83 - 2 s)', near($c->{bk_deadline} - Time::HiRes::time(), 6.82667 - 2, 0.5));
	$c->{bk_deadline} = time + 1; delete $c->{retry_at}; $s->_backupAttempt($c);   # no time for another retry
	t('S4 skipped when no time is left', !chunk($s, 103) && !${*$s}{_close});
}
{   # 4a missing chunk with no audio ahead of it: skipped at once, the backup is not even asked
	my $s = stream(at_head => 1); my $c = chunk($s, 103); @GETS = ();
	fail3($s, $c);
	t('S4a nothing buffered ahead: skipped at once like 2.12.1', !chunk($s, 103) && !grep { /cdn\/live\/s-b/ } @GETS);
}
{   # 4b deadline follows the audio buffered ahead; the head chunk never waits past it
	my $s = stream(no_backup_pl => 1); my $c = chunk($s, 105);
	delete @$c{qw(chunkref failcount)}; $ROUTE{"https://cdn/live/s/n-104.ts"} = [404, ''];
	chunk($s, 103)->{chunkref} = \'x'; delete chunk($s, 103)->{retry_at};   # 103 and 104 are here
	$s->_fetchChunk($c); fail3($s, $c);
	t('S4b three chunks ahead (20.48 s) -> waits 18.48 s', near($c->{bk_deadline} - Time::HiRes::time(), 3 * 6.82667 - 2, 0.5) && chunk($s, 105));
	shift @{${*$s}{_chunks}} for 1 .. 3;   # 102, 103 and 104 played
	$c->{bk_deadline} = time - 0.1; ${*$s}{_pl_refetch} = undef; ${*$s}{_bk}{next_poll} = 9e9;
	my $buf; $s->sysread($buf, 10);
	t('S4b head chunk past its deadline: skipped by sysread', !chunk($s, 105) && ${*$s}{_played} == 105);
	# a late answer for a skipped chunk does nothing
	$ROUTE{$B} = [200, playlist(50, $T - 2, 6, 'b')]; delete ${*$s}{_bk}{fetched}; $s->_backupAttempt($c);
	t('S4b late backup answer after skip: ignored', !$c->{chunkref} && !chunk($s, 105));
}
{   # 4d deadline counts only audio still to come: rest of the playing chunk + chunks already fetched
	my $s = stream(at_head => 1);
	my ($a, $b, $c) = map { chunk($s, $_) } 103, 104, 105;
	$a->{chunkref} = \('x' x 1000); $a->{nextpos} = 900;   # 90% of 103 already sent to the player
	delete $b->{chunkref}; $b->{fetching} = 1;            # 104 still on its way
	delete @$c{qw(chunkref failcount)}; $ROUTE{"https://cdn/live/s/n-104.ts"} = [404, ''];
	$s->_fetchChunk($c); fail3($s, $c);
	t('S4d only 0.68 s really ahead (played part and missing 104 not counted): skipped at once', !chunk($s, 105));
	my $s2 = stream(at_head => 1); my ($a2, $c2) = map { chunk($s2, $_) } 103, 105;
	$a2->{chunkref} = \('x' x 1000); $a2->{nextpos} = 900;
	delete @$c2{qw(chunkref failcount)}; $ROUTE{"https://cdn/live/s/n-104.ts"} = [404, ''];
	$s2->_fetchChunk($c2); fail3($s2, $c2);
	t('S4d with 104 fetched: 0.68 s of 103 + 6.83 s of 104 - 2 s', near($c2->{bk_deadline} - Time::HiRes::time(), 0.1 * 6.82667 + 6.82667 - 2, 0.5));
}
{   # 4e closing while the backup playlist request is in flight frees everything (no reference cycle)
	my $s = stream(); my $c = chunk($s, 103); my @pending;
	local *Plugins::PlayHLS::HLSPLAY::http_request = sub { my $cb = pop; my %a = @_;
		if ($a{GET} eq $B) { push @pending, $cb; return bless [], 'Guard' }   # never answers
		$cb->('', { Status => 404, Reason => 'r', URL => $a{GET} }); 1 };
	fail3($s, $c);
	t('S4e backup request in flight, waiter queued', @{${*$s}{_bk}{waiters}} == 1);
	$s->close;
	t('S4e close drops backup state', !${*$s}{_bk});
	my $weak = $s; Scalar::Util::weaken($weak); undef $s; @pending = ();
	t('S4e stream object freed after close', !defined $weak);
}
{   # 4f two missing in a row: one being filled from the backup counts as audio ahead; a skip tightens later deadlines
	my $s = stream(); my ($a, $b, $c) = map { chunk($s, $_) } 103, 104, 105;
	my @pending;
	local *Plugins::PlayHLS::HLSPLAY::http_request = do { my $real = \&Plugins::PlayHLS::HLSPLAY::http_request; sub {
		my %a = @_[0 .. $#_ - 1]; if ($a{GET} eq $B) { push @pending, $_[-1]; return 1 } $real->(@_) } };
	fail3($s, $a);                                       # 103 waits for the backup playlist
	delete @$c{qw(chunkref failcount)}; $ROUTE{"https://cdn/live/s/n-104.ts"} = [404, ''];
	$s->_fetchChunk($c); fail3($s, $c);                  # 105 fails too; 104 is here
	t('S4f later missing chunk counts the earlier backup chunk (102 + 103 + 104 - 2 s)', near($c->{bk_deadline} - Time::HiRes::time(), 3 * 6.82667 - 2, 0.5));
	$s->_backupFailed($a, 'test');                       # 103 given up
	t('S4f after skipping 103 the deadline of 105 is tightened (102 + 104 - 2 s)', !chunk($s, 103) && near($c->{bk_deadline} - Time::HiRes::time(), 2 * 6.82667 - 2, 0.5));
}
{   # 4g deadline passes while the last backup playlist fetch is under way: found segments are still used
	my $s = stream(); my $c = chunk($s, 103);
	local *Plugins::PlayHLS::HLSPLAY::http_request = do { my $real = \&Plugins::PlayHLS::HLSPLAY::http_request; sub {
		my %a = @_[0 .. $#_ - 1]; $c->{bk_deadline} = Time::HiRes::time() - 0.1 if $a{GET} eq $B; $real->(@_) } };
	fail3($s, $c);
	t('S4g segments found after the deadline: chunk still filled', $c->{chunkref} && labels(${$c->{chunkref}}) == 320);
	my $s2 = stream(); my $c2 = chunk($s2, 103); fail3($s2, $c2); delete $c2->{chunkref}; delete $c2->{adts};
	$c2->{bk_deadline} = Time::HiRes::time() - 0.1; @GETS = (); $s2->_backupAttempt($c2);
	t('S4g attempt that starts after the deadline: skipped without fetching', !chunk($s2, 103) && !@GETS);
}
{   # 4h audio format of the stream unknown (nothing fetched yet) -> no splice
	my $s = stream(normal_404 => 1); ${*$s}{_chunks}[0]{chunkref} = \'not audio';   # nothing to learn the format from
	fail3($s, chunk($s, 103));
	t('S4h stream format unknown: skipped', !chunk($s, 103));
}
{   # 4i backup mapping survives a restart through prefs, and is not rewritten on every play
	my $p = 'https://x/live/a/pl.m3u8'; my $w0 = $Slim::Utils::Prefs::WRITES;
	$C->setBackupUrl("hlsplays://x/live/a/pl.m3u8|", "hlsplays://x/live/a-b/pl.m3u8|");
	$C->setBackupUrl("hlsplays://x/live/a/pl.m3u8|", "hlsplays://x/live/a-b/pl.m3u8|");
	t('S4i saved once in prefs', $Slim::Utils::Prefs::WRITES == $w0 + 1 && $Slim::Utils::Prefs::STORE{'plugin.playhls'}{backup_urls}{$p}[0] eq 'https://x/live/a-b/pl.m3u8');
	$Slim::Utils::Prefs::STORE{'plugin.playhls'}{backup_urls}{'https://y/z.m3u8'} = ['https://y/z-b.m3u8', time];   # saved before a restart
	t('S4i backup known from prefs only (after restart)', ($C->backupUrlFor('hlsplays://y/z.m3u8|') // '') eq 'https://y/z-b.m3u8');
	$C->setBackupUrl("hlsplays://x/live/a/pl.m3u8|", undef);
	t('S4i removed when the master has no backup any more', !exists $Slim::Utils::Prefs::STORE{'plugin.playhls'}{backup_urls}{$p});
}
{   # 4j request timeouts never longer than the chunk can wait; background poll uses the normal 5 s
	my $s = stream(); my $c = chunk($s, 103); my %to;
	local *Plugins::PlayHLS::HLSPLAY::http_request = do { my $real = \&Plugins::PlayHLS::HLSPLAY::http_request; sub {
		my %a = @_[0 .. $#_ - 1]; $to{$a{GET}} = $a{timeout}; $real->(@_) } };
	fail3($s, $c);   # deadline 6.83 - 2 = 4.83 s
	t('S4j backup playlist timeout capped by the deadline (~4.8 s)', $to{$B} && $to{$B} < 5 && $to{$B} > 4.5);
	%to = (); ${*$s}{_bk}{next_poll} = 0; delete ${*$s}{_bk}{fetched}; ${*$s}{_pl_refetch} = undef;
	shift @{${*$s}{_chunks}} for 1 .. 2; my $buf; $s->sysread($buf, 10);
	t('S4j background poll timeout 5 s', ($to{$B} // 0) == 5);
}
{   # 4c timeline poll interval follows the backup playlist length
	my $s = stream(backup_segments => 3); ${*$s}{_bk}{next_poll} = 0; ${*$s}{_pl_refetch} = undef;
	my $buf; $s->sysread($buf, 10);
	t('S4c short backup playlist (3 x 6.8 s) -> polled every ~10 s', near(${*$s}{_bk}{poll_interval}, 3 * 6.82667 / 2, 0.01));
	my $s2 = stream(); ${*$s2}{_bk}{next_poll} = 0; ${*$s2}{_pl_refetch} = undef; $s2->sysread($buf, 10);
	$ROUTE{$B} = [200, playlist(50, $T - 2, 300, 'b')]; delete ${*$s2}{_bk}{fetched}; $s2->_withBackupPL(0, undef, sub {});
	t('S4c long backup playlist -> every 60 s', ${*$s2}{_bk}{poll_interval} == 60);
}
{   # 5 backup behind: end not covered yet, appears on a later attempt
	my $s = stream(backup_segments => 3); my $c = chunk($s, 103); fail3($s, $c);   # backup has 51..53 only
	t('S5 backup behind: waits', $c->{retry_at} && !$c->{chunkref});
	$ROUTE{$B} = [200, playlist(50, $T - 2, 5, 'b')]; delete ${*$s}{_bk}{fetched}; delete $c->{retry_at};
	$s->_backupAttempt($c);
	my @l = labels(${$c->{chunkref} // \''});
	t('S5 filled once covered', @l == 320 && $l[-1] eq 'B54:93');
}
{   # 6 backup segments 404 -> skip
	my $s = stream(); $ROUTE{"https://cdn/live/s-b/b-$_.ts"} = [404, ''] for 52, 53;
	fail3($s, chunk($s, 103));
	t('S6 backup segments fail: skipped', !chunk($s, 103) && ${*$s}{_played} == 103);
}
{   # 7 backup audio format differs -> skip
	my $s = stream(); ${*$s}{_adts_key} = '1/4/2';   # 44.1 kHz
	fail3($s, chunk($s, 103));
	t('S7 format mismatch: skipped', !chunk($s, 103));
}
{   # 8 not ADTS-in-TS -> skip as before, backup not touched
	my $s = stream(transport => 'Packed-AAC'); fail3($s, chunk($s, 103));
	t('S8 packed audio: skipped without backup', !chunk($s, 103) && !grep { $_ eq $B } @GETS);
}
{   # 9 closed while waiting: nothing happens
	my $s = stream(); my $c = chunk($s, 103);
	my $real = \&Plugins::PlayHLS::HLSPLAY::http_request;
	local *Plugins::PlayHLS::HLSPLAY::http_request = sub { my %a = @_[0 .. $#_ - 1]; ${*$s}{_close} = 1 if $a{GET} eq $B; $real->(@_) };
	fail3($s, $c);
	t('S9 closed: no crash, not filled', !$c->{chunkref});
}
{   # 10 background poll of the backup playlist from sysread
	my $s = stream(); ${*$s}{_bk}{next_poll} = 0; ${*$s}{_pl_refetch} = undef; @GETS = ();
	my $buf; $s->sysread($buf, 10);
	t('S10 sysread polls backup playlist', (grep { $_ eq $B } @GETS) == 1 && ${*$s}{_bk}{tl}{n} == 1 && ${*$s}{_bk}{next_poll} > time);
}

# ---------------------------------------------------------------- master playlist
{
	my $master = join "\n", '#EXTM3U',
		'#EXT-X-STREAM-INF:BANDWIDTH=106058,CODECS="mp4a.40.2"', '2118698/p/playlist-96000.m3u8',
		'#EXT-X-STREAM-INF:BANDWIDTH=324857,CODECS="mp4a.40.2"', '2118698/p/playlist-320000.m3u8',
		'#EXT-X-STREAM-INF:BANDWIDTH=324857,CODECS="mp4a.40.2"', '2118698-b/p/playlist-320000.m3u8',
		'#EXT-X-STREAM-INF:BANDWIDTH=106058,CODECS="mp4a.40.2"', '2118698-b/p/playlist-96000.m3u8', '';
	my @items = Plugins::PlayHLS::HLSPL->read($master, undef, 'https://h/hls/live/master.m3u8');
	t('master: plays normal 320k', $items[0]{url} eq 'hlsplays://h/hls/live/2118698/p/playlist-320000.m3u8|');
	t('master: backup remembered', ($C->backupUrlFor($items[0]{url}) // '') eq 'https://h/hls/live/2118698-b/p/playlist-320000.m3u8');
	$master =~ s/(BANDWIDTH=324857,CODECS=")mp4a.40.2("\n2118698-b)/${1}mp4a.40.5$2/;
	@items = Plugins::PlayHLS::HLSPL->read($master, undef, 'https://h/hls/live/master.m3u8');
	t('master: different codec is not a backup', !defined $C->backupUrlFor($items[0]{url}));
	my $m2 = join "\n", '#EXTM3U', '#EXT-X-STREAM-INF:BANDWIDTH=96000', 'a/pl.m3u8', '#EXT-X-STREAM-INF:BANDWIDTH=96000', 'b/pl.m3u8', '';
	@items = Plugins::PlayHLS::HLSPL->read($m2, undef, 'https://n/m.m3u8');
	t('master without CODECS: no backup', !defined $C->backupUrlFor($items[0]{url}));
	my $m3 = join "\n", '#EXTM3U', '#EXT-X-STREAM-INF:BANDWIDTH=96000,CODECS="mp4a.40.2",AUDIO="en"', 'a/pl.m3u8',
		'#EXT-X-STREAM-INF:BANDWIDTH=96000,CODECS="mp4a.40.2",AUDIO="da"', 'b/pl.m3u8', '';
	@items = Plugins::PlayHLS::HLSPL->read($m3, undef, 'https://n2/m.m3u8');
	t('master: other attribute differs (AUDIO group): no backup', !defined $C->backupUrlFor($items[0]{url}));
}

print "$ok passed, $fail failed\n"; exit($fail ? 1 : 0);
