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

our @LOG; sub L::warn { push @main::LOG, "W $_[1]"; 0 } sub L::error { push @main::LOG, "E $_[1]"; 0 }
my ($ok, $fail) = (0, 0);
sub t { my ($n, $c) = @_; if ($c) { $ok++; print "ok   $n\n" } else { $fail++; print "FAIL $n\n" } }
sub near { abs($_[0] - $_[1]) < ($_[2] // 1e-6) }

# --- HTTP stub: routes URL -> [status, body]; unknown URLs give 404
our %ROUTE; our @GETS; our @TIMEOUTS;
*Plugins::PlayHLS::HLSPLAY::http_request = sub {
	my $cb = pop; my %a = @_; push @GETS, $a{GET}; push @TIMEOUTS, $a{timeout};
	my $r = $ROUTE{$a{GET}};
	$r = shift @$r if ref $r eq 'ARRAY' && ref $r->[0] eq 'ARRAY';   # list of responses
	$r = $r->() if ref $r eq 'CODE';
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
	$ROUTE{"https://cdn/live/s/n-" . (100 + $_) . ".ts"} = [200, segdata("N" . (101 + $_))] for 0 .. 39;
	$ROUTE{"https://cdn/live/s/n-102.ts"} = [$o{status103} // 404, ''] unless $o{ok103};
	$ROUTE{"https://cdn/live/s/n-" . (100 + $_) . ".ts"} = [404, ''] for $o{normal_404} ? (0 .. 4) : ();
	my $bn = $o{backup_segments} // 6;
	$ROUTE{$B} = [200, playlist(50, $T - 2, $bn, 'b')] unless $o{no_backup_pl};
	$ROUTE{"https://cdn/live/s-b/b-" . (50 + $_) . ".ts"} = [200, segdata("B" . (51 + $_))] for 0 .. 39;
	$C->setBackupUrl("hlsplays://cdn/live/s/pl.m3u8|", $o{no_backup} ? undef : "hlsplays://cdn/live/s-b/pl.m3u8|");

	my $s = IO::Handle->new; bless $s, $C;
	${*$s}{_chunks} = []; ${*$s}{_played} = 0; ${*$s}{_pl_noupdate} = 0; ${*$s}{_media_sequence_no} = 0;
	${*$s}{song} = bless {}, 'Song'; ${*$s}{_tl} = {}; ${*$s}{_hls_transport} = $o{transport} // 'MPEG2TS-ADTS'; @LOG = ();
	if (my $bu = $C->backupUrlFor($N)) {
		${*$s}{_bk} = { url => $bu, tl => {}, segs => [], cache => {}, cacheq => [], waiters => [], next_poll => 9e9 };
	}
	Plugins::PlayHLS::HLSPLAY::_parsePL($o{first} // playlist(100, $T, 5, 'n'), {}, $s, $N, 0);
	# a chunk being played ahead of them (audio buffered ahead of 103), unless the test wants 103 at the head
	unshift @{${*$s}{_chunks}}, { chunknum => 102, len => 6.82667, adts => 1, chunkref => \segdata('N102') } unless $o{at_head};
	if ($o{low}) {   # little audio left: 102..104 played, only 105 (fetched) ahead
		${*$s}{_chunks} = [ grep { $_->{chunknum} >= 105 } @{${*$s}{_chunks}} ]; ${*$s}{_played} = 104;
	}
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
{   # 4a missing chunk with no audio ahead of it: the backup is still tried, with a short deadline (2.14.0)
	my $s = stream(at_head => 1); my $c = chunk($s, 103); my %to;
	local *Plugins::PlayHLS::HLSPLAY::http_request = do { my $real = \&Plugins::PlayHLS::HLSPLAY::http_request; sub {
		my %a = @_[0 .. $#_ - 1]; $to{$a{GET}} = $a{timeout}; $real->(@_) } };
	${*$s}{_adts_key} = '1/3/2';   # format known from earlier chunks
	fail3($s, $c);
	t('S4a nothing buffered ahead: waits BACKUP_EMPTY_WAIT (3 s) for the backup', near($c->{bk_deadline} - Time::HiRes::time(), 3, 0.5));
	t('S4a nothing buffered ahead: filled from the backup instead of skipped', chunk($s, 103) && labels(${$c->{chunkref} // \''}) == 320);
	t('S4a backup requests capped by the short deadline', $to{$B} && $to{$B} <= 3);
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
	t('S4d only 0.68 s really ahead (played part and missing 104 not counted): short deadline (3 s)', near($c->{bk_deadline} - Time::HiRes::time(), 3, 0.5));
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

# ---------------------------------------------------------------- playlist failover (2.14.0)
# The normal media playlist fails; the backup stream carries playback with chunks made from its segments.
sub plfail { my $s = shift; $s->_fetchPL($N); ${*$s}{_pl_refetch} = undef }        # one failed (or good) playlist fetch
sub backup_grows { my ($s, $n) = @_; $ROUTE{$B} = [200, playlist(50, $T - 2, $n, 'b')]; delete ${*$s}{_bk}{fetched} }
our @PLAYED;
sub drain { my ($s, $keep) = @_; my $out = '';   # play everything there is, except the last $keep chunks
	for (1 .. 500) { my $ch = ${*$s}{_chunks}; last if @$ch <= ($keep // 0) || ${*$s}{_close};
		my $head = $ch->[0]; my $buf = ''; my $n = $s->sysread($buf, 1 << 20);
		$out .= $buf if $n; push @PLAYED, $head->{chunknum} if !grep { $_ == $head } @$ch; ${*$s}{_pl_refetch} = undef }
	return $out }
sub played_to { my ($s, $n) = @_; ${*$s}{_chunks} = [ grep { $_->{chunknum} > $n } @{${*$s}{_chunks}} ]; ${*$s}{_played} = $n }
# first playlist failure, and the grace period passed (a single failed fetch makes nothing at once)
sub fostart { my $s = shift; plfail($s); if (my $fo = ${*$s}{_fo}) { $fo->{since} -= 5; $s->_extendFromBackup } }
sub synth { my $s = shift; join ',', map { $_->{chunknum} } grep { $_->{synthetic} } @{${*$s}{_chunks}} }

{   # F1 first playlist failure: chunks after the playlist are made from the backup as far as it covers
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8);
	$ROUTE{$N} = [404, '']; fostart($s);
	t('F1 failover started, warn logged once', ${*$s}{_fo} && (grep { /continuing from the backup stream/ } @LOG) == 1);
	t('F1 chunks 106, 107 made (backup covers to T+52.6, 108 would end at T+54.6)', synth($s) eq '106,107');
	t('F1 not closed, retry scheduled', !${*$s}{_close} && ${*$s}{_pl_failcount} == 1);
	@PLAYED = (); my $out = drain($s); my @l = labels($out);
	t('F1 played 105..107 without skips', "@PLAYED" eq '105 106 107' && !grep { /^E/ } @LOG);
	my $i = 0; $i++ while $i < @l && $l[$i] ne 'N105:319';
	t('F1 backup audio follows N105 at the right place (B56:94 = 2.0 s into B56)', $l[$i + 1] eq 'B56:94' && $l[-1] eq 'B58:93');
	my $gaps = 0; for my $k ($i + 2 .. $#l) { my ($pa, $pf) = $l[$k - 1] =~ /B(\d+):(\d+)/; my ($ca, $cf) = $l[$k] =~ /B(\d+):(\d+)/;
		$gaps++ unless ($ca == $pa && $cf == $pf + 1) || ($ca == $pa + 1 && $cf == 0 && $pf == 319) }
	t('F1 chunks made from the backup join without gap or overlap', $gaps == 0 && @l - $i - 1 == 640);
	t('F1 only the first backup segment logged at warn', (grep { /Using backup stream/ } @LOG) == 1);
}
{   # F2 80 s outage (12 failed fetches, more than PL_MAX_RETRIES): backup carries it, then a smooth switch back
	my $s = stream(ok103 => 1, backup_segments => 8); delete chunk($s, 103)->{$_} for qw(failcount retry_at); $s->_fetchChunk(chunk($s, 103));
	$ROUTE{$N} = [404, '']; @PLAYED = (); my $out = '';
	for my $k (0 .. 11) {   # every ~6.8 s: the backup gets a segment, the normal playlist fails again, the player plays on
		backup_grows($s, 8 + $k) if $k; plfail($s); $out .= drain($s, 2);
	}
	t('F2 still open after 12 failed playlist fetches', !${*$s}{_close} && ${*$s}{_pl_failcount} == 12);
	backup_grows($s, 20); plfail($s);   # one more chunk made, not fetched yet when the normal playlist returns
	my @left = map { $_->{chunknum} . ($_->{chunkref} ? '' : '(unfetched)') } @{${*$s}{_chunks}};
	# normal playlist is back: seq 110 -> chunks 111..120
	$ROUTE{$N} = [200, playlist(110, $T + 10 * $SEG, 10, 'n')]; plfail($s);
	my @after = @{${*$s}{_chunks}};
	t("F2 back: failover over, unfetched chunk of [@left] from the normal stream again, fetched ones kept",
		!${*$s}{_fo} && !grep { $_->{synthetic} && !$_->{chunkref} } @after);
	my ($backlog) = grep { /Normal playlist is back/ } @LOG;
	t("F2 back: logged ($backlog)", $backlog =~ /14 segment\(s\) were made from the backup stream, 1 taken from the normal/);
	t('F2 back: newer chunks appended', $after[-1]{chunknum} == 120 && !grep { $_->{url} && $_->{url} =~ /s-b/ } @after);
	$out .= drain($s); my @l = labels($out);
	my %seen; my @seq = grep { !$seen{$_}++ } map { /^(\w)(\d+)/ ? ($1 eq 'N' ? $2 : "b") : () } @l;
	t('F2 no segment skipped, all played in order', "@PLAYED" eq join(' ', 102 .. 120) && !grep { /^E/ } @LOG);
	my $sw = 0; $sw++ while $sw < $#l && $l[$sw + 1] !~ /^N11[0-9]/;
	my $first = $l[$sw + 1]; my ($fn) = $first =~ /^N(\d+)/;
	t("F2 switch back at the right place ($l[$sw] -> $first)", $first eq "N$fn:0" && $l[$sw] eq 'B' . ($fn - 50) . ':93');
}
{   # F3 normal and backup both down: closed after PL_MAX_RETRIES, as without a backup
	my $s = stream(ok103 => 1, no_backup_pl => 1); $ROUTE{$N} = [404, ''];
	plfail($s) for 1 .. 10;
	t('F3 open during the first 10 failures', !${*$s}{_close} && ${*$s}{_fo});
	plfail($s);
	t('F3 closed at the 11th, with reason', ${*$s}{_close} && (grep { /Closing stream.*backup stream failed too/ } @LOG) == 1);
}
{   # F4 backup playlist answers but stops advancing: closed once it has been still for 30 s
	my $s = stream(ok103 => 1, backup_segments => 8); $ROUTE{$N} = [404, ''];
	plfail($s) for 1 .. 12;
	t('F4 backup advancing: open after 12 failures', !${*$s}{_close});
	${*$s}{_bk}{advanced} = Time::HiRes::time() - 31; delete ${*$s}{_bk}{fetched};
	plfail($s);
	t('F4 backup still for > 30 s: closed', ${*$s}{_close});
}
{   # F5 backup segments cannot be used: after FAILOVER_MAX_FAILS chunks in a row it counts as failed
	my $s = stream(ok103 => 1, low => 1, backup_segments => 20); $ROUTE{$N} = [404, ''];
	$ROUTE{"https://cdn/live/s-b/b-" . (50 + $_) . ".ts"} = [404, ''] for 5 .. 39;
	plfail($s) for 1 .. 10; drain($s);
	t('F5 three chunks from the backup failed', ${*$s}{_fo}{fails} >= 3);
	plfail($s);
	t('F5 closed at the 11th failure', ${*$s}{_close});
}
{   # F6 no timing in the normal playlist: refused once, closes after 10 as before
	my $s = stream(ok103 => 1); delete ${*$s}{_pl_end}; $ROUTE{$N} = [404, ''];
	plfail($s) for 1 .. 11;
	t('F6 no timing: refused with one warn, closed after 10 like 2.13.0',
		${*$s}{_close} && !${*$s}{_fo} && (grep { /cannot take over: no usable timing/ } @LOG) == 1);
}
{   # F7 no backup known: unchanged, closes after PL_MAX_RETRIES
	my $s = stream(no_backup => 1); $ROUTE{$N} = [404, ''];
	plfail($s) for 1 .. 10; my $open = !${*$s}{_close}; plfail($s);
	t('F7 no backup: 10 retries then closed, no failover messages', $open && ${*$s}{_close} && !grep { /backup/ } @LOG);
}
{   # F8 normal playlist answers again but is behind: the backup keeps going until it catches up
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, ''];
	fostart($s); t('F8 made 106,107', synth($s) eq '106,107');
	$ROUTE{$N} = [200, playlist(101, $T + $SEG, 5, 'n')];   # still ends at 106
	backup_grows($s, 9); played_to($s, 106); plfail($s);
	t('F8 behind (newest 106 < 107): still on backup, extended to 108', ${*$s}{_fo} && synth($s) eq '107,108');
	$ROUTE{$N} = [200, playlist(104, $T + 4 * $SEG, 5, 'n')]; plfail($s);   # 105..109
	t('F8 caught up: unfetched 107, 108 taken from the normal stream, 109 appended',
		!${*$s}{_fo} && !synth($s) && join(',', map { $_->{chunknum} } @{${*$s}{_chunks}}) eq '107,108,109');
}
{   # F9 failover state is dropped on close; a late backup answer does nothing
	my $s = stream(ok103 => 1, backup_segments => 8); my @pending;
	local *Plugins::PlayHLS::HLSPLAY::http_request = do { my $real = \&Plugins::PlayHLS::HLSPLAY::http_request; sub {
		my %a = @_[0 .. $#_ - 1]; if ($a{GET} eq $B) { push @pending, $_[-1]; return bless [], 'Guard' } $real->(@_) } };
	$ROUTE{$N} = [404, '']; fostart($s);
	t('F9 extension waits for the backup playlist', ${*$s}{_fo} && !synth($s) && @pending == 1);
	$s->close; my $weak = $s; Scalar::Util::weaken($weak); undef $s; @pending = ();
	t('F9 stream object freed after close', !defined $weak);
}
{   # R1 (review) normal playlist hangs: short timeouts, and sysread keeps making chunks from the backup meanwhile
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); my (%to, @pending);
	local *Plugins::PlayHLS::HLSPLAY::http_request = do { my $real = \&Plugins::PlayHLS::HLSPLAY::http_request; sub {
		my %a = @_[0 .. $#_ - 1]; $to{$a{GET}} = $a{timeout};
		if ($a{GET} eq $N && $main::HANG) { push @pending, $_[-1]; return bless [], 'Guard' } $real->(@_) } };
	$ROUTE{$N} = [404, '']; fostart($s);
	t('R1 first failing fetch: timeout 10 s (backup known)', ($to{$N} // 0) == 10);
	local $main::HANG = 1; plfail($s);   # this request never answers
	t('R1 retry while failing over: timeout 5 s, request pending', ($to{$N} // 0) == 5 && @pending == 1);
	backup_grows($s, 9); ${*$s}{_bk}{next_poll} = 9e9; played_to($s, 105); my $buf; $s->sysread($buf, 1);
	t('R1 sysread extends from the backup while the playlist hangs', synth($s) =~ /,108$/);
	my $s2 = stream(ok103 => 1, low => 1); %to = (); $main::HANG = 0; $ROUTE{$N} = [200, playlist(100, $T, 5, 'n')]; plfail($s2);
	t('R1 backup known, not failing over: playlist timeout 10 s', ($to{$N} // 0) == 10);
	my $s3 = stream(no_backup => 1); %to = (); plfail($s3);
	t('R1 no backup: playlist timeout unchanged (30 s)', ($to{$N} // 0) == 30);
}
{   # R2 (review) failover makes no chunks (backup on another clock): closes after 30 s without progress
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, ''];
	$ROUTE{$B} = [200, playlist(50, $T - 3600, 8, 'b')];   # backup timeline an hour behind: never covers the next chunk
	plfail($s) for 1 .. 11;
	t('R2 nothing made yet, within 30 s: still open', !${*$s}{_close} && !synth($s));
	${*$s}{_fo}{progress} = Time::HiRes::time() - 31; plfail($s);
	t('R2 no progress for 30 s: closed although the backup playlist advances', ${*$s}{_close});
}
{   # R3 (review) normal playlist returns empty during failover: chunks are still made from the backup
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	$ROUTE{$N} = [200, "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:120\n"]; plfail($s);
	t('R3 empty playlist: _pl_end kept, still failing over', ${*$s}{_pl_end} && ${*$s}{_fo});
	delete ${*$s}{_pl_end};   # also without it (e.g. a playlist without PDT)
	backup_grows($s, 9); $ROUTE{$N} = [404, '']; played_to($s, 106); plfail($s);
	t('R3 without _pl_end: continues from the last chunk made', synth($s) eq '107,108');
}
{   # R4 (review) a behind normal playlist does not move the time of chunks made from the backup
	my $s2 = stream(ok103 => 1, low => 1, backup_segments => 9); $ROUTE{$N} = [404, '']; fostart($s2);
	my $c2 = chunk($s2, 107); my $t0 = $c2->{t} += 0.4;
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG, 5, 'n')]; plfail($s2);   # newest 107 < 108 needed: behind
	t('R4 behind playlist listing 107: still synthetic, time unchanged', ${*$s2}{_fo} && $c2->{synthetic} && near($s2->_chunkTime($c2), $t0));
}
{   # R5 (review) backup media sequence restarts lower: still counts as advancing
	my $s = stream(ok103 => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	${*$s}{_bk}{advanced} = Time::HiRes::time() - 40;
	$ROUTE{$B} = [200, playlist(1, $T + 60, 3, 'b')]; delete ${*$s}{_bk}{fetched}; plfail($s);
	t('R5 lower sequence (encoder restart) refreshes liveness', Time::HiRes::time() - ${*$s}{_bk}{advanced} < 1);
}
{   # R6 (review) EXTINF 0: no failover, and no endless loop
	local $SIG{ALRM} = sub { die "R6 endless loop\n" }; alarm 10;
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8);
	my $pl0 = playlist(101, $T + $SEG, 5, 'n') =~ s/#EXTINF:6\.82667/#EXTINF:0/gr;
	$ROUTE{$N} = [200, $pl0]; plfail($s);
	t('R6 zero-length segments: no _pl_end', !${*$s}{_pl_end});
	$ROUTE{$N} = [404, '']; fostart($s);
	t('R6 failover refused, no hang', !${*$s}{_fo} && (grep { /cannot take over/ } @LOG) == 1);
	alarm 0;
	my $s2 = stream(ok103 => 1, low => 1, backup_segments => 39); $ROUTE{$N} = [404, '']; fostart($s2);
	my @m = split /,/, synth($s2);
	t('R6 at most 20 chunks made per extension', @m == 20);
}
{   # Q1 (review 2) a single failed playlist fetch with audio buffered brings in no backup audio
	my $s = stream(ok103 => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	t('Q1 one failure, 27 s ahead: failover armed, nothing made', ${*$s}{_fo} && !synth($s));
	$ROUTE{$N} = [200, playlist(101, $T + $SEG, 5, 'n')]; plfail($s);
	t('Q1 back at the next fetch: failover over, only normal chunks', !${*$s}{_fo} && !synth($s) && !grep { /Using backup/ } @LOG);
}
{   # Q2 (review 2) normal playlist returns with ENDLIST during failover: failover ends, chunks beyond the end dropped
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	t('Q2 made 106,107', synth($s) eq '106,107');
	$ROUTE{$N} = [200, playlist(100, $T, 5, 'n') . "#EXT-X-ENDLIST\n"]; plfail($s);
	t('Q2 ended: no failover, chunks beyond 105 dropped', !${*$s}{_fo} && !synth($s) && ${*$s}{_pl_noupdate}
		&& (grep { /back after .* \(stream ended\)/ } @LOG) == 1);
	backup_grows($s, 12); ${*$s}{_chunks} = []; my $buf; $s->sysread($buf, 1);
	t('Q2 sysread makes nothing after the end', !synth($s));
}
{   # Q3 (review 2) empty buffer and the backup failed on its last request: skipped at once, no stall
	my $s = stream(at_head => 1); my $c = chunk($s, 103); ${*$s}{_bk}{failed_at} = Time::HiRes::time() - 5; @GETS = ();
	fail3($s, $c);
	t("Q3 backup failed 5 s ago: skipped at once with the reason, backup not asked", !chunk($s, 103) && !grep({ /s-b/ } @GETS)
		&& grep { /backup stream not used: too little audio buffered/ } @LOG);
	my $s2 = stream(at_head => 1); my $c2 = chunk($s2, 103); ${*$s2}{_bk}{failed_at} = Time::HiRes::time() - 61; ${*$s2}{_adts_key} = '1/3/2';
	fail3($s2, $c2);
	t("Q3 backup failed over a minute ago: tried again (3 s wait)", chunk($s2, 103) && $c2->{chunkref});
	my $s3 = stream(); ${*$s3}{_bk}{failed_at} = 1; $ROUTE{$B} = [200, playlist(50, $T - 2, 6, 'b')]; ${*$s3}{_bk}{next_poll} = 0; ${*$s3}{_pl_refetch} = undef;
	my $buf; $s3->sysread($buf, 1);
	t("Q3 a good backup playlist fetch clears the failure", !exists ${*$s3}{_bk}{failed_at});
}
{   # Q4 (review 2) normal stream comes back renumbered (sequence jumped up): continues at the time reached, not from the window start
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	played_to($s, 105);
	# new numbering: chunk 1001 starts at T + 3 SEG, so 1005 starts where 108 would (T + 7 SEG)
	$ROUTE{$N} = [200, playlist(1000, $T + 3 * $SEG, 10, 'n')]; $ROUTE{"https://cdn/live/s/n-$_.ts"} = [200, segdata("N" . ($_ + 1))] for 1000 .. 1009;
	plfail($s);
	t('Q4 renumbering logged, failover over', !${*$s}{_fo} && grep { /Segment numbers of the normal stream changed by 897/ } @LOG);
	t('Q4 made chunks renumbered (106,107 -> 1003,1004) and taken from the normal stream, the rest follows',
		join(',', map { $_->{chunknum} } @{${*$s}{_chunks}}) eq '1003,1004,1005,1006,1007,1008,1009,1010'
		&& chunk($s, 1003)->{url} eq 'https://cdn/live/s/n-1002.ts' && ${*$s}{_played} == 1002);
}
{   # Q5 (review 2) a chunk still being filled from the backup at the switch back falls back to the normal segment
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	my $c = chunk($s, 107); $c->{fetching} = 1;   # backup request in flight
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG, 6, 'n')]; plfail($s);   # lists 103..108
	t('Q5 in-flight chunk keeps the backup, with the normal segment as fallback', $c->{synthetic} && $c->{normal});
	$s->_backupFailed($c, 'test');
	t('Q5 backup fails: fetched from the normal stream instead of skipped', chunk($s, 107) && !$c->{synthetic} && !$c->{backup}
		&& $c->{url} eq 'https://cdn/live/s/n-106.ts' && !grep { /Skipping segment \[107\]/ } @LOG);
	t('Q5 a late backup answer is ignored', !$s->_backupPending($c));
}
{   # V1 (review 3) a failed backup request does not stop chunks made by the failover from trying
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	${*$s}{_bk}{failed_at} = Time::HiRes::time(); ${*$s}{_bk}{seg_ok} = 0; played_to($s, 105); ${*$s}{_adts_key} = '1/3/2';   # seg_ok: the flag of the previous version   # 106 at the head, nothing ahead of it
	my $c = chunk($s, 106); $s->_backupAttempt($c);
	t('V1 failover chunk at the head still filled from the backup', $c->{chunkref} && labels(${$c->{chunkref}}) == 320);
}
{   # V2 (review 3) normal stream comes back with much lower numbers: renumbered, switch back instead of staying on the backup
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s); played_to($s, 105);
	# chunk 11 starts at T + 3 SEG, so 15 starts where 108 would
	$ROUTE{$N} = [200, playlist(10, $T + 3 * $SEG, 10, 'n')]; $ROUTE{"https://cdn/live/s/n-$_.ts"} = [200, segdata("N" . ($_ + 1))] for 10 .. 19;
	plfail($s);
	t('V2 renumbered by -93, failover over', !${*$s}{_fo} && grep { /changed by -93/ } @LOG);
	t('V2 chunks 13,14 (were 106,107) from the normal stream, 15..20 follow',
		join(',', map { $_->{chunknum} } @{${*$s}{_chunks}}) eq '13,14,15,16,17,18,19,20' && ${*$s}{_played} == 12 && !synth($s));
}
for my $v ([-2, 'earlier'], [3, 'later']) {   # V3 (review 3) normal timing off by 3 s at the switch back (less than half a segment)
	my ($shift, $how) = @$v;
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	my $c = chunk($s, 106); my $len0 = $c->{len};
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG + $shift, 6, 'n')]; plfail($s);   # lists 103..108
	my ($line) = grep { /Switch back/ } @LOG; my ($r) = ($line // '') =~ /starts ([\d.]+) s/;
	if ($shift < 0) {
		t("V3 normal $how: overlap dropped from the first normal chunk ($line)", !$c->{synthetic} && $c->{skip} && near($c->{skip}, $r, 0.01) && $r > 1.3 && $r < 4);
	} else {
		t("V3 normal $how: last backup chunk runs on to fill the gap ($line)", $c->{synthetic} && near($c->{len} - $len0, $r, 0.01) && $r > 1.3 && $r < 4
			&& !chunk($s, 107)->{synthetic});
	}
}
{   # V3b dropping the overlap when the chunk is played
	my $s = stream(at_head => 1); my $c = chunk($s, 103); $c->{chunkref} = \segdata('N103'); $c->{skip} = 1.0;
	delete $c->{adts}; ${*$s}{_pl_refetch} = undef; ${*$s}{_bk}{next_poll} = 9e9;
	my $buf = ''; $s->sysread($buf, 1 << 20); my @l = labels($buf);
	t('V3b skip 1.0 s: starts at frame 47 (nearest boundary)', $l[0] eq 'N103:47' && @l == 320 - 47);
}
{   # V4 (review 3) playlist body stalls or breaks (597): a second 597 in a row counts as a failure when a backup is known
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [597, ''];
	plfail($s);
	t('V4 first 597: quick retry as before, no failover', !${*$s}{_fo} && (${*$s}{_pl_failcount} // 0) == 0);
	$s->_fetchPL($N); ${*$s}{_fo}{since} -= 5; $s->_extendFromBackup;
	t('V4 second 597 in a row: failure, backup takes over', ${*$s}{_fo} && ${*$s}{_pl_failcount} == 1 && synth($s) eq '106,107');
	my $s2 = stream(no_backup => 1); $ROUTE{$N} = [597, '']; $s2->_fetchPL($N) for 1 .. 5;
	t('V4 no backup: 597 always the quick retry (unchanged)', !${*$s2}{_close} && (${*$s2}{_pl_failcount} // 0) == 0);
}

{   # W1 (review 4) newest normal segment is short (2.5 s of ~6 s): no false renumbering when the playlist comes back
	my $short = playlist(100, $T, 5, 'n') =~ s/#EXTINF:6.82667, no desc\nn-104.ts/#EXTINF:2.5, no desc\nn-104.ts/r;
	my $s = stream(ok103 => 1, first => $short); $ROUTE{$N} = [404, '']; fostart($s);
	t('W1 failover armed, nothing made (audio buffered)', ${*$s}{_fo} && !synth($s));
	my @before = map { $_->{chunknum} } @{${*$s}{_chunks}}; my $played = ${*$s}{_played};
	$ROUTE{$N} = [200, $short]; plfail($s);
	t('W1 no renumbering, chunk numbers and played unchanged',
		!grep({ /Segment numbers of the normal stream changed/ } @LOG) && ${*$s}{_played} == $played
		&& join(',', map { $_->{chunknum} } @{${*$s}{_chunks}}) eq join(',', @before) && !${*$s}{_fo});
	my $long = playlist(100, $T, 5, 'n') =~ s/#EXTINF:6.82667, no desc\nn-104.ts/#EXTINF:13, no desc\nn-104.ts/r;
	my $s2 = stream(ok103 => 1, first => $long); $ROUTE{$N} = [404, '']; plfail($s2); $ROUTE{$N} = [200, $long]; plfail($s2);
	t('W1 long newest segment (13 s): no renumbering either', !grep({ /changed by/ } @LOG) && !${*$s2}{_fo});
}
{   # W2 (review 4) normal playlist comes back with ENDLIST and lists chunks made from the backup: taken from it
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	t('W2 made 106,107', synth($s) eq '106,107');
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG, 5, 'n') . "#EXT-X-ENDLIST\n"]; plfail($s);   # lists 103..107, ends
	t('W2 stream ended, 106 and 107 fetched from the normal stream', !${*$s}{_fo} && !synth($s) && ${*$s}{_pl_noupdate}
		&& chunk($s, 106) && chunk($s, 106)->{url} eq 'https://cdn/live/s/n-105.ts' && chunk($s, 107)->{url} eq 'https://cdn/live/s/n-106.ts'
		&& (grep { /back after .* \(stream ended\) - 2 segment\(s\) were made from the backup stream, 2 taken/ } @LOG) == 1);
}
{   # W3 (review 4) shorter timeout and the 597 rule only where the backup can take over
	my $s = stream(ok103 => 1, transport => 'MPEG2TS-MP3', backup_segments => 8); $ROUTE{$N} = [597, '']; @TIMEOUTS = ();
	$s->_fetchPL($N) for 1 .. 5;
	t('W3 MP3 in TS with a backup: 597 stays the quick retry, never closed', !${*$s}{_close} && (${*$s}{_pl_failcount} // 0) == 0);
	t('W3 MP3 in TS with a backup: normal 30 s playlist timeout', $TIMEOUTS[0] == 30);
	my $s2 = stream(ok103 => 1, backup_segments => 8); @TIMEOUTS = (); $ROUTE{$N} = [404, '']; $s2->_fetchPL($N);
	t('W3 AAC in TS with a backup: 10 s timeout', $TIMEOUTS[0] == 10);
}
{   # W4 (review 4) overlap at the switch back is dropped also when the chunk ends up filled from the backup
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	my $c = chunk($s, 106);
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG - 2, 6, 'n')]; plfail($s);   # normal 2 s earlier
	my $skip = $c->{skip};
	t('W4 overlap set on 106', !$c->{synthetic} && $skip && $skip > 1.3);
	$ROUTE{"https://cdn/live/s/n-105.ts"} = [404, '']; ${*$s}{_adts_key} = '1/3/2'; played_to($s, 105);
	for (1 .. 3) { delete $c->{retry_at}; $s->_fetchChunk($c) }
	my $filled = $c->{chunkref} ? labels(${$c->{chunkref}}) : 0;
	${*$s}{_pl_refetch} = undef; ${*$s}{_bk}{next_poll} = 9e9; my $buf = ''; $s->sysread($buf, 1 << 20); my @l = labels($buf);
	t("W4 filled from the backup ($filled frames), the overlap dropped when played (" . scalar(@l) . " frames)",
		$filled == 320 && abs(@l - (320 - $skip / $FD)) <= 2 && !$c->{skip});
}
{   # Y1 (review 6) a single failed playlist fetch, little audio ahead: nothing made from the backup until the retry fails too
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; plfail($s);
	t('Y1 first failure: failover armed, nothing made yet', ${*$s}{_fo} && !synth($s));
	my $buf; ${*$s}{_pl_refetch} = 9e9; ${*$s}{_bk}{next_poll} = 9e9; $s->sysread($buf, 1);
	t('Y1 sysread within the grace period makes nothing', !synth($s));
	$ROUTE{$N} = [200, playlist(101, $T + $SEG, 5, 'n')]; plfail($s);
	t('Y1 retry succeeds: failover over, no backup audio at all', !${*$s}{_fo} && !synth($s) && !grep { /Using backup/ } @LOG);
	my $s2 = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; plfail($s2); plfail($s2);
	t('Y1 second failure: chunks made from the backup', synth($s2) eq '106,107');
}
{   # Y2 (review 6) junction moves back after the next chunk was already filled from the backup: its overlap is not dropped
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	my ($c6, $c7) = (chunk($s, 106), chunk($s, 107)); $c6->{fetching} = 1;
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG - 2, 6, 'n')]; plfail($s);   # 107 normal with overlap
	$ROUTE{"https://cdn/live/s/n-106.ts"} = [404, '']; ${*$s}{_adts_key} = '1/3/2';
	for (1 .. 3) { delete $c7->{retry_at}; $s->_fetchChunk($c7) }   # 107 filled from the backup
	$s->_backupFailed($c6, 'test');   # 106 falls back to normal: the junction moves to 106
	t('Y2 107 filled, its overlap undone: all 320 frames kept', $c7->{chunkref} && labels(${$c7->{chunkref}}) == 320 && !$c7->{skip} && !$c6->{skip});
}
for my $v ([-2, 'overlap'], [3, 'gap']) {   # W5 (review 4) in-flight chunk falls back to the normal stream: the junction moves to it
	my ($shift, $how) = @$v;
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	my ($c6, $c7) = (chunk($s, 106), chunk($s, 107)); $c6->{fetching} = 1; my $t6 = $c6->{t};
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG + $shift, 6, 'n')]; plfail($s);   # lists 103..108
	t("W5 $how: correction set on 107", $shift < 0 ? $c7->{skip} : $c7->{gap});
	$s->_backupFailed($c6, 'test');
	if ($shift < 0) {
		t('W5 overlap: removed from 107; 106 (now normal) follows normal 105, nothing dropped', !$c6->{synthetic} && !$c6->{skip} && !$c7->{skip});
	} else {
		t('W5 gap: 107 no longer runs on from the backup, taken from the normal stream', !$c6->{synthetic} && !$c7->{synthetic}
			&& !$c7->{gap} && $c7->{url} eq 'https://cdn/live/s/n-106.ts' && near($c7->{len}, 6.82667, 0.001));
	}
}

{   # X1 (review 5) a chunk waiting to retry is passed by the next one: both stay backup audio, one switch back after them
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	my ($c6, $c7) = (chunk($s, 106), chunk($s, 107));
	$c6->{retry_at} = Time::HiRes::time() + 2; $c7->{chunkref} = \segdata('B'); $c7->{adts} = 1;   # 107 filled before 106
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG, 6, 'n')]; plfail($s);   # lists 103..108
	t('X1 106 stays backup (normal segment as fallback), 107 filled, 108 from the normal stream',
		$c6->{synthetic} && $c6->{normal} && $c7->{chunkref} && chunk($s, 108) && !chunk($s, 108)->{synthetic} && !${*$s}{_fo});
}
{   # X2 (review 5) everything made was filled and the normal playlist ends just there: the junction is checked when the next chunk appears
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	$_->{chunkref} = \segdata('B'), $_->{adts} = 1 for chunk($s, 106), chunk($s, 107);
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG - 2, 5, 'n')]; plfail($s);   # lists 103..107, normal 2 s earlier
	t('X2 failover over, junction kept for 108', !${*$s}{_fo} && ${*$s}{_fo_junction} && ${*$s}{_fo_junction}[0] == 108);
	$ROUTE{$N} = [200, playlist(103, $T + 3 * $SEG - 2, 5, 'n')]; plfail($s);   # lists 104..108
	my $c8 = chunk($s, 108);
	t('X2 108 gets the overlap dropped', $c8 && $c8->{skip} && $c8->{skip} > 1.3 && $c8->{skip} < 3 && !${*$s}{_fo_junction});
}
{   # X3 (review 5) a backup request that only ran out of our own short timeout does not mark the backup as failed
	my $s = stream(); my $bk = ${*$s}{_bk};
	$ROUTE{$B} = sub { Time::HiRes::sleep(0.9); [599, ''] }; delete $bk->{fetched};
	$s->_withBackupPL(0, Time::HiRes::time() + 0.5, sub {});   # timeout cut to 1 s
	t('X3 cut-short timeout: backup not marked as failed', !defined $bk->{failed_at});
	$ROUTE{$B} = [599, '']; delete $bk->{fetched}; $s->_withBackupPL(0, undef, sub {});
	t('X3 a real failure still marks it', defined $bk->{failed_at});
}
{   # X4 (review 5) normal stream comes back with its clock 30 s off but the same numbers: no renumbering
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG + 30, 6, 'n')]; plfail($s);   # lists 103..108
	t('X4 numbers kept: 106,107 from the normal stream, 108 follows', !grep({ /changed by/ } @LOG) && ${*$s}{_played} == 104
		&& join(',', map { $_->{chunknum} } @{${*$s}{_chunks}}) eq '105,106,107,108' && chunk($s, 106)->{url} eq 'https://cdn/live/s/n-105.ts');
}
{   # X5 (review 5) renumbering brings the played position to 0: the playlist is not trimmed like a first playlist
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s); played_to($s, 105);
	$ROUTE{"https://cdn/live/s/n-$_.ts"} = [200, segdata("N" . ($_ + 1))] for 0 .. 9;
	$ROUTE{$N} = [200, playlist(0, $T + 5 * $SEG, 10, 'n')]; plfail($s);   # 1..10; 3 starts where 108 would
	t('X5 renumbered by -105, all of 1..10 kept', grep({ /changed by -105/ } @LOG) && ${*$s}{_played} == 0
		&& join(',', map { $_->{chunknum} } @{${*$s}{_chunks}}) eq '1,2,3,4,5,6,7,8,9,10');
}

{   # Z1 (review 7) an empty first playlist: the first playlist with segments is still trimmed to the last 3
	my $s = stream(ok103 => 1, first => "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-MEDIA-SEQUENCE:100\n#EXT-X-TARGETDURATION:7\n");
	${*$s}{_chunks} = []; ${*$s}{_played} = 0;
	$ROUTE{$N} = [200, playlist(100, $T, 10, 'n')]; plfail($s);
	t('Z1 empty first playlist, then 10 segments: starts 3 from the end', join(',', map { $_->{chunknum} } @{${*$s}{_chunks}}) eq '108,109,110');
}
{   # Z2 (review 7) a busy backup chunk falls back to normal: overlap dropped only if the chunk before it was backup audio
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	my ($c6, $c7) = (chunk($s, 106), chunk($s, 107)); $c6->{fetching} = $c7->{fetching} = 1;
	$ROUTE{$N} = [200, playlist(103, $T + 3 * $SEG - 2, 6, 'n')]; plfail($s);   # 104..109, normal 2 s earlier; 108 corrected
	t('Z2 108 carries the overlap', chunk($s, 108) && chunk($s, 108)->{skip});
	$s->_backupFailed($c7, 'test');   # 107 after backup 106: overlap moves to 107
	t('Z2 107 (after backup 106) gets the overlap, 108 loses it', $c7->{skip} && $c7->{skip} > 1.3 && !chunk($s, 108)->{skip});
	$s->_backupFailed($c6, 'test');   # 106 after normal 105; 107 now follows normal 106
	t('Z2 106 after normal 105: nothing dropped; 107 loses its overlap', !$c6->{skip} && !$c7->{skip});
}
{   # Z3 (review 7) a correction waiting for the next chunk is dropped when the chunk before it falls back to normal
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	my ($c6, $c7) = (chunk($s, 106), chunk($s, 107)); $c6->{chunkref} = \segdata('B'); $c6->{adts} = 1; $c7->{fetching} = 1;
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG - 2, 5, 'n')]; plfail($s);   # 103..107: 108 not listed yet
	t('Z3 junction waits for 108', ${*$s}{_fo_junction} && ${*$s}{_fo_junction}[0] == 108);
	$s->_backupFailed($c7, 'test');
	t('Z3 107 falls back after backup 106: overlap on 107, waiting junction gone', $c7->{skip} && !${*$s}{_fo_junction});
	$ROUTE{$N} = [200, playlist(103, $T + 3 * $SEG - 2, 5, 'n')]; plfail($s);   # 108 listed
	t('Z3 108 follows normal 107: nothing dropped', chunk($s, 108) && !chunk($s, 108)->{skip});
}

{   # AA1 (review 8) a skipped chunk is no backup audio: a fallback after it gets no overlap dropped
	my $s = stream(ok103 => 1, low => 1, backup_segments => 8); $ROUTE{$N} = [404, '']; fostart($s);
	my ($c6, $c7) = (chunk($s, 106), chunk($s, 107)); $c7->{fetching} = 1; ${*$s}{_played_bk} = 1;   # 105 played as if from the backup
	$ROUTE{$N} = [200, playlist(102, $T + 2 * $SEG - 2, 6, 'n')]; plfail($s);   # 103..108, normal 2 s earlier
	$s->_skipChunk($c6); $s->_backupFailed($c7, 'test');
	t('AA1 106 skipped, 107 falls back to normal: nothing dropped from it', !$c7->{synthetic} && !$c7->{skip});
}
{   # AA2 (review 8) a segment server that does not answer: short timeout, then the backup at once (no 3 x 30 s)
	@TIMEOUTS = (); @GETS = ();
	my $s = stream(status103 => 595, at_head => 1); my $c = chunk($s, 103);
	my ($i) = grep { $GETS[$_] =~ /n-102\.ts/ } 0 .. $#GETS;
	t('AA2 segment request timeout 10 s when the backup can take over', defined $i && $TIMEOUTS[$i] == 10);
	t('AA2 no answer: backup tried after the first attempt', grep { /Segment \[103\] failed after 1 attempts Status=595 .* trying backup stream/ } @LOG);
	my $s2 = stream(status103 => 404, at_head => 1);
	t('AA2 a 404 is still retried first', !chunk($s2, 103)->{backup} && chunk($s2, 103)->{retry_at});
	my $s3 = stream(status103 => 595, at_head => 1, no_backup => 1);
	t('AA2 no backup: 30 s timeout and retries as before', !chunk($s3, 103)->{backup} && chunk($s3, 103)->{retry_at});
	my $s4 = stream(ok103 => 1); my $c4 = chunk($s4, 104); delete $c4->{chunkref}; $c4->{failcount} = 1;
	my $failing = $s4->_audioAhead; $c4->{failcount} = 0; my $waiting = $s4->_audioAhead;
	t('AA2 a failing segment is not counted as audio ahead', $waiting - $failing > 6);
}
{   # AA3 (review 8) segment lengths vary: chunks made at the average drift a number; renumbered, the failover ends
	my $plv = sub { my ($seq, $pdt, $lens) = @_;
		join "\n", '#EXTM3U', '#EXT-X-VERSION:3', "#EXT-X-MEDIA-SEQUENCE:$seq", '#EXT-X-TARGETDURATION:10',
			'#EXT-X-PROGRAM-DATE-TIME:' . iso($pdt), (map { ("#EXTINF:$lens->[$_], no desc", 'n-' . ($seq + $_) . '.ts') } 0 .. $#$lens), '' };
	my $s = stream(ok103 => 1, low => 1, backup_segments => 12, first => $plv->(100, $T, [6.4, 6.4, 6.4, 6.4, 3.2]));
	$ROUTE{$N} = [404, '']; fostart($s);
	t('AA3 chunks made at the average 5.76 s', synth($s) =~ /^106,/ && near(${*$s}{_fo}{len}, 5.76, 0.01));
	my $rounds;
	for my $k (0 .. 5) {
		my $last = ${*$s}{_chunks}[-1]; played_to($s, $last ? $last->{chunknum} : ${*$s}{_played});
		my $newest = 112 + $k; my $first = $newest - 5;
		$ROUTE{$N} = [200, $plv->($first - 1, $T + 28.8 + ($first - 106) * 6.4, [(6.4) x 6])];
		backup_grows($s, 12 + $k); plfail($s);
		if (!${*$s}{_fo}) { $rounds = $k + 1; last }
	}
	t('AA3 failover ends at once (round ' . ($rounds // 'never') . '), drift renumbered', ($rounds // 0) == 1 && grep { /drifted -1/ } @LOG);
	# the next normal chunk (113 in the normal numbering) starts where the backup audio ended
	$ROUTE{$N} = [200, $plv->(107, $T + 28.8 + 2 * 6.4, [(6.4) x 6])]; plfail($s);   # 108..113
	# backup audio ran to T+74.9, normal 113 starts at T+73.6: about 1.3 s overlap (PDT whole seconds: +/- 0.5) is dropped, no gap
	my $c13 = chunk($s, 113);
	t('AA3 next normal chunk 113 joins the backup audio: the small overlap dropped, no gap',
		$c13 && $c13->{skip} && $c13->{skip} > 0.7 && $c13->{skip} < 2.5 && !grep { /short gap/ } @LOG);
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
