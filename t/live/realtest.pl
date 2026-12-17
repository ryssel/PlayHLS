#!/usr/bin/perl
# Real-data check of the PlayHLS backup-stream code against a live DR stream (default P4 København).
#   perl t/live/realtest.pl <minutes to observe> <run name> [master playlist URL]
# Output goes to t/live/out/<run name>/ (ignored by git).
# Observes the normal playlist every 4 s and the backup every BACKUP_POLL_INTERVAL (as the plugin does),
# then pretends a recent normal segment is missing, rebuilds it from the backup with the plugin code,
# and writes clip.aac (rebuilt) + n.aac (the real segment) + spliced.aac (prev + rebuilt + next) for comparison.
use strict; use warnings; no warnings qw(redefine once);
use FindBin; use File::Path qw(make_path);
my $repo = "$FindBin::Bin/../..";
my ($minutes, $name, $master) = @ARGV;
die "usage: perl t/live/realtest.pl <minutes> <run name> [master playlist URL]\n" unless defined $name;
my $out = "$repo/t/live/out/$name";
$master //= 'https://drliveradio2.akamaized.net/hls/live/2118698/p4kobenhavn/masterab.m3u8';
BEGIN { require FindBin; my $r = "$FindBin::Bin/../.."; unshift @INC, "$r/t/stubs";
	require "$r/HLSmpeg2.pm";  $INC{'Plugins/PlayHLS/HLSmpeg2.pm'} = 1;
	require "$r/m3u8Utils.pm"; $INC{'Plugins/PlayHLS/m3u8Utils.pm'} = 1; }
sub Slim::Utils::Misc::userAgentString {"Mozilla/5.0"}
sub Slim::Formats::Playlists::registerParser {}
sub Slim::Player::ProtocolHandlers::registerHandler {}
use Slim::Utils::Versions; use IO::Handle; use Time::HiRes qw(time sleep); use HTTP::Tiny;
require "$repo/HLSPLAY.pm"; require "$repo/HLSPL.pm";
my $C = 'Plugins::PlayHLS::HLSPLAY';
make_path($out);

my $ua = HTTP::Tiny->new(timeout => 20);
*Plugins::PlayHLS::HLSPLAY::http_request = sub {
	my $cb = pop; my %a = @_; my $r = $ua->get($a{GET});
	$cb->($r->{content}, { Status => $r->{status}, Reason => $r->{reason}, URL => $a{GET} }); 1 };
# show the plugin's warn/error lines
package L { sub warn { shift; print "  [warn] @_\n" } sub error { shift; print "  [error] @_\n" } sub info { shift; print "  [info] @_\n" if $ENV{INFO} } }
package main;

# pick primary + backup the way the plugin does
my $mr = $ua->get($master); die "master: $mr->{status}\n" unless $mr->{success};
my ($item) = Plugins::PlayHLS::HLSPL->read($mr->{content}, undef, $master);
my $N = Plugins::PlayHLS::HLSPLAY::_plainUrl($item->{url});
my $B = $C->backupUrlFor($N) or do { print "RESULT no backup in master: $N\n"; exit 0 };
print "primary $N\nbackup  $B\n";

my $s = IO::Handle->new; bless $s, $C;
${*$s}{_tl} = {}; ${*$s}{_hls_transport} = 'MPEG2TS-ADTS'; ${*$s}{_pl_noupdate} = 0; ${*$s}{_chunks} = [];
${*$s}{_bk} = { url => $B, tl => {}, segs => [], cache => {}, cacheq => [], waiters => [] };

my $pl;
sub normalPL { my @l = Plugins::PlayHLS::m3u8Utils::tidym3u8body($ua->get($N)->{content}); shift @l;
	$pl = $C->can('_parseSegments')->(\@l, $N); $C->can('_tlObserve')->(${*$s}{_tl}, $pl->{segments}) }

# audio pid as ScanHLS finds it
normalPL();
print "RESULT no PROGRAM-DATE-TIME\n" and exit 0 unless defined $pl->{segments}[-1]{pdt};
my $pids = Plugins::PlayHLS::HLSmpeg2::ScanMPEG2chunk($ua->get($pl->{segments}[-1]{url})->{content});
my ($apid) = grep { $pids->{$_}{stream_type} == 0x0f } keys %$pids;
print "RESULT not AAC in MPEG-TS\n" and exit 0 unless defined $apid;
${*$s}{_hls_mpeg2_audio_pid} = $apid; ${*$s}{_hls_mpeg2_metadata_pid} = -1;
print "audio pid $apid\n";

my $end = time + $minutes * 60; my $nextpoll = 0;
while (time < $end) {
	normalPL();
	if (time >= $nextpoll) { $nextpoll = time + $C->BACKUP_POLL_INTERVAL; $s->_withBackupPL(0, undef, sub {}) }
	sleep 4;
}
normalPL(); $s->_withBackupPL(0, undef, sub {});
printf "timelines +/- %.3f (normal, n=%d)  +/- %.3f (backup, n=%d)\n",
	$C->can('_tlError')->(${*$s}{_tl}), ${*$s}{_tl}{n}, $C->can('_tlError')->(${*$s}{_bk}{tl}), ${*$s}{_bk}{tl}{n};

# pretend segment -3 is missing
my @segs = @{$pl->{segments}};
my ($prev, $miss, $next) = @segs[-4, -3, -2];
my $chunk = { chunknum => $miss->{chunknum}, url => $miss->{url}, len => $miss->{len} };
my $prevraw = $ua->get($prev->{url})->{content};   # real TS, as fetched by the plugin
${*$s}{_chunks} = [ (map { { chunknum => $miss->{chunknum} - $_, len => $miss->{len}, chunkref => \$prevraw } } 2, 1), $chunk ];   # two chunks buffered ahead, as when playing live
$s->_useBackup($chunk) or die "useBackup refused";
for (1 .. 8) { last if $chunk->{chunkref} || !grep { $_ == $chunk } @{${*$s}{_chunks}}; sleep 2; $s->_backupAttempt($chunk) if $chunk->{retry_at} }
die "no clip" unless $chunk->{chunkref};

sub adtsOf { my $u = shift; ${ Plugins::PlayHLS::HLSmpeg2::ParseMPEG2chunk($ua->get($u)->{content}, $apid, -1) } }
my ($p, $n, $x) = map { adtsOf($_->{url}) } $prev, $miss, $next;
sub put { open my $f, '>:raw', "$out/$_[0]" or die; print $f $_[1]; close $f }
put('clip.aac', ${$chunk->{chunkref}}); put('n.aac', $n);
put('spliced.aac', $p . ${$chunk->{chunkref}} . $x); put('original.aac', $p . $n . $x);
print "wrote $out (missing segment [$chunk->{chunknum}])\n";
