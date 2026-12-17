#!/usr/bin/perl
# Live check of the playlist failover (2.14.0) against a real DR stream (default P4 København).
#   perl t/live/failover.pl <warm-up minutes> <outage seconds> <run name> [master playlist URL]
# Output goes to t/live/out/<run name>/ (ignored by git).
#
# Plays the stream through the plugin code (_fetchPL, _parsePL, sysread) with a simple player model that
# keeps ~20 s buffered, as LMS does. After the warm-up the normal media playlist is made to answer 404 for
# <outage seconds>; the backup stream should carry playback with no stall and no skipped segment, and the
# switch back should be seamless. Afterwards each chunk made from the backup is written next to the real
# segment of the normal stream (seg_<n>/clip.aac + n.aac), so compare.py can measure its timing.
# Also writes played.aac (all audio as the player got it) and prints the plugin's warn/error lines.
use strict; use warnings; no warnings qw(redefine once);
use FindBin; use File::Path qw(make_path);
my $repo = "$FindBin::Bin/../..";
my ($warmup, $outage, $name, $master) = @ARGV;
die "usage: perl t/live/failover.pl <warm-up minutes> <outage seconds> <run name> [master URL]\n" unless defined $name;
my $out = "$repo/t/live/out/$name";
$master //= 'https://drliveradio2.akamaized.net/hls/live/2118698/p4kobenhavn/masterab.m3u8';
BEGIN { require FindBin; my $r = "$FindBin::Bin/../.."; unshift @INC, "$r/t/stubs";
	require "$r/HLSmpeg2.pm";  $INC{'Plugins/PlayHLS/HLSmpeg2.pm'} = 1;
	require "$r/m3u8Utils.pm"; $INC{'Plugins/PlayHLS/m3u8Utils.pm'} = 1; }
sub Slim::Utils::Misc::userAgentString {"Mozilla/5.0"}
sub Slim::Formats::Playlists::registerParser {}
sub Slim::Player::ProtocolHandlers::registerHandler {}
use Slim::Utils::Versions; use IO::Handle; use Time::HiRes (); use HTTP::Tiny; use POSIX (); use List::Util ();
require "$repo/HLSPLAY.pm"; require "$repo/HLSPL.pm";
my $C = 'Plugins::PlayHLS::HLSPLAY';
make_path($out);

my $T0 = Time::HiRes::time();
sub stamp { sprintf '%6.1f', Time::HiRes::time() - $T0 }
my ($N, $down) = ('', 0);
my $ua = HTTP::Tiny->new(timeout => 20);
*Plugins::PlayHLS::HLSPLAY::http_request = sub {
	my $cb = pop; my %a = @_;
	if ($down && $a{GET} eq $N) { $cb->('', { Status => 404, Reason => 'Not Found (simulated)', URL => $a{GET} }); return 1 }
	my $r = $ua->get($a{GET});
	$cb->($r->{content}, { Status => $r->{status}, Reason => $r->{reason}, URL => $a{GET} }); 1 };
my %count;
package L { sub warn { shift; $count{warn}++; print main::stamp(), " [warn] @_\n" } sub error { shift; $count{error}++; print main::stamp(), " [error] @_\n" }
            sub info { shift; print main::stamp(), " [info] @_\n" if $ENV{INFO} } }
package Song { sub owner { $_[0] } sub master { $_[0] } sub currentPlaylistUpdateTime {} sub duration {} }
package main;

# pick normal + backup the way the plugin does
my $mr = $ua->get($master); die "master: $mr->{status}\n" unless $mr->{success};
my ($item) = Plugins::PlayHLS::HLSPL->read($mr->{content}, undef, $master);
$N = Plugins::PlayHLS::HLSPLAY::_plainUrl($item->{url});
my $B = $C->backupUrlFor($N) or do { print "RESULT no backup in master: $N\n"; exit 0 };
print "normal $N\nbackup $B\n";

# audio pid as ScanHLS finds it
my @l = Plugins::PlayHLS::m3u8Utils::tidym3u8body($ua->get($N)->{content}); shift @l;
my $pl = $C->can('_parseSegments')->(\@l, $N);
my $pids = Plugins::PlayHLS::HLSmpeg2::ScanMPEG2chunk($ua->get($pl->{segments}[-1]{url})->{content});
my ($apid) = grep { $pids->{$_}{stream_type} == 0x0f } keys %$pids;
print "RESULT not AAC in MPEG-TS\n" and exit 0 unless defined $apid;

# the stream object as new() makes it
my $s = IO::Handle->new; bless $s, $C;
${*$s}{song} = bless({}, 'Song'); ${*$s}{_chunks} = []; ${*$s}{_pl_noupdate} = 0; ${*$s}{_played} = 0;
${*$s}{_hls_transport} = 'MPEG2TS-ADTS'; ${*$s}{_hls_mpeg2_audio_pid} = $apid; ${*$s}{_hls_mpeg2_metadata_pid} = -1;
${*$s}{_media_sequence_no} = 0; ${*$s}{_tl} = {}; ${*$s}{_cookies} = {};
${*$s}{_bk} = { url => $B, tl => {}, segs => [], cache => {}, cacheq => [], waiters => [], next_poll => Time::HiRes::time() + 5 };
$s->_fetchPL($N);

# player model: starts when 2 chunks are in, plays in real time, stalls when its buffer is empty
my ($media, $pos, $stall, $started, $last, @got) = (0, 0, 0, 0, Time::HiRes::time());
my $outStart = $T0 + $warmup * 60; my $outEnd = $outStart + $outage; my $end = $outEnd + 90;
my ($stallOut, $stallNow) = (0, 0);
open my $all, '>:raw', "$out/played.aac" or die;
while (Time::HiRes::time() < $end) {
	my $now = Time::HiRes::time();
	if (!$down && $now >= $outStart && $now < $outEnd) { $down = 1; print stamp(), " ---- normal playlist DOWN (simulated 404) for $outage s\n" }
	if ($down && $now >= $outEnd) { $down = 0; print stamp(), " ---- normal playlist back\n" }
	if ($started) {
		my $dt = $now - $last; my $buffered = $media - $pos;
		if ($buffered >= $dt) { $pos += $dt; $stallNow = 0 }
		else { $pos = $media; my $st = $dt - ($buffered > 0 ? $buffered : 0); $stall += $st; $stallOut += $st if $now >= $outStart;
		       print stamp(), " ---- player buffer empty\n" unless $stallNow++ }
	}
	$last = $now;
	while ($media - $pos < 20) {   # keep ~20 s buffered
		my $head = ${*$s}{_chunks}[0]; my $buf = '';
		my $n = $s->sysread($buf, 1 << 22);
		last unless $n;
		print $all $buf;
		my $info = $C->can('_adtsFrames')->(\$buf);
		$media += $info ? (List::Util::sum(map { $_->[2] } @{$info->{frames}}) / $info->{rate}) : 0;
		push @got, { chunknum => $head->{chunknum}, synthetic => $head->{synthetic} ? 1 : 0, data => $buf } if $head && $head->{chunknum} == ${*$s}{_played};
		$started ||= @got >= 2;
	}
	die "stream closed\n" if ${*$s}{_close};
	Time::HiRes::sleep(0.2);
}
close $all;


# compare each chunk made from the backup with the real segment of the normal stream
@l = Plugins::PlayHLS::m3u8Utils::tidym3u8body($ua->get($N)->{content}); shift @l;
my %real = map { $_->{chunknum} => $_->{url} } @{ $C->can('_parseSegments')->(\@l, $N)->{segments} };
my @syn = grep { $_->{synthetic} } @got;
my @nums = map { $_->{chunknum} } @got; my $holes = 0;
$holes += $nums[$_] - $nums[$_ - 1] - 1 for 1 .. $#nums;
for my $g (@syn) {
	my $d = "$out/seg_$g->{chunknum}"; make_path($d);
	my $u = $real{$g->{chunknum}} or next;
	open my $f, '>:raw', "$d/clip.aac" or die; print $f $g->{data}; close $f;
	open $f, '>:raw', "$d/n.aac" or die; print $f ${ Plugins::PlayHLS::HLSmpeg2::ParseMPEG2chunk($ua->get($u)->{content}, $apid, -1) }; close $f;
}
printf "RESULT chunks played %d (%d..%d), made from backup %d [%s], chunk numbers skipped %d, stall %.1f s (during/after outage %.1f s), warn %d, error %d\n",
	scalar @got, $nums[0], $nums[-1], scalar @syn, join(',', map { $_->{chunknum} } @syn), $holes, $stall, $stallOut, $count{warn} // 0, $count{error} // 0;
print "wrote $out\n";
