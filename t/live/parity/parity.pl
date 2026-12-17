# perl -It/stubs t/live/parity/parity.pl <HLSPLAY.pm> : run _parsePL scenarios, print a canonical dump of the resulting state.
# Used by run_parity.sh to show that streams without a backup behave exactly as in 2.12.1.
use strict; use warnings; no warnings qw(redefine once);
sub Slim::Utils::Misc::userAgentString {"x"} sub Slim::Formats::Playlists::registerParser {} sub Slim::Player::ProtocolHandlers::registerHandler {}
sub Plugins::PlayHLS::m3u8Utils::test_unzip_m3u8 { $_[0] }
sub Plugins::PlayHLS::m3u8Utils::tidym3u8body { my @l; for (split /\n/, $_[0]) { s/\cM//g; s/^\s+|\s+$//g; push @l, $_ if $_ ne '' } @l }
use Slim::Utils::Versions; use IO::Handle; use Time::HiRes;
require $ARGV[0];
our @GETS;
*Plugins::PlayHLS::HLSPLAY::http_request = sub { my $cb = pop; my %a = @_; push @GETS, $a{GET}; $cb->("TS", { Status => 200 }); 1 };
package Song { sub owner { $_[0] } sub master { $_[0] } sub currentPlaylistUpdateTime {} sub duration { $_[0]{d} = $_[1] if @_ > 1; $_[0]{d} } }
package main;
sub slurp { local (@ARGV, $/) = @_; <> }
sub run {
	my ($name, $start, @bodies) = @_;
	my $s = IO::Handle->new; bless $s, 'Plugins::PlayHLS::HLSPLAY';
	${*$s}{_chunks} = []; ${*$s}{_played} = 0; ${*$s}{_pl_noupdate} = 0; ${*$s}{_media_sequence_no} = 0; ${*$s}{_tl} = {};
	${*$s}{song} = bless {}, 'Song'; @GETS = ();
	for my $i (0 .. $#bodies) {
		Plugins::PlayHLS::HLSPLAY::_parsePL($bodies[$i], {}, $s, 'https://h/a/b/pl.m3u8?x=1', $start);
		my $refetch = defined ${*$s}{_pl_refetch} ? sprintf('%.0f', ${*$s}{_pl_refetch} - time()) : 'undef';
		printf "%s#%d played=%s seq=%s noupdate=%s close=%s duration=%s refetch_in=%s gets=%s\n", $name, $i, ${*$s}{_played}, ${*$s}{_media_sequence_no},
			${*$s}{_pl_noupdate}, ${*$s}{_close} // 0, ${*$s}{song}{d} // 'undef', $refetch, join(',', @GETS);
		print "  [", join(' ', map { ($_->{chunknum} // 'undef') . "|$_->{url}|$_->{len}" } @{${*$s}{_chunks}}), "]\n";
		${*$s}{_played} = ${*$s}{_chunks}[0]{chunknum} // 0 if $i == 0 && @{${*$s}{_chunks}};   # pretend first chunk played
	}
}
my $pdt = '#EXT-X-PROGRAM-DATE-TIME:2026-12-16T08:30:00Z';
my $live = sub { my ($seq, $n, %o) = @_; join "\n", '#EXTM3U', ($o{noseq} ? () : "#EXT-X-MEDIA-SEQUENCE:$seq"), '#EXT-X-TARGETDURATION:7',
	($o{pdthead} ? $pdt : ()), (map { my $u = $o{abs} ? "http://cdn/x/s$_.ts" : "s$_.ts";
		($o{pdtbefore} ? $pdt : ()), "#EXTINF:6.82667, no desc", ($o{pdtbetween} ? $pdt : ()), $u } $seq .. $seq + $n - 1), ($o{end} ? '#EXT-X-ENDLIST' : ()), '' };
run('dr-style',        0, $live->(100, 5, pdthead => 1), $live->(101, 5, pdthead => 1), $live->(103, 5, pdthead => 1));
run('pdt-per-seg',     0, $live->(100, 5, pdtbefore => 1), $live->(102, 5, pdtbefore => 1));
run('pdt-between',     0, $live->(100, 5, pdtbetween => 1, abs => 1), $live->(101, 5, pdtbetween => 1, abs => 1));
run('no-pdt',          0, $live->(100, 4), $live->(101, 4));
run('no-seq',          0, $live->(0, 5, noseq => 1), $live->(0, 6, noseq => 1));
run('seq-zero',        0, $live->(0, 3), $live->(1, 3));
run('short-live',      0, $live->(7, 2));
run('vod',             0, $live->(0, 6, end => 1));
run('vod-start',      15, $live->(0, 6, end => 1));
run('backwards-seq',   0, $live->(200, 3), $live->(150, 3));
run('empty',           0, "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:5\n");
run('bad',             0, "garbage\n");
run('titles-with-comma',0, "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:1\n#EXTINF:10,Artist, Title\na.ts\n#EXTINF:10.5,\nb.ts\n");
use FindBin;
run("real-$_", 0, slurp("$FindBin::Bin/real_$_.m3u8")) for qw(dr bbc rf);
