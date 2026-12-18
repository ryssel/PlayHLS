package Plugins::PlayHLS::HLSPLAY;

# HLS protocol handler
#
# (c) Triode, 2015, triode1@btinternet.com
#
# Released under GPLv2
#
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License
# as published by the Free Software Foundation; either version 2
# of the License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, write to the Free Software
# Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.

use strict;

use base qw(IO::Handle);

use Slim::Utils::Errno;
use Slim::Utils::Log;
use Slim::Utils::Prefs;

use MyAnyEvent::HTTPhls;
use Plugins::PlayHLS::HLSmpeg2;
use Plugins::PlayHLS::ScanHLS;
use Plugins::PlayHLS::SegmentUtils;
use Plugins::PlayHLS::m3u8Utils;

use URI;
use URI::Split;
use Time::Local ();

use Data::Dumper;

use bytes;

use constant PRE_FETCH         => 4; # number of chunks to prefetch
use constant REFETCH_INTERVAL  => 6; # Default 6 sec to refetch playlist if chunk size is unknown.
use constant HTTP_GET_TIMEOUT  => 30;
# Live streams: tolerate transient CDN errors (e.g. 404 on a segment or playlist) instead of closing the stream.
use constant PL_MAX_RETRIES    => 10; # consecutive failed playlist fetches before giving up
use constant PL_RETRY_DELAY    => 3;  # secs between playlist retries
use constant CHUNK_MAX_RETRIES => 3;  # attempts per segment before skipping it (live) or aborting (VOD)
use constant CHUNK_RETRY_DELAY => 1;  # secs between segment retries
use constant CHUNK_BACKUP_TIMEOUT => 10; # segment request timeout (secs) on a live stream the backup stream can take over
# Live streams with a redundant (backup) variant in the master playlist: a segment that cannot be fetched
# is rebuilt from the backup stream, aligned by EXT-X-PROGRAM-DATE-TIME and cut on AAC (ADTS) frame boundaries.
use constant BACKUP_POLL_INTERVAL => 60; # max secs between background fetches of the backup playlist (sharpens its timeline);
                                         # shorter for short playlists, so the reference segment is still there next time
use constant BACKUP_PL_MAX_AGE    => 2;  # reuse a backup playlist fetched less than this many secs ago
use constant BACKUP_TIMEOUT       => 5;  # HTTP timeout for backup playlist and segments (shorter when a deadline is closer)
use constant BACKUP_EMPTY_WAIT    => 3;  # a missing segment waits for the backup as long as the audio buffered ahead of it
                                         # lasts (less 2 s), but at least this long: with little or nothing buffered, a short
                                         # stall beats losing the whole segment (a backup round trip normally takes < 1 s)
use constant BACKUP_MAX_WAIT      => 20; # and at most this long
# When the normal media playlist itself fails, the backup stream carries playback: chunks after the last one of the
# normal playlist are made from backup segments (same chunk numbers, start times continued from the normal timeline),
# and the normal playlist is retried every PL_RETRY_DELAY. The stream is closed only if the backup fails too.
use constant FAILOVER_MAX_FAILS   => 3;  # chunks in a row the backup could not fill before it counts as failed too
use constant FAILOVER_WARN_EVERY  => 20; # while the backup plays, log the normal playlist retry at warn only every n-th time
use constant FAILOVER_EXTEND      => 2;  # secs between extensions of the chunk list from the backup (from sysread)
use constant FAILOVER_MAX_MAKE    => 20; # chunks made from the backup in one extension at most
use constant FAILOVER_GRACE       => 4;  # secs after the first playlist failure before chunks are made from the backup (one retry),
                                         # unless it failed again: a single failed fetch leaves the audio alone
use constant FAILOVER_LOW_SEGS    => 2;  # chunks are made from the backup only once the audio ahead is down to this many
                                         # segments, so a single failed playlist fetch does not bring in backup audio
use constant PL_BACKUP_TIMEOUT    => 10; # HTTP timeout of the live playlist when a backup is known, so a hanging request
use constant PL_FAILOVER_TIMEOUT  => 5;  # hands over to the backup in time; shorter still while the backup plays
use constant BACKUP_RETRY_DELAY   => 2;  # secs between attempts while the backup does not cover the segment yet
use constant BACKUP_CACHE_SIZE    => 6;  # backup segments kept (parsed) for reuse by neighbouring missing segments
use constant TL_DRIFT             => 1e-4; # allowed drift of media time against PDT wall clock (100 ppm), see _tlObserve
use constant IO_SELECT_FIXED => (Slim::Utils::Versions->compareVersions($::VERSION, '7.9.1') >= 0);

my $log = logger('plugin.playhls');

# Backup media playlist URL per primary media playlist URL, filled in by HLSPL when it parses a master playlist.
# Also kept in the plugin's prefs, so a stream resumed after an LMS restart (which does not read the master
# playlist again) still has its backup.
use constant BACKUP_SAVED_MAX => 50;   # media playlists remembered in prefs
my %backupFor;
my $prefs = preferences('plugin.playhls');

sub _plainUrl {
	my $url = shift;
	$url =~ s/^hlsplays/https/;
	$url =~ s/^hlsplay/http/;
	$url =~ s/\|$//;
	return $url;
}

sub setBackupUrl {
	my ($class, $primary, $backup) = @_;
	$primary = _plainUrl($primary);
	$backup  = _plainUrl($backup) if defined $backup;

	if (defined $backup) {
		$backupFor{$primary} = $backup;
	} else {
		delete $backupFor{$primary};
	}

	# remember it across restarts; write only when something changed
	my $saved = $prefs->get('backup_urls');
	$saved = {} unless ref $saved eq 'HASH';
	my $old = $saved->{$primary};
	return if (defined $backup ? ($old && $old->[0] eq $backup && time() - $old->[1] < 86400) : !$old);
	my %new = %$saved;
	if (defined $backup) {
		$new{$primary} = [ $backup, time() ];
		my @oldest = sort { $new{$a}[1] <=> $new{$b}[1] } keys %new;
		delete $new{shift @oldest} while keys %new > BACKUP_SAVED_MAX;
	} else {
		delete $new{$primary};
	}
	$prefs->set('backup_urls', \%new);
}

sub backupUrlFor {
	my ($class, $primary) = @_;
	$primary = _plainUrl($primary);
	return $backupFor{$primary} if exists $backupFor{$primary};
	my $saved = $prefs->get('backup_urls');
	return (ref $saved eq 'HASH' && ref $saved->{$primary} eq 'ARRAY') ? $saved->{$primary}[0] : undef;
}

Slim::Player::ProtocolHandlers->registerHandler('hlsplay', __PACKAGE__);
Slim::Player::ProtocolHandlers->registerHandler('hlsplays', __PACKAGE__);
Slim::Formats::Playlists->registerParser('hlspl', 'Plugins::PlayHLS::HLSPL');
Slim::Formats::Playlists->registerParser('m3um3u8', 'Plugins::PlayHLS::M3UM3U8');


my $useragentstring = Slim::Utils::Misc::userAgentString() ;

sub isRemote { 1 }

#  This is needed because other parts of LMS checks content by URL which is m3u8 both for master and media playlist and returns hlspl (HLS playlist type)

sub formatOverride {
	my ($class, $self) =@_;
	
	my $client  = $self->master();
	my $track   = $self->currentTrack();
	my $url     = $track->url;
	$log->info('Format returned '. $track->content_type . " for url $url");
 
 return $track->content_type ;
}

#  Need to scan the stream because technically HLS can be either AAC or MP3 althouygh inreality it seems to be always AAC.
#  However it help gets details of the codec and sample rate.

sub scanStream {
	my $class = shift;
	Plugins::PlayHLS::ScanHLS::FindFormat(@_);
}

sub scanUrl {
	my ($class, $url, $args) = @_;
	
	my @argskeys = keys %{$args};
	$log->info("scanURL called $url");

	my $song   = $args->{'song'};
	my $track  = $song->track;
	my $client = $args->{'client'};
	
	my $playlist = Slim::Schema::RemoteTrack->fetch($url, 1);
	$song->pluginData(baseUrl => $url);

	Slim::Utils::Scanner::Remote->scanURL($url, $args);
	
}
#  Currently not expected to be used - so if called log an error and returned an invalid type.
sub contentType {
	my $class = shift;
	$log->error("Contenttype called ");
	return 'xyz';
}
#
#  This should not be called - protocol Handler is deemed to be HTTP or HTTPS so bufferThreshold is done within the HTTP protocol handler.   Elsewhere in ScanHLS bitrate is "faked" to get "better" threshold.
#  However it can be called - I think when stream has already been played and so track/url is cached.
#

sub bufferThreshold { 
	my ( $class, $client, $url) = @_;
	
	my $song     = $client->playingSong();
	my $byterate  = $song->streambitrate() / 8;

	use constant BUFFER_SECONDS => (6 * 2);  #  Don't know chunk length at this time so pick 6 secs - minimum is typically 6 secs. Aim to have 2 times chunk ready before playing
	
	my $bufferThreshold =  int( ($byterate * BUFFER_SECONDS) / 1000);  # Threshold is in kilobytes - so number of bytes divided by 1000
			
	# Max threshold is 255
	$bufferThreshold = 255 if $bufferThreshold > 255;
	$bufferThreshold = 100 if ($song->streambitrate() > 128000);
	
	$log->info ('Bitrate:'. $song->streambitrate(). " Threshold $bufferThreshold  url $url");

	return $bufferThreshold	;
}


sub new {
	my $class  = shift;
	my $args   = shift;

	my $client = $args->{'client'} ;
	my $song   = $args->{'song'};
	my $url    = ($song->can('streamUrl') ? $song->streamUrl : $song->{'streamUrl'}) || $args->{'url'};

	$log->info(" New HLSPLAY url= $url");
	
	
	my $playlist = $client->currentPlaylist();
	$log->info("Dump of playlist ". Dumper($playlist));

	$url =~ s/^hlsplays/https/;
	$url =~ s/^hlsplay/http/;
	$url =~ s/\|$//;

	my $self = $class->SUPER::new;

	my $hls_details = $client->pluginData('hls_scandata');

	${*$self}{'song'}         = $song;
	${*$self}{'_chunks'}      = [];
	${*$self}{'_pl_noupdate'} = 0;
	${*$self}{'_played'}      = 0;

	${*$self}{'_hls_content'}             = $hls_details->{'content'};
	${*$self}{'_hls_transport'}           = $hls_details->{'transport'};
	${*$self}{'_hls_mpeg2_audio_pid'}     = $hls_details->{'mpeg2_audio_pid'};
	${*$self}{'_hls_mpeg2_audio_type'}    = $hls_details->{'mpeg2_audio_type'};
	${*$self}{'_hls_mpeg2_metadata_pid'}  = $hls_details->{'mpeg2_metadata_pid'};
	
	${*$self}{'_media_sequence_no'} = 0;
	${*$self}{'_tl'} = {};   # timeline of this stream, see _tlObserve

	my $backup = __PACKAGE__->backupUrlFor($url);
	$log->info($backup ? "Backup stream available: $backup" : "No backup stream known for $url");
	if ($backup) {
		${*$self}{'_bk'} = {
			'url'       => $backup,
			'tl'        => {},
			'segs'      => [],
			'cache'     => {},
			'cacheq'    => [],
			'waiters'   => [],
			'next_poll' => Time::HiRes::time() + 5,
		};
	}

	$song->pluginData('hls_content'  , $hls_details->{'content'});
	$song->pluginData('hls_transport', $hls_details->{'transport'});

	$log->info(' HLS content '. ${*$self}{'_hls_content'} .  'transport '. ${*$self}{'_hls_transport'} );

	# HLS Listen Again streaming requires cookies, otherwise '403' error
	# Curiously, HLS Live Streaming does not need cookies
	${*$self}{'_cookies'}    = {};
	$self->_fetchPL($url, 0);

	return $self;
}

 sub getMetadataFor {
	my $class  = shift;
	my $client = shift;
	my $url    = shift;

	if ($client && (my $song = $client->currentSongForUrl($url))) {
		
		my $bitrate = $song->streambitrate();
		if (!defined($bitrate) || $bitrate eq 0 ) {   # Shouldn't happen but just to be safe
			$log->info(" Streambitrate is zero or not defined ");
			$bitrate = 128000 ;	
		}
		my $decodeBufferdelay = $client->bufferFullness() / ( int($bitrate / 8) );
		my $outputBufferdelay = $client->outputBufferFullness() / (48000 * 8);
		
		if ( ($outputBufferdelay <= 2.0) && ($decodeBufferdelay <= 2.0) ) {
			$log->info(sprintf ("Player Buffer nearly empty:  Decode %7d (%5.2f)  output fullness %5d (%5.2f)  bitrate: %6d", $client->outputBufferFullness() , $outputBufferdelay, $client->bufferFullness() ,$decodeBufferdelay, $bitrate)) ;		
		}
		my $tagshash  = $song->pluginData('id3hash');
		my $title    = $tagshash->{'TIT2'}{'TEXT_description'};
		my $artist   = $tagshash->{'TPE1'}{'TEXT_description'};
		my $wxxx     = $tagshash->{'WXXX'}{'WXXX_value'};
		my $txxx     = $tagshash->{'TXXX'}{'TXXX_value'};

		$artist =~ s/\0$//; # get rid of null termination if any
		$title  =~ s/\0$//; # get rid of null termination if any

		$artist = undef if ($artist =~ /^ *$/) ; # Make undef if 0 or more spaces
		$title  = undef if ($title  =~ /^ *$/) ; # Make undef if 0 or more spaces

		my %wxxx_params = map { $_ =~ /(.*?)=(.*)/; $1 => $2; } split(/ /, $wxxx);
		my $icon;
		if ( ( defined($wxxx_params{'amgArtworkURL'}) )) {
			($icon) = $wxxx_params{'amgArtworkURL'} =~ /"([^"]*)"/;  # Get rid of leading and trailing quotes			
			$icon = undef unless ($icon =~ m/^(http|https):\/\//i ) ;
		};
		
		my $track = Slim::Schema::RemoteTrack->fetch($url);		
#		$log->info( sprintf (' Track title >>%s<<  bitrate Track/string  %d / %d  content %s hls content %s hls transport %s' ,
#					$track->title , $track->bitrate, $client->streamingSong()->streambitrate(),  ($track && $track->content_type) ,
#					$song->pluginData('hls_content') ,	$song->pluginData('hls_transport') ) );
		
		$icon = $song->pluginData('hls_coverurl') if (!defined($icon));

		my %metadata = ();
		$metadata{'title'}  = $title  || ($track && $track->title) ;
		$metadata{'artist'} = $artist if defined ($artist); 
		$metadata{'icon'}   = $icon   if defined ($icon); 
		$metadata{'cover'}  = $icon   if defined ($icon); 
		$metadata{'type'}   = ($track && $track->content_type) . ' (HLS)';
		return \%metadata; 
	} else {
	 $log->error(" No client or current song $client $song"); 	
	};
}


sub _make_BaseUrl {

	my $mpdurl  = shift;
	my $baseurl = shift;
	
	if ($baseurl =~ /^http:\/\//) {
	  return $baseurl;
	}

	if ($baseurl =~ /^https:\/\//) {
	  return $baseurl;
	}
	  
	my $url = URI->new_abs($baseurl,$mpdurl);
	return $url->canonical->as_string;
}

use constant HLS_FETCHDELAY_WARNING       => 3000; #   3 secs "Normal" acceptable delay
use constant HLS_FETCHDELAY_WARNING_DEBUG =>  800; # 800msecs - when debug logging - log more slow messages
use constant HLS_PERSISTENT_TIMEOUT => 20;
use constant HTTP_GET_TIMEOUT       => 30;

sub _fetchPL {
	my $self = shift;
	my $url  = shift;
	
	my $start = 0;
	my $old_refetch = ${*$self}{'_pl_refetch'} ;

	${*$self}{'_pl_prevrefetch'} = ${*$self}{'_pl_oldrefetch'};
	${*$self}{'_pl_oldrefetch'} = $old_refetch;
	${*$self}{'_pl_refetch'} = undef;	
	

# Save guard object so that timer etc get cancelled if stream is stopped when ${*$self} object is destroyed.	
	${*$self}{'_pl_hlsfetch'} = http_request (	GET => $url,
					headers => { 'User-Agent' => $useragentstring, 'Cache-Control' => 'no-cache', 'Pragma' => 'no-cache' } ,
					
					timeout => $self->_failoverPossible
					           ? (${*$self}{'_fo'} ? PL_FAILOVER_TIMEOUT : PL_BACKUP_TIMEOUT) : HTTP_GET_TIMEOUT,
					cookie_jar => ${*$self}{'_cookies'},

					sub {
							my ($body, $hdr) = @_;
							if ($hdr->{'Status'} eq '200') {
								${*$self}{'_pl_failcount'} = 0;
								${*$self}{'_pl_597'} = 0;
								_parsePL($body, $hdr, $self, $url, $start, $old_refetch);
							} elsif ( $hdr->{'Status'} == 597   # Error try again quickly  - 597 is broken pipe - faked error due to HTTP 1.1.
							          # but when the backup stream can take over, a second 597 in a row (body stalled or cut) counts as a failure
							          && !($self->_failoverPossible && ++${*$self}{'_pl_597'} > 1) ) {
                                    $log->error("Error -  Fetch HLS error HTTP status = ". $hdr->{'Status'} . " Reason: ". $hdr->{'Reason'});
                            		${*$self}{'_pl_refetch'} = time() + 0.5;
                                    ${*$self}{'_pl_url'}     = $url;
							} else {
								my $err = "HTTP status = ". $hdr->{'Status'} . " Reason: ". $hdr->{'Reason'};
								my ($n, $backup) = (0, 0);
								if (!${*$self}{'_pl_noupdate'}) {
									$n = ++${*$self}{'_pl_failcount'};
									$backup = $self->_playlistFailover($err);   # 1 while the backup stream carries playback
								}
								if ( !${*$self}{'_pl_noupdate'} && ($n <= PL_MAX_RETRIES || $backup) ) {
									# Live stream - transient error, keep playing from buffered chunks (and from the backup stream,
									# if there is one) and retry the playlist
									if ($n <= PL_MAX_RETRIES) {
										$log->warn("Retry $n/" . PL_MAX_RETRIES . " in " . PL_RETRY_DELAY . "s - Fetch HLS error $err"
											. (${*$self}{'_fo'} ? " - playing from the backup stream" : ""));
									} elsif ($n % FAILOVER_WARN_EVERY == 0) {
										$log->warn("Normal playlist still failing after $n attempts ($err) - playing from the backup stream");
									}
									${*$self}{'_pl_refetch'} = time() + PL_RETRY_DELAY;
									${*$self}{'_pl_url'}     = $url;
								} else {
									$log->error("Closing stream - Fetch HLS error $err" . (${*$self}{'_fo'} ? " - the backup stream failed too" : ""));
									${*$self}{'_pl_refetch'} = time() + REFETCH_INTERVAL;
									${*$self}{'_pl_url'}  = $url;
									${*$self}{'_pl_hlsfetch'} = undef;
									$self->close;
								}
							}
					}
				);
}


sub _parsePL {
	
	my ($body, $hdr, $self, $url, $start, $refetch) = @_;

#   Check if playlist is zipped. 
    $body  = Plugins::PlayHLS::m3u8Utils::test_unzip_m3u8 ( $body );

	my $is_debug = $log->is_debug;
	$is_debug && $log->debug("got: $url start: $start  refetch=$refetch");
	$log->debug("Playlist \n\n". $body . "\n\n");
	
    my @lines =  Plugins::PlayHLS::m3u8Utils::tidym3u8body($body);

	my $line1 = shift @lines;
	if ($line1 !~ /#EXTM3U/) {
		$log->warn("bad m3u file: $url");
        $log->error("Bad 3mu file contents\n$body");
		$self->close;
		return;
	}

	my $lastint;
	my @chunks = ();

	my $notendlist = 1;

#	$log->debug('Number of lines '. $#lines . "\n". Dumper(\@lines));

	my $pl = _parseSegments(\@lines, $url);

	if (defined(my $seq = $pl->{'media_sequence'})) {
		$log->is_info && $log->info("#EXT-X-MEDIA-SEQUENCE: $seq");
		$log->error(" Broken media sequence - Number found $seq   Previous: ". ${*$self}{'_media_sequence_no'}) if ($seq < ${*$self}{'_media_sequence_no'});
		$pl->{'seq_down'} = 1 if $seq < ${*$self}{'_media_sequence_no'};
		${*$self}{'_media_sequence_no'} = $seq;
	}

	if ($pl->{'endlist'}) {
		$is_debug && $log->debug("#EXT-X-ENDLIST");
		${*$self}{'_pl_noupdate'} = 1;
		$notendlist = 0;
	}

	my $duration = $pl->{'duration'};
	my $chunknum = $pl->{'next_chunknum'};

	for my $seg (@{$pl->{'segments'}}) {
		$lastint = $seg->{'len'};
		if ($seg->{'chunknum'} > ${*$self}{'_played'} && (!$start || !defined($seg->{'cum'}) || $seg->{'cum'} > $start)) {
			push @chunks, { url => $seg->{'url'}, chunknum => $seg->{'chunknum'}, len => $seg->{'len'} };
		}
	}

	# Live stream: keep the timeline used to line up a backup stream with this one
	if ($notendlist) {
		_tlObserve(${*$self}{'_tl'}, $pl->{'segments'});
		$_->{'t'} = _tlTime(${*$self}{'_tl'}, $_->{'chunknum'}) for @chunks;

		# where the stream continues after this playlist, in case the backup stream has to carry it
		# (an empty playlist says nothing new; segment lengths must be positive, or chunks could not be spaced)
		if (my $lastseg = $pl->{'segments'}[-1]) {
			my $lastt = _tlTime(${*$self}{'_tl'}, $lastseg->{'chunknum'});
			my $len   = $pl->{'duration'} / scalar @{$pl->{'segments'}};
			if (defined $lastt && $len > 0 && $lastseg->{'len'} > 0) {
				# how far a segment length strays from the average: bounds how far chunks made at the average drift
				my $dev = 0;
				for (@{$pl->{'segments'}}) { my $e = abs($_->{'len'} - $len); $dev = $e if $e > $dev }
				${*$self}{'_pl_end'} = { 'chunknum' => $lastseg->{'chunknum'} + 1, 't' => $lastt + $lastseg->{'len'}, 'len' => $len, 'dev' => $dev };
			} else {
				delete ${*$self}{'_pl_end'};
			}
		}

	}
	delete ${*$self}{'_fo_refused'};
	if (${*$self}{'_fo'}) {
		# our chunks were renumbered to the normal stream's new numbering: pick its new chunks again
		if ($self->_failoverCheck($pl)) {
			@chunks = map { { 'url' => $_->{'url'}, 'chunknum' => $_->{'chunknum'}, 'len' => $_->{'len'},
			                  't' => _tlTime(${*$self}{'_tl'}, $_->{'chunknum'}) } }
			          grep { $_->{'chunknum'} > ${*$self}{'_played'} } @{$pl->{'segments'}};
		}
	}
	# the first normal chunk after the backup audio was not in the playlist yet when the failover ended:
	# check its timing once it is listed
	if (my $j = ${*$self}{'_fo_junction'}) {
		if ($pl->{'endlist'} || ${*$self}{'_played'} >= $j->[0]) {
			delete ${*$self}{'_fo_junction'};
		} elsif (defined(my $st = _tlTime(${*$self}{'_tl'}, $j->[0]))) {
			delete ${*$self}{'_fo_junction'};
			my $skip = $self->_junctionOverlap($st - $j->[1], $j->[2]);
			${*$self}{'_fo_skip'} = [ $j->[0], $skip ] if $skip;
		}
	}
	# the first normal chunk after the backup starts a little early: drop the overlap when it is played
	if (my $skip = delete ${*$self}{'_fo_skip'}) {
		@$_{'skip', 'junction'} = ($skip->[1], 1) for grep { $_->{'chunknum'} == $skip->[0] } @chunks;
	}

# On first Playlist (i.e. _played = 0 ) and not a live stream (i.e. no ENDLIST tag) - as per IETF Spec. shorten to last 3 segments in playlist if more than 3 segments in the playlist
# This means start playing near to realtime rather than perhaps 30 mins earlier - possibility for later implementation of "skip back"
	# (only the very first playlist: a renumbering after an encoder restart can bring _played back to 0)
	if ( (${*$self}{'_played'} == 0 ) && !${*$self}{'_pl_started'} && $notendlist && (scalar (@chunks) > 3))  {
		@chunks = splice @chunks, -3 , 3;
	} 
	${*$self}{'_pl_started'} = 1 if @chunks;   # an empty first playlist does not count

	$log->info("Playlist No: $chunknum  Url: $url , refetch=" . ${*$self}{'_pl_oldrefetch'} . ' interval: '.  (${*$self}{'_pl_oldrefetch'} - ${*$self}{'_pl_prevrefetch'}) )  ;

	if (${*$self}{'_pl_noupdate'} && $duration) {
		${*$self}{'song'}->duration($duration);
	}

	if ($log->is_info) {
		$log->info(sub { "existing chunks: [" . join(",", map { $_->{'chunknum'} } @{${*$self}{'_chunks'}}) . "]" });
		$log->info(sub { "new chunks: [" . join(",", map { $_->{'chunknum'} } @chunks) . "]" });
	}

	$AnyEvent::HTTP::PERSISTENT_TIMEOUT = HLS_PERSISTENT_TIMEOUT;

	if (scalar @chunks) {

		if (scalar @{${*$self}{'_chunks'}} > 0) {
			
			# only add on chunks which and more recent than existing chunk list
			for my $new (@chunks) {
				if ($new->{'chunknum'} > ${*$self}{'_chunks'}->[-1]->{'chunknum'}) {
					push @{${*$self}{'_chunks'}}, $new;
				};
			}

			if ($log->is_info) {
				$log->info("merged chunklist now " . scalar @{${*$self}{'_chunks'}} . " chunks");
				$log->info(sub { "chunks: [" . join(",", map { $_->{'chunknum'} } @{${*$self}{'_chunks'}}) . "]" });
			}

		} else {

			# new chunklist - fetch initial chunks
			${*$self}{'_chunks'} = \@chunks;

			$is_debug && $log->debug("new chunklist " . scalar @chunks . " chunks");

			for my $i(0 .. PRE_FETCH) {
				$self->_fetchChunk($chunks[$i]) if $chunks[$i];
			}
			my $client = ${*$self}{'song'}->owner->master ;
			$client->currentPlaylistUpdateTime(Time::HiRes::time());
		}
	}

	if (!${*$self}{'_pl_noupdate'}) {
		my $refresh_int = $lastint - 3 ;          # Make playlist refetch around chunk length but less 3 sec becuase timeout is driven off sysread which is a bit but simpler to manage/cancel than a Timer
		$refresh_int = 1 if ($refresh_int <= 0 ); # Make sure at least 1 sec interval in case segments are just 3 secs usually with only 3 segments so buffer can empty.
		${*$self}{'_pl_refetch'} = time() + $refresh_int ; 
		${*$self}{'_pl_url'}     = $url;
		$log->debug(" Refetch time scheduled for " . ${*$self}{'_pl_refetch'} . "now =". time(). " refresh int= $refresh_int");
	} 
	
}
#
# Parse an EXT-X-PROGRAM-DATE-TIME value (ISO 8601). Returns (epoch secs, resolution in secs) or an empty list.
# The resolution is 1 for whole seconds, 0.001 for milliseconds etc.
#
sub _parsePDT {
	my $s = shift;
	my ($y, $mo, $d, $h, $mi, $sec, $frac, $tz) =
		$s =~ /^(\d{4})-(\d\d)-(\d\d)[Tt ](\d\d):(\d\d):(\d\d)([.,]\d+)?(Z|z|[+-]\d\d(?::?\d\d)?)?$/ or return;
	my $t = eval { Time::Local::timegm($sec, $mi, $h, $d, $mo - 1, $y) };
	return unless defined $t;
	my $q = 1;
	if (defined $frac) {
		$frac =~ s/,/./;
		$t += $frac;
		$q  = 10 ** -(length($frac) - 1);
	}
	if (defined $tz && $tz =~ /^([+-])(\d\d):?(\d\d)?$/) {
		my $offset = $2 * 3600 + ($3 || 0) * 60;
		$t -= ($1 eq '+') ? $offset : -$offset;
	}
	return ($t, $q);
}

#
# Parse the lines of a media playlist (after #EXTM3U). Returns a hash:
#   media_sequence  EXT-X-MEDIA-SEQUENCE, undef if absent
#   endlist         1 if EXT-X-ENDLIST is present
#   duration        sum of all EXTINF
#   next_chunknum   chunknum after the last segment
#   segments        [ { url, chunknum, len, lenq, cum, pdt, pdtq } ] in playlist order, where
#                   chunknum = media sequence + 1 + index (never zero; iHeart stations start with zero),
#                   lenq     = rounding of the EXTINF value (half its last digit),
#                   cum      = sum of EXTINF up to and including this segment,
#                   pdt/pdtq = start time: the last EXT-X-PROGRAM-DATE-TIME plus the EXTINF values since, and that
#                              tag's resolution; undef without a tag,
#                   tag/tagq = this segment's own EXT-X-PROGRAM-DATE-TIME and its resolution, if it has one.
#                   A tag that agrees with the running time (within its resolution) does not restart it, so on
#                   streams with a rounded tag on every segment the start times stay evenly spaced and each tag
#                   is one more observation for the timeline. A tag that jumps (discontinuity) restarts it.
#
sub _parseSegments {
	my ($lines, $url) = @_;

	my %pl = ('segments' => [], 'duration' => 0);
	my ($chunknum, $pdt, $pdtq, $tag, $tagq);

	while (@$lines) {
		my $line = shift @$lines;

		if ($line =~ /#EXT-X-MEDIA-SEQUENCE:(\d+)/) {
			$pl{'media_sequence'} = $1;
			$chunknum = $1 + 1;
			next;
		}

		$pl{'endlist'} = 1 if ($line =~ /#EXT-X-ENDLIST/);

		if ($line =~ /^#EXT-X-PROGRAM-DATE-TIME:\s*(\S+)/) {
			($tag, $tagq) = _parsePDT($1);
			next;
		}

		if ($line =~ /#EXTINF:(.*),/) {
			my $len = $1;
			$len = REFETCH_INTERVAL unless defined($len); # set default value if chunk length not given
			# rounding of the EXTINF value: half its last digit
			my $lenq = ($len =~ /^\s*\d*\.(\d+)/) ? 0.5 * 10 ** -length($1) : 0.5;
			$pl{'duration'} += $len;

			my $chunkurl = shift @$lines;
			if ($chunkurl =~ /^#EXT-X-PROGRAM-DATE-TIME:\s*(\S+)/) {
				($tag, $tagq) = _parsePDT($1);
				$chunkurl = shift @$lines;
			}
			if (defined $tag && (!defined $pdt || abs($tag - $pdt) > $tagq + 0.25)) {
				($pdt, $pdtq) = ($tag, $tagq);
			}
			$log->error("Unexpected HLS directive: $chunkurl") if ($chunkurl =~ /^#EXT-X-/);

			if ($chunkurl !~ /^http:|https:/) {
				# relative url
				$chunkurl = URI->new_abs($chunkurl, $url)->canonical->as_string;
			}

			push @{$pl{'segments'}}, { 'url' => $chunkurl, 'chunknum' => $chunknum, 'len' => $len,
			                           'cum' => $pl{'duration'}, 'pdt' => $pdt, 'pdtq' => $pdtq, 'lenq' => $lenq,
			                           'tag' => $tag, 'tagq' => $tagq };
			$pdt += $len if defined $pdt;
			undef $tag;
			$chunknum++;
		}
	}
	$pl{'next_chunknum'} = $chunknum;
	return \%pl;
}

#
# Timeline of a live stream, from EXT-X-PROGRAM-DATE-TIME.
#
# PDT is often given in whole seconds, so a tag only says that its segment starts somewhere in
# [pdt, pdt + resolution). Each tag (each refetch, and on some streams each segment) gives such an interval
# for the reference segment with a different rounding, so their intersection narrows down to well under the
# resolution within minutes. The midpoint of the interval is used as the estimate. Its bias (half the interval
# for truncated times, none for rounded ones) is the same for two streams from the same kind of encoder and
# cancels out when one is lined up with the other.
#
# The reference is always the newest segment, so it stays in the playlist window. Offsets between segments
# come from EXTINF values. Within one playlist they are taken as exact: their rounding is the same at every
# refetch, so it shifts all observations alike. An interval carried over from an earlier reference is widened
# by the EXTINF rounding in between and by possible drift of media time against the PDT wall clock, otherwise
# a narrow interval would soon miss the next observation and restart.
#
# $tl = { ref => chunknum, lo, hi, n, start => { chunknum => start time from the latest playlist } }
#
sub _tlObserve {
	my ($tl, $segments) = @_;

	my (%start, %lenq, @tagged);
	my $last;
	my $acc = 0;
	for my $seg (@$segments) {
		next unless defined $seg->{'pdt'} && defined $seg->{'chunknum'};
		$start{$seg->{'chunknum'}} = $seg->{'pdt'};
		$lenq{$seg->{'chunknum'}}  = $acc;      # EXTINF rounding accumulated before this segment
		$acc += $seg->{'lenq'} // 0;
		push @tagged, $seg if defined $seg->{'tag'};
		$last = $seg;
	}
	return unless $last;
	my $refnum = $last->{'chunknum'};

	# Interval for the reference from this playlist's tags
	my ($lo, $hi);
	for my $seg (@tagged) {
		my $d     = $start{$refnum} - $start{$seg->{'chunknum'}};
		my ($l, $h) = ($seg->{'tag'} + $d, $seg->{'tag'} + $seg->{'tagq'} + $d);
		if (defined $lo && $l < $hi && $h > $lo) {
			$lo = $l if $l > $lo;
			$hi = $h if $h < $hi;
		} else {
			($lo, $hi) = ($l, $h);   # first tag, or tags that disagree: the later one wins
		}
	}
	return unless defined $lo;

	# Combine with what earlier playlists said, moved to the new reference
	my $old = $tl->{'ref'};
	if (defined $old && exists $start{$old}) {
		my $d     = $start{$refnum} - $start{$old};
		my $slack = $lenq{$refnum} - $lenq{$old} + abs($d) * TL_DRIFT;
		my ($l, $h) = ($tl->{'lo'} + $d - $slack, $tl->{'hi'} + $d + $slack);
		if ($l < $hi && $h > $lo) {
			$lo = $l if $l > $lo;
			$hi = $h if $h < $hi;
			$tl->{'n'}++;
		} else {
			$log->info(sprintf("Timeline jumped (new [%.3f, %.3f) outside [%.3f, %.3f)) - starting again", $lo, $hi, $l, $h));
			$tl->{'n'} = 1;
		}
	} else {
		$tl->{'n'} = 1;
	}

	@$tl{'lo', 'hi', 'ref', 'start'} = ($lo, $hi, $refnum, \%start);
}

# Estimated start time of a segment that is in the latest playlist, undef if unknown
sub _tlTime {
	my ($tl, $chunknum) = @_;
	return unless defined $tl->{'ref'} && defined $chunknum && exists $tl->{'start'}{$chunknum};
	return ($tl->{'lo'} + $tl->{'hi'}) / 2 + $tl->{'start'}{$chunknum} - $tl->{'start'}{$tl->{'ref'}};
}

# Uncertainty (+/- secs) of a timeline
sub _tlError {
	my $tl = shift;
	return defined $tl->{'ref'} ? ($tl->{'hi'} - $tl->{'lo'}) / 2 : undef;
}

#
# ADTS (AAC) frames. Returns undef unless the data is a clean run of ADTS frames, otherwise
# { key => "profile/sampling index/channels", rate => Hz, frames => [ [pos, len, samples], ... ] }
#
my @adtsRates = (96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350);

sub _adtsFrames {
	my $dataref = shift;
	return unless $dataref && defined $$dataref;

	my $size = length($$dataref);
	my $pos  = 0;
	my ($key, $rate, @frames);

	while ($pos + 7 <= $size) {
		my ($b0, $b1, $b2, $b3, $b4, $b5, $b6) = unpack('C7', substr($$dataref, $pos, 7));
		return unless $b0 == 0xFF && ($b1 & 0xF6) == 0xF0;   # syncword, layer 0

		my $len = (($b3 & 0x03) << 11) | ($b4 << 3) | (($b5 & 0xE0) >> 5);
		return unless $len >= 7 && $pos + $len <= $size;

		my $srIndex = ($b2 >> 2) & 0x0F;
		return unless $srIndex < @adtsRates;
		my $thiskey = join('/', $b2 >> 6, $srIndex, (($b2 & 0x01) << 2) | ($b3 >> 6));
		$key  //= $thiskey;
		$rate //= $adtsRates[$srIndex];
		return unless $thiskey eq $key;

		push @frames, [ $pos, $len, 1024 * (($b6 & 0x03) + 1) ];
		$pos += $len;
	}
	return unless @frames && $pos == $size;

	return { 'key' => $key, 'rate' => $rate, 'frames' => \@frames };
}

#
# Cut the ADTS frames covering [$t, $t + $len) out of backup segments.
# $parts = [ { start => secs, adts => \data, info => _adtsFrames result } ]
# Frames are timed from the start of their segment; a frame is taken if its midpoint lies in the interval,
# so the result is on the nearest frame boundaries. Returns (\data, time of the first frame, frame count, last frame end).
#
sub _cutADTS {
	my ($parts, $t, $len) = @_;

	my $out = '';
	my ($first, $count, $end) = (undef, 0, undef);

	for my $part (sort { $a->{'start'} <=> $b->{'start'} } @$parts) {
		my $info = $part->{'info'};
		my $ft   = $part->{'start'};
		for my $f (@{$info->{'frames'}}) {
			my $fd  = $f->[2] / $info->{'rate'};
			my $mid = $ft + $fd / 2;
			# skip frames already covered by the previous segment (overlap from timing errors)
			if ($mid >= $t && $mid < $t + $len && (!defined $end || $mid >= $end)) {
				$out  .= substr(${$part->{'adts'}}, $f->[0], $f->[1]);
				$first //= $ft;
				$count++;
				$end = $ft + $fd;
			}
			$ft += $fd;
		}
	}
	return (\$out, $first, $count, $end);
}

#
# New fetchChunk which uses AnyEvent::HTTP to use HTTP 1.1 persistent TCP connection.
#
sub _fetchChunk {
	my $self  = shift;
	my $chunk = shift;
	$log->debug("Fetching chunknum [ $chunk->{chunknum}] at url $chunk->{url}");

	if (my $url = $chunk->{'url'}) {

		$chunk->{'fetching'} = 1;
		$chunk->{'requesttime'} = Time::HiRes::time();
		
		$log->is_info && $log->info(" GET [$chunk->{chunknum}] on url >>$url<<");
		$chunk->{'requestobj'}  = http_request (	GET => $url,
						headers => { 'User-Agent' => $useragentstring },
						timeout => $self->_failoverPossible ? CHUNK_BACKUP_TIMEOUT : HTTP_GET_TIMEOUT,
						cookie_jar => ${*$self}{'_cookies'},
					sub {
							my ($body, $hdr) = @_;
							my $fetchtime = int((Time::HiRes::time() - $chunk->{'requesttime'}) *1000);
							
#							Status of 20x means HTTP request completed OK
							if ($hdr->{'Status'} =~ /20[01234]/ ) { 
								if ($log->is_debug && ($fetchtime > HLS_FETCHDELAY_WARNING_DEBUG)) {
									$log->debug("Chunk fetch status ". $hdr->{'Status'} . " Long chunk fetch time $fetchtime" );
								} elsif ($fetchtime > HLS_FETCHDELAY_WARNING ) {  # log a message for long fetch delay 
									$log->info("Chunk fetch status ". $hdr->{'Status'} . " Long chunk fetch time $fetchtime   ". ${*$self}{'chunkdelay'}   );
								};
								$log->info("Fetched [$chunk->{chunknum}] fetch time $fetchtime size " . length($body) . ' url '. $chunk->{'url'} );
								
								delete $chunk->{'fetching'};
								delete $chunk->{'requestobj'};
								$chunk->{'chunkref'} = \$body;
							} else {
								delete $chunk->{'fetching'};
								delete $chunk->{'requestobj'};
								my $status = $hdr->{'Status'};
								my $fatal  = ($status >= 400 && $status <= 511 && $status != 504);
								my $tries  = ++$chunk->{'failcount'};

								# a server that does not answer at all (timeout, connection error) is not retried when the
								# backup stream can fill the segment: the retries could take longer than the audio buffered
								my $hung = $status =~ /^59[56]$/ && $self->_failoverPossible;
								if (($tries < CHUNK_MAX_RETRIES && !$hung) || (!$fatal && ${*$self}{'_pl_noupdate'})) {
									# Retry after a short delay (VOD keeps the original unlimited retry for non-fatal errors)
									$log->warn("Retry $tries/" . CHUNK_MAX_RETRIES . " after error fetching [$chunk->{chunknum}] Status=$status Reason: ". $hdr->{'Reason'}. " Fetch time $fetchtime ms ");
									$chunk->{'retry_at'} = Time::HiRes::time() + CHUNK_RETRY_DELAY;
								} elsif (!${*$self}{'_pl_noupdate'}) {
									# Live stream - take the segment from the backup stream if there is one,
									# otherwise skip it (short audio gap) rather than stopping playback
									my $why = "after $tries attempts Status=$status Reason: ". $hdr->{'Reason'} . " URL: " . $hdr->{'URL'};
									my ($used, $nobackup) = $self->_useBackup($chunk);
									if ($used) {
										$log->warn(sprintf("Segment [%s] failed %s - trying backup stream (waits up to %.1f s)",
											$chunk->{'chunknum'}, $why, $chunk->{'bk_deadline'} - Time::HiRes::time()));
									} else {
										$log->error("Skipping segment [$chunk->{chunknum}] $why" . ($nobackup ? " - backup stream not used: $nobackup" : ""));
										$self->_skipChunk($chunk);
									}
								} else {
									$log->error("Aborting stream - fatal error fetching [$chunk->{chunknum}] Status=$status Reason: ". $hdr->{'Reason'}. " Fetch time $fetchtime ms ");
									$log->error("Failed URL: ".$hdr->{'URL'} );
									$self->close;
								}
							};
						}
			);
	}
}

#
# Drop a segment that could not be fetched from the live chunk list so playback continues with the next one.
#
sub _skipChunk {
	my $self  = shift;
	my $chunk = shift;
	my $chunks = ${*$self}{'_chunks'};

	@$chunks = grep { $_ != $chunk } @$chunks;
	if ($chunk->{'chunknum'} > ${*$self}{'_played'}) {
		${*$self}{'_played'}    = $chunk->{'chunknum'};
		${*$self}{'_played_bk'} = 0;   # no audio from it: what came before is not known to be backup audio
	}
}

#
# Backup stream.
#
# Start rebuilding a missing live segment from the backup stream. Returns (0, reason) if that is not possible
# (reason undef if there is no backup stream at all), so the caller skips the segment as before.
# Otherwise the chunk stays in the list marked 'fetching' until its audio is ready, and is skipped
# if the backup fails too. A deadline, from the audio buffered ahead of the chunk, keeps playback from
# stalling: when it passes, whatever part the backup covers is used, or the chunk is skipped.
#
sub _useBackup {
	my $self  = shift;
	my $chunk = shift;

	my $bk = ${*$self}{'_bk'};
	return (0, undef) unless $bk && !${*$self}{'_pl_noupdate'};
	return (0, 'the stream is not AAC in MPEG-TS') unless ${*$self}{'_hls_transport'} eq 'MPEG2TS-ADTS';
	return (0, 'no timing (EXT-X-PROGRAM-DATE-TIME) for this segment') unless defined $self->_chunkTime($chunk);

	my $deadline = $self->_backupDeadline($chunk);
	return (0, 'too little audio buffered to wait for it, and its last request failed') unless defined $deadline;

	$chunk->{'backup'}      = 1;
	$chunk->{'bk_tries'}    = 0;
	$chunk->{'bk_deadline'} = $deadline;
	$self->_backupAttempt($chunk);
	return (1);
}

#
# When a chunk waiting for the backup must be ready: from the audio the player can still get before it.
# That is what is left of the chunk being played, plus the chunks after it that are here or are themselves
# being filled from the backup. Playback cannot pass a chunk that is simply still missing.
# With little or nothing buffered it is still given BACKUP_EMPTY_WAIT: a short stall rather than a lost segment.
# But not for a missing normal segment when the backup's last request failed (within a minute): then undef
# (no time), and the chunk is skipped at once.
#
sub _backupDeadline {
	my ($self, $chunk) = @_;
	my $ahead = 0;
	for my $c (@{${*$self}{'_chunks'}}) {
		last if $c == $chunk;
		if ($c->{'chunkref'}) {
			my $size = length(${$c->{'chunkref'}} // '');
			$ahead += ($c->{'nextpos'} && $size) ? $c->{'len'} * (1 - $c->{'nextpos'} / $size) : $c->{'len'};
		} elsif ($c->{'backup'}) {
			$ahead += $c->{'len'};
		} else {
			last;
		}
	}
	my $wait = $ahead - 2;
	if ($wait < BACKUP_EMPTY_WAIT) {
		# a stall for the backup is only worth it while the backup works
		# (chunks made by the failover have no normal segment to fall back on, so they always try)
		my $bk = ${*$self}{'_bk'};
		return if $bk && !$chunk->{'synthetic'} && defined $bk->{'failed_at'}
			&& Time::HiRes::time() - $bk->{'failed_at'} < BACKUP_POLL_INTERVAL;
		$wait = BACKUP_EMPTY_WAIT;
	}
	$wait = BACKUP_MAX_WAIT if $wait > BACKUP_MAX_WAIT;
	return Time::HiRes::time() + $wait;
}

# Still waiting for the backup (not skipped or filled meanwhile)
sub _backupPending {
	my ($self, $chunk) = @_;
	return !${*$self}{'_close'} && $chunk->{'backup'} && !$chunk->{'chunkref'} && grep { $_ == $chunk } @{${*$self}{'_chunks'}};
}

# Start time of a chunk on this stream's timeline: from the latest playlist if it is still there
sub _chunkTime {
	my ($self, $chunk) = @_;
	# chunks made from the backup keep the time they were made with, so neighbouring ones join exactly
	return $chunk->{'t'} if $chunk->{'synthetic'};
	my $t = _tlTime(${*$self}{'_tl'}, $chunk->{'chunknum'});
	return defined $t ? $t : $chunk->{'t'};
}

sub _backupAttempt {
	my $self  = shift;
	my $chunk = shift;
	my $bk    = ${*$self}{'_bk'};

	# chunks made by the playlist failover get their deadline when they are first fetched
	$chunk->{'bk_deadline'} //= $self->_backupDeadline($chunk) // Time::HiRes::time();
	if (Time::HiRes::time() >= $chunk->{'bk_deadline'}) {
		$self->_backupFailed($chunk, 'deadline passed');
		return;
	}

	$chunk->{'fetching'} = 1;
	delete $chunk->{'retry_at'};
	my $tries = ++$chunk->{'bk_tries'};

	$self->_withBackupPL(BACKUP_PL_MAX_AGE, $chunk->{'bk_deadline'}, sub {
		my $ok = shift;
		return unless $self->_backupPending($chunk);
		my $now = Time::HiRes::time();
		my $canRetry = $now + BACKUP_RETRY_DELAY < $chunk->{'bk_deadline'};

		my $t   = $self->_chunkTime($chunk);
		my $len = $chunk->{'len'};
		my (@parts, $coverEnd);
		if ($ok && defined $t) {
			for my $seg (@{$bk->{'segs'}}) {
				my $st = _tlTime($bk->{'tl'}, $seg->{'chunknum'});
				next unless defined $st && $st < $t + $len && $st + $seg->{'len'} > $t;
				push @parts, { 'seg' => $seg, 'start' => $st };
				$coverEnd = $st + $seg->{'len'};
			}
		}

		# The backup may be a little behind - wait for the segment that covers the end, while there is time
		if ((!@parts || $coverEnd < $t + $len - 0.05) && $canRetry) {
			$log->info("Backup for [$chunk->{chunknum}]: " . ($ok ? scalar(@parts) . " segment(s), not covered to the end yet" : "no playlist")
				. sprintf(" - attempt %d, %.1f s left", $tries, $chunk->{'bk_deadline'} - $now));
			delete $chunk->{'fetching'};
			$chunk->{'retry_at'} = $now + BACKUP_RETRY_DELAY;
			return;
		}

		if (!@parts) {
			$self->_backupFailed($chunk, $ok ? 'no matching segment in backup playlist' : 'backup playlist could not be fetched');
			return;
		}
		# Segments found: fetch them even if the deadline has just passed; sysread drops the chunk
		# only if the player needs it before they arrive.

		$self->_fetchBackupSegments($chunk, \@parts, $t);
	});
}

sub _fetchBackupSegments {
	my ($self, $chunk, $parts, $t) = @_;
	my $bk = ${*$self}{'_bk'};

	my $pending = scalar @$parts;
	my $done = sub {
		return if --$pending > 0 || !$self->_backupPending($chunk);
		$self->_assembleBackup($chunk, [ grep { $_->{'adts'} } @$parts ], $t);
	};

	for my $part (@$parts) {
		my $url = $part->{'seg'}{'url'};
		if (my $cached = $bk->{'cache'}{$url}) {
			@$part{'adts', 'info'} = @$cached;
			$done->();
			next;
		}
		$self->_backupRequest($url, $chunk->{'bk_deadline'}, sub {
			my ($body, $hdr) = @_;
			if ($hdr->{'Status'} =~ /^20[01234]$/) { delete $bk->{'failed_at'} } elsif (!$hdr->{'cut_short'}) { $bk->{'failed_at'} = Time::HiRes::time() }
			if ($hdr->{'Status'} =~ /^20[01234]$/) {
				my $adts = Plugins::PlayHLS::HLSmpeg2::ParseMPEG2chunk($body, ${*$self}{'_hls_mpeg2_audio_pid'}, ${*$self}{'_hls_mpeg2_metadata_pid'});
				my $info = _adtsFrames($adts);
				if ($info) {
					@$part{'adts', 'info'} = ($adts, $info);
					$bk->{'cache'}{$url} = [ $adts, $info ];
					push @{$bk->{'cacheq'}}, $url;
					delete $bk->{'cache'}{shift @{$bk->{'cacheq'}}} while @{$bk->{'cacheq'}} > BACKUP_CACHE_SIZE;
				} else {
					$log->warn("Backup segment is not clean ADTS audio: $url");
				}
			} else {
				$log->warn("Backup segment fetch failed Status=" . $hdr->{'Status'} . " Reason: " . $hdr->{'Reason'} . " URL: $url");
			}
			$done->();
		});
	}
}

sub _assembleBackup {
	my ($self, $chunk, $parts, $t) = @_;
	my $bk  = ${*$self}{'_bk'};
	my $len = $chunk->{'len'};

	return $self->_backupFailed($chunk, 'no backup segment could be fetched') unless @$parts;

	my $key = $self->_streamAdtsKey;
	return $self->_backupFailed($chunk, 'audio format of the stream not known yet') unless defined $key;
	if (grep { $_->{'info'}{'key'} ne $key } @$parts) {
		return $self->_backupFailed($chunk, "backup audio format differs ($parts->[0]{info}{key}, stream $key)");
	}

	my ($data, $first, $count, $end) = _cutADTS($parts, $t, $len);
	return $self->_backupFailed($chunk, 'backup segments do not cover the missing time') unless $count;

	my $err = (_tlError(${*$self}{'_tl'}) || 0) + (_tlError($bk->{'tl'}) || 0);
	# while the backup carries playback (playlist failover) only the first segment is logged at warn
	my $fo = $chunk->{'synthetic'} && ${*$self}{'_fo'};
	my $level = ($fo && $fo->{'logged'}++) ? 'info' : 'warn';
	$log->$level(sprintf("Using backup stream for segment [%s] (offset %.2f s into backup segment [%s], %d frames = %.2f of %.2f s, timing +/- %.2f s)",
		$chunk->{'chunknum'}, $t - $parts->[0]{'start'}, $parts->[0]{'seg'}{'chunknum'}, $count, $end - $first, $len, $err));

	delete $chunk->{'fetching'};   # an overlap to drop ('skip') is dropped when the chunk is played
	$chunk->{'adts'}     = 1;  # already ADTS - sysread must not parse it as MPEG-TS
	$chunk->{'chunkref'} = $data;
	@{${*$self}{'_fo'}}{'fails', 'progress'} = (0, Time::HiRes::time()) if $chunk->{'synthetic'} && ${*$self}{'_fo'};
}

# Drop the ADTS frames of the first $secs seconds (frames whose midpoint lies before it); data unchanged if not ADTS
sub _dropLeadingAudio {
	my ($dataref, $secs) = @_;
	my $info = _adtsFrames($dataref) or return $dataref;
	my ($t, $pos) = (0, 0);
	for my $f (@{$info->{'frames'}}) {
		my $fd = $f->[2] / $info->{'rate'};
		last if $t + $fd / 2 >= $secs;
		$t  += $fd;
		$pos = $f->[0] + $f->[1];
	}
	my $rest = substr($$dataref, $pos);
	return \$rest;
}

# Audio format (ADTS profile/sampling/channels) of this stream: remembered from sysread, or taken from a fetched chunk
sub _streamAdtsKey {
	my $self = shift;
	return ${*$self}{'_adts_key'} if defined ${*$self}{'_adts_key'};
	for my $c (@{${*$self}{'_chunks'}}) {
		next unless $c->{'chunkref'} && !$c->{'backup'};
		my $adts = $c->{'adts'} ? $c->{'chunkref'}
			: Plugins::PlayHLS::HLSmpeg2::ParseMPEG2chunk(${$c->{'chunkref'}}, ${*$self}{'_hls_mpeg2_audio_pid'}, ${*$self}{'_hls_mpeg2_metadata_pid'});
		my $info = _adtsFrames($adts) or next;
		return ${*$self}{'_adts_key'} = $info->{'key'};
	}
	return;
}

sub _backupFailed {
	my ($self, $chunk, $why) = @_;
	return unless $self->_backupPending($chunk);
	if ($chunk->{'synthetic'} && $chunk->{'normal'}) {
		# made from the backup, but the normal playlist is back and lists it: fetch it from there instead
		$log->warn("Backup stream failed for segment [$chunk->{chunknum}] ($why) - fetching it from the normal stream");
		my $t0 = $chunk->{'t'};
		delete @$chunk{qw(synthetic backup bk_tries bk_deadline retry_at failcount fetching gap)};
		@$chunk{'url', 'len', 't'} = @{delete $chunk->{'normal'}};
		$self->_moveJunction($chunk, $t0);
		return;
	}
	$log->error("Skipping segment [$chunk->{chunknum}] - backup stream failed: $why");
	delete $chunk->{'fetching'};
	$self->_skipChunk($chunk);
	${*$self}{'_fo'}{'fails'}++ if $chunk->{'synthetic'} && ${*$self}{'_fo'};

	# later chunks waiting for the backup counted on this one being played first
	for my $c (@{${*$self}{'_chunks'}}) {
		next unless $c->{'backup'} && !$c->{'chunkref'} && defined $c->{'bk_deadline'};
		my $deadline = $self->_backupDeadline($c) // Time::HiRes::time();
		$c->{'bk_deadline'} = $deadline if $deadline < $c->{'bk_deadline'};
	}
}

# A chunk made from the backup is fetched from the normal stream after all (its backup failed at the switch back):
# the switch back now happens at this chunk. The timing correction made for the next chunk is undone, and an overlap
# with the backup audio before this one ($t0 = where it was to start) is dropped from it.
sub _moveJunction {
	my ($self, $chunk, $t0) = @_;
	my $num = $chunk->{'chunknum'};
	my ($prev) = grep { $_->{'chunknum'} == $num - 1 } @{${*$self}{'_chunks'}};
	my ($next) = grep { $_->{'chunknum'} == $num + 1 } @{${*$self}{'_chunks'}};
	# a correction still waiting for the next chunk to be listed was made for backup audio before it: gone too
	delete ${*$self}{'_fo_junction'} if ${*$self}{'_fo_junction'} && ${*$self}{'_fo_junction'}[0] == $num + 1;
	delete ${*$self}{'_fo_skip'}     if ${*$self}{'_fo_skip'}     && ${*$self}{'_fo_skip'}[0] == $num + 1;
	if ($next && $next->{'junction'}) {
		delete @$next{qw(skip junction)};
	} elsif ($next && $next->{'gap'} && $next->{'normal'} && !$next->{'chunkref'} && !$next->{'fetching'}) {
		delete @$next{qw(synthetic backup bk_tries bk_deadline retry_at failcount gap)};
		@$next{'url', 'len', 't'} = @{delete $next->{'normal'}};
	}
	# the overlap is with backup audio before this chunk: only if the chunk before it came from the backup
	my $afterBackup = $prev ? $prev->{'synthetic'}
		: (${*$self}{'_played'} == $num - 1 && ${*$self}{'_played_bk'});
	delete @$chunk{qw(skip junction)};
	return unless $afterBackup && defined $t0 && defined $chunk->{'t'};
	my $r = $chunk->{'t'} - $t0;
	if ($r < -$self->_junctionTol && -$r < $chunk->{'len'}) {
		$log->warn(sprintf("Switch back: normal stream starts %.2f s earlier than the backup audio - overlap dropped", -$r));
		@$chunk{'skip', 'junction'} = (-$r, 1);
	}
}

#
# Playlist failover.
#
# The normal media playlist failed (live stream). If a backup stream is known, it carries playback: chunks after
# the last one known are made from backup segments, with the normal stream's chunk numbers and start times
# continued from its timeline at the average segment length, as far as the backup covers. They are filled like
# missing segments (_backupAttempt). The normal playlist is retried as before; when it is back, chunks not
# fetched yet are taken from it again (_failoverCheck).
# Returns 1 while the backup stream carries playback (its playlist advances and its segments can be used),
# so the caller keeps retrying the normal playlist instead of closing the stream.
#
sub _playlistFailover {
	my ($self, $err) = @_;
	my $bk = ${*$self}{'_bk'} or return 0;

	if (!${*$self}{'_fo'}) {
		my $why = ${*$self}{'_hls_transport'} ne 'MPEG2TS-ADTS' ? 'the stream is not AAC in MPEG-TS'
			: !${*$self}{'_pl_end'} ? 'no usable timing (EXT-X-PROGRAM-DATE-TIME, segment lengths) in the normal playlist'
			: undef;
		if ($why) {
			$log->warn("Normal playlist failed ($err) - the backup stream cannot take over: $why") unless ${*$self}{'_fo_refused'}++;
			return 0;
		}
		my $now = Time::HiRes::time();
		delete ${*$self}{'_fo_junction'};   # from an earlier failover, no longer meaningful
		${*$self}{'_fo'} = { 'since' => $now, 'progress' => $now, 'made' => 0, 'fails' => 0, 'len' => ${*$self}{'_pl_end'}{'len'},
		                     'dev' => ${*$self}{'_pl_end'}{'dev'} // 0 };
		$log->warn("Normal playlist failed ($err) - continuing from the backup stream $bk->{url}");
	}

	$self->_extendFromBackup;
	return $self->_backupAlive;
}

# True when the backup stream could carry playback if the normal playlist failed: a live AAC-in-MPEG-TS stream with
# a backup and a timed normal playlist. Only then is the playlist given the shorter timeout and the stricter 597 rule.
sub _failoverPossible {
	my $self = shift;
	return 0 unless ${*$self}{'_bk'} && !${*$self}{'_pl_noupdate'};
	return 1 if ${*$self}{'_fo'};
	return (${*$self}{'_hls_transport'} eq 'MPEG2TS-ADTS' && ${*$self}{'_pl_end'}) ? 1 : 0;
}

# Largest timing difference (secs) at a switch back that the timelines' uncertainty explains; larger ones are corrected
sub _junctionTol {
	my $self = shift;
	return 0.25 + (_tlError(${*$self}{'_tl'}) // 0) + (${*$self}{'_bk'} ? (_tlError(${*$self}{'_bk'}{'tl'}) // 0) : 0);
}

sub _backupAlive {
	my $self = shift;
	my ($bk, $fo) = (${*$self}{'_bk'}, ${*$self}{'_fo'});
	return 0 unless $bk && $fo && $bk->{'advanced'} && $fo->{'fails'} < FAILOVER_MAX_FAILS;
	# the backup playlist advances, and chunks are being made or filled from it
	my $now = Time::HiRes::time();
	return ($now - $bk->{'advanced'} < PL_MAX_RETRIES * PL_RETRY_DELAY
	        && $now - $fo->{'progress'} < PL_MAX_RETRIES * PL_RETRY_DELAY) ? 1 : 0;
}

# Seconds of audio in the chunk list still to be played: the rest of the head chunk and all chunks after it
sub _audioAhead {
	my $self = shift;
	my $ahead = 0;
	for my $c (@{${*$self}{'_chunks'}}) {
		# a segment that failed, or has hung for a while, is no audio to count on
		next if !$c->{'chunkref'} && ($c->{'failcount'}
			|| ($c->{'fetching'} && $c->{'requesttime'} && Time::HiRes::time() - $c->{'requesttime'} > CHUNK_RETRY_DELAY + 2));
		my $size = $c->{'chunkref'} ? length(${$c->{'chunkref'}} // '') : 0;
		$ahead += ($c->{'nextpos'} && $size) ? $c->{'len'} * (1 - $c->{'nextpos'} / $size) : $c->{'len'};
	}
	return $ahead;
}

# Number and start time of the chunk that follows everything known (playlist, chunk list, played), and the length to use
# The candidates: end of the latest timed normal playlist, the last chunk in the list, the last chunk made.
sub _nextChunk {
	my $self = shift;
	my $fo  = ${*$self}{'_fo'} or return;
	my $len = $fo->{'len'};
	my ($num, $t);
	if (my $end = ${*$self}{'_pl_end'}) {
		($num, $t) = @$end{'chunknum', 't'};
	}
	my $last = ${*$self}{'_chunks'}[-1];
	if ($last && (!defined $num || $last->{'chunknum'} >= $num)) {
		my $lt = $self->_chunkTime($last);
		($num, $t) = ($last->{'chunknum'} + 1, $lt + $last->{'len'}) if defined $lt;
	}
	if ($fo->{'next'} && (!defined $num || $fo->{'next'}[0] > $num)) {
		($num, $t) = @{$fo->{'next'}};
	}
	return unless defined $num && $len > 0;
	while ($num <= ${*$self}{'_played'}) {   # everything made so far has been played already
		$num++;
		$t += $len;
	}
	return ($num, $t, $len);
}

sub _extendFromBackup {
	my $self = shift;
	my $bk = ${*$self}{'_bk'};
	return if $bk->{'extending'};
	$bk->{'extending'} = 1;

	$self->_withBackupPL(BACKUP_PL_MAX_AGE, undef, sub {
		my $ok = shift;
		delete $bk->{'extending'};
		my $fo = ${*$self}{'_fo'};
		return unless $ok && $fo && !${*$self}{'_close'};

		my ($num, $t, $len) = $self->_nextChunk or return;

		# a single failed fetch (the retry may still bring the normal playlist back), or enough audio ahead (normal
		# chunks still in the list): nothing to make yet, but that is not a failure
		my $early = Time::HiRes::time() - $fo->{'since'} < FAILOVER_GRACE && (${*$self}{'_pl_failcount'} // 0) < 2;
		if ($early || $self->_audioAhead > FAILOVER_LOW_SEGS * $len) {
			$fo->{'progress'} = Time::HiRes::time();
			return;
		}
		my $cover;
		for my $seg (@{$bk->{'segs'}}) {
			my $st = _tlTime($bk->{'tl'}, $seg->{'chunknum'});
			$cover = $st + $seg->{'len'} if defined $st && (!defined $cover || $st + $seg->{'len'} > $cover);
		}
		return unless defined $cover;

		my @new;
		while ($t + $len - 0.05 <= $cover && @new < FAILOVER_MAX_MAKE) {
			push @new, { 'chunknum' => $num++, 'len' => $len, 't' => $t, 'backup' => 1, 'synthetic' => 1, 'bk_tries' => 0 };
			$t += $len;
		}
		return unless @new;
		push @{${*$self}{'_chunks'}}, @new;
		$fo->{'made'} += @new;
		$fo->{'next'} = [ $num, $t ];
		$fo->{'progress'} = Time::HiRes::time();
		$log->is_info && $log->info("Made chunk(s) [" . join(",", map { $_->{'chunknum'} } @new) . "] from the backup stream");
	});
}

#
# A normal playlist arrived while the backup carries playback. Once it reaches the chunks made from the backup,
# those not fetched yet are taken from the normal stream again and the failover ends. Until then (the normal
# playlist answers but is behind) the backup keeps going.
#
sub _failoverCheck {
	my ($self, $pl) = @_;
	my $fo     = ${*$self}{'_fo'};
	my $chunks = ${*$self}{'_chunks'};
	my $tl     = ${*$self}{'_tl'};
	my $segs   = $pl->{'segments'};
	my $len    = $fo->{'len'};
	my $newest = @$segs ? $segs->[-1]{'chunknum'} : undef;

	# Where our chunks end: the next chunk number and its start time
	my ($next, $tn);
	if (my $last = $chunks->[-1]) {
		my $lt = $self->_chunkTime($last);
		($next, $tn) = ($last->{'chunknum'} + 1, $lt + $last->{'len'}) if defined $lt;
	} elsif ($fo->{'next'}) {
		($next, $tn) = @{$fo->{'next'}};
	}

	# Chunks up to the last one already filled or being filled from the backup stay backup audio (a chunk waiting to
	# retry can be passed by the next one), so the audio switches back once, after it. The switch back (junction) is
	# at the first unfetched chunk made from the backup after those, or else where our chunks end.
	my $busy = -1;
	for my $i (0 .. $#$chunks) {
		$busy = $i if $chunks->[$i]{'synthetic'} && ($chunks->[$i]{'chunkref'} || $chunks->[$i]{'fetching'});
	}
	my ($jc) = grep { $chunks->[$_]{'synthetic'} && !$chunks->[$_]{'chunkref'} && !$chunks->[$_]{'fetching'} } ($busy + 1 .. $#$chunks);
	$jc = $chunks->[$jc] if defined $jc;
	my ($jn, $jt) = $jc ? ($jc->{'chunknum'}, $jc->{'t'}) : ($next, $tn);

	# Which normal segment number plays at the junction - from the timed normal segment nearest to it. If the normal
	# stream renumbered its segments (encoder restart), or our chunks, made at the average length, drifted from its
	# numbering, our chunks are renumbered to match.
	my ($ref, $rt);
	if (defined $jt) {
		for my $seg (@$segs) {
			my $st = _tlTime($tl, $seg->{'chunknum'});
			($ref, $rt) = ($seg, $st) if defined $st && (!defined $rt || abs($st - $jt) < abs($rt - $jt));
		}
	}
	if (defined $ref) {
		# counted from the end of the reference segment when it starts before that time, so a short or long
		# reference segment is not mistaken for a jump in the numbering
		my ($base, $bt) = $rt <= $jt ? ($ref->{'chunknum'} + 1, $rt + $ref->{'len'}) : ($ref->{'chunknum'}, $rt);
		my $steps = ($jt - $bt) / $len;
		my $m = $base + ($steps >= 0 ? int($steps + 0.5) : -int(-$steps + 0.5));
		# A difference is taken when the numbers themselves show a restart (the sequence went down, or the playlist
		# starts beyond where we are), or when it is no more than the segment lengths can have drifted. Otherwise it
		# comes from the clock (a jump of the PDT) and is ignored.
		my $jumped = $pl->{'seq_down'} || (@$segs && $segs->[0]{'chunknum'} > $jn);
		my $d      = $m - $jn;
		my $drift  = $fo->{'made'} * ($fo->{'dev'} // 0) + $self->_junctionTol;
		if ($d && ($jumped || abs($d) * $len <= $drift + $len / 2)) {
			$log->warn($jumped ? "Segment numbers of the normal stream changed by $d (encoder restart?) - renumbering the chunks made from the backup"
			                   : "Chunks made from the backup drifted $d from the normal stream's numbering (segment lengths vary) - renumbering them");
			$_->{'chunknum'} += $d for @$chunks;
			${*$self}{'_played'} += $d;
			$fo->{'next'}[0] += $d if $fo->{'next'};
			$next += $d if defined $next;
			$jn = $m;
			$fo->{'renumbered'} = 1;
		}
	}

	# the normal playlist must list every chunk made (a stale playlist must not end the failover)
	my $need = defined $next ? $next - 1 : (@$chunks ? $chunks->[-1]{'chunknum'} : ${*$self}{'_played'});
	if ($pl->{'endlist'}) {
		# the stream ended (EXT-X-ENDLIST): chunks made beyond its end are dropped, the rest are taken from it below
		@$chunks = grep { !$_->{'synthetic'} || $_->{'chunkref'} || (defined $newest && $_->{'chunknum'} <= $newest) } @$chunks;
	} elsif (!defined $newest || $newest < $need) {
		$log->info("Normal playlist answers but is behind (newest " . ($newest // 'none') . ", need $need) - backup stream continues");
		$self->_extendFromBackup;
		return $fo->{'renumbered'};
	}

	# Unfetched chunks made from the backup are taken from the normal stream again. Where the last backup audio
	# meets the first normal chunk, a difference in timing larger than the timelines' error is corrected:
	# an overlap is dropped from the normal chunk, a gap is filled by letting the last backup chunk run longer.
	my $tol = $self->_junctionTol;
	my %seg = map { $_->{'chunknum'} => $_ } @$segs;
	my ($back, $joined) = (0, 0);
	for my $i (0 .. $#$chunks) {
		my $c = $chunks->[$i];
		next unless $c->{'synthetic'} && (my $seg = $seg{$c->{'chunknum'}});
		my $st = _tlTime($tl, $c->{'chunknum'});
		if ($c->{'chunkref'}) {
			next;
		} elsif ($i <= $busy) {
			$c->{'normal'} = [ $seg->{'url'}, $seg->{'len'}, $st ];   # fallback if the backup fails now
			next;
		}
		if (!$joined++ && defined $st) {
			my $r = $st - $c->{'t'};
			if ($r > $tol && $r < $len) {
				$log->warn(sprintf("Switch back: normal stream starts %.2f s later than the backup audio - the backup fills the gap", $r));
				$c->{'len'} += $r;     # stays a backup chunk, up to where the next normal chunk starts
				$c->{'gap'}    = $r;
				$c->{'normal'} = [ $seg->{'url'}, $seg->{'len'}, $st ];   # fallback if the backup fails
				next;
			} elsif ($r < -$tol && -$r < $len) {
				$log->warn(sprintf("Switch back: normal stream starts %.2f s earlier than the backup audio - overlap dropped", -$r));
				@$c{'skip', 'junction'} = (-$r, 1);
			}
		}
		delete @$c{qw(synthetic backup bk_tries bk_deadline retry_at failcount)};
		@$c{'url', 'len', 't'} = ($seg->{'url'}, $seg->{'len'}, $st);
		$back++;
	}
	# no chunk left to convert: the junction is the next normal chunk, appended by _parsePL (now, or from a later playlist)
	if (!$joined && !$pl->{'endlist'} && defined $next && defined $tn) {
		if (defined(my $st = _tlTime($tl, $next))) {
			my $skip = $self->_junctionOverlap($st - $tn, $len);
			${*$self}{'_fo_skip'} = [ $next, $skip ] if $skip;
		} else {
			${*$self}{'_fo_junction'} = [ $next, $tn, $len ];
		}
	}
	$self->_failoverDone($pl, $back);
	return $fo->{'renumbered'};
}

# Timing difference $r (normal start - end of the backup audio) at the first normal chunk after the backup:
# the overlap to drop from it (secs), or 0. A gap cannot be filled any more and is only logged.
sub _junctionOverlap {
	my ($self, $r, $len) = @_;
	my $tol = $self->_junctionTol;
	if ($r < -$tol && -$r < $len) {
		$log->warn(sprintf("Switch back: normal stream starts %.2f s earlier than the backup audio - overlap dropped", -$r));
		return -$r;
	} elsif ($r > $tol) {
		$log->warn(sprintf("Switch back: normal stream starts %.2f s later than the backup audio - short gap", $r));
	}
	return 0;
}

sub _failoverDone {
	my ($self, $pl, $back) = @_;
	my $fo = delete ${*$self}{'_fo'};
	$log->warn(sprintf("Normal playlist is back after %.0f s%s - %d segment(s) were made from the backup stream, %d taken from the normal stream again",
		Time::HiRes::time() - $fo->{'since'}, $pl->{'endlist'} ? ' (stream ended)' : '', $fo->{'made'}, $back));
}

#
# Call $cb->($ok) with $bk->{segs} and the backup timeline updated from a backup playlist
# no older than $maxage secs. Requests made while one is in flight share it.
#
sub _withBackupPL {
	my ($self, $maxage, $deadline, $cb) = @_;
	my $bk = ${*$self}{'_bk'};

	if ($bk->{'fetched'} && Time::HiRes::time() - $bk->{'fetched'} < $maxage) {
		$cb->(1);
		return;
	}

	push @{$bk->{'waiters'}}, $cb;
	return if $bk->{'pl_busy'};
	$bk->{'pl_busy'} = 1;

	$self->_backupRequest($bk->{'url'}, $deadline, sub {
		my ($body, $hdr) = @_;
		delete $bk->{'pl_busy'};
		my $ok = 0;

		my $failed = Time::HiRes::time();
		if ($hdr->{'Status'} eq '200') {
			$body = Plugins::PlayHLS::m3u8Utils::test_unzip_m3u8($body);
			my @lines = Plugins::PlayHLS::m3u8Utils::tidym3u8body($body);
			if (@lines && shift(@lines) =~ /#EXTM3U/) {
				my $pl = _parseSegments(\@lines, $bk->{'url'});
				_tlObserve($bk->{'tl'}, $pl->{'segments'});
				$bk->{'segs'}    = $pl->{'segments'};
				$bk->{'fetched'} = Time::HiRes::time();
				my $newest = @{$pl->{'segments'}} ? $pl->{'segments'}[-1]{'chunknum'} : undef;
				# a lower number than before: the backup encoder restarted its media sequence, which is life too
				if (defined $newest && (!defined $bk->{'newest'} || $newest != $bk->{'newest'})) {
					$bk->{'newest'}   = $newest;
					$bk->{'advanced'} = $bk->{'fetched'};   # the backup stream is alive
				}
				# poll well within the playlist window, so the timeline's reference segment is still listed
				my $poll = $pl->{'duration'} / 2;
				$poll = BACKUP_POLL_INTERVAL if $poll > BACKUP_POLL_INTERVAL;
				$poll = 4 if $poll < 4;
				$bk->{'poll_interval'} = $poll;
				$ok = 1;
				undef $failed;
				$log->is_debug && $log->debug(sprintf("Backup playlist: %d segments, timeline +/- %.3f s (%d observations), stream +/- %.3f s",
					scalar @{$pl->{'segments'}}, _tlError($bk->{'tl'}) // -1, $bk->{'tl'}{'n'} // 0, _tlError(${*$self}{'_tl'}) // -1));
			} else {
				$log->warn("Backup playlist is not a m3u8 playlist: $bk->{url}");
			}
		} else {
			$log->warn("Backup playlist fetch failed Status=" . $hdr->{'Status'} . " Reason: " . $hdr->{'Reason'} . " URL: $bk->{url}");
		}

		if (!defined $failed) { delete $bk->{'failed_at'} } elsif (!$hdr->{'cut_short'}) { $bk->{'failed_at'} = $failed }
		my @waiters = @{$bk->{'waiters'}};
		$bk->{'waiters'} = [];
		$_->($ok) for @waiters;
	});
}

# HTTP GET for the backup stream. The request guard is kept until the callback has run, so the request
# is cancelled when the stream object goes away.
sub _backupRequest {
	my ($self, $url, $deadline, $cb) = @_;
	my $bk = ${*$self}{'_bk'};

	# do not wait longer than the chunk it is for can wait (at least 1 s)
	my $timeout = BACKUP_TIMEOUT;
	if (defined $deadline) {
		my $left = $deadline - Time::HiRes::time();
		$timeout = $left if $left < $timeout;
		$timeout = 1 if $timeout < 1;
	}

	my $id = ++$bk->{'reqid'};
	my $finished = 0;
	my $sent = Time::HiRes::time();
	my $guard = http_request( GET => $url,
					headers => { 'User-Agent' => $useragentstring, 'Cache-Control' => 'no-cache', 'Pragma' => 'no-cache' },
					timeout => $timeout,
					cookie_jar => ${*$self}{'_cookies'},
					sub {
						$finished = 1;
						delete $bk->{'req'}{$id};
						return if ${*$self}{'_close'};
						# no answer within a timeout we cut short for the chunk's deadline: not a sign the backup failed
						$_[1]{'cut_short'} = 1 if $_[1]{'Status'} =~ /^59/ && $timeout < BACKUP_TIMEOUT
							&& Time::HiRes::time() - $sent >= $timeout - 0.2;
						$cb->(@_);
					}
				);
	$bk->{'req'}{$id} = $guard unless $finished;
}

sub isRemote { 1 }

sub isAudio { 1 }

sub isPlaylistURL {
	
	my $class = shift;
	my $url   = shift ;
#	$log->info("is PlaylistURL called $url");
	return ;
}


sub canSeek {
	my ($class, $client, $song) = @_;

	return $song->duration ? 1 : 0;
}

sub getSeekData {
	my ($class, $client, $song, $newtime) = @_;
	
	return { timeOffset => $newtime };
}

sub contentType {
	my $self = shift;
	return ${*$self}{'_hls_content'};
}

sub getIcon {
	my ($class, $url) = @_;
	my $handler;

	if ( ($handler = Slim::Player::ProtocolHandlers->iconHandlerForURL($url)) && ref $handler eq 'CODE' ) {
#		$log->error(" 2 GetIcon called " . &{$handler});
		return &{$handler};
	}
	return Plugins::PlayHLS::Plugin->_pluginDataFor('icon');
}

sub close {
	my $self = shift;
# Just to be safe - explicitly, delete the cookie hash as http_request may still be in progress.
	delete ${*$self}{'_cookies'};
# Drop the backup state: cancels its requests (their guards) and the callbacks waiting for them,
# which refer back to this object and would otherwise keep it alive
	if (my $bk = delete ${*$self}{'_bk'}) {
		$bk->{'waiters'} = [];
		$bk->{'req'}     = {};
		$bk->{'cache'}   = {};
	}
	${*$self}{'_close'} = 1;
}

sub sysread {
	my $self  = $_[0];
	# return in $_[1]
	my $maxBytes = $_[2];

	if (${*$self}{'_close'}) {
		$log->debug("closing");
		return 0;
	}

	my $song = ${*$self}{'song'};
	my $chunks = ${*$self}{'_chunks'};
	my $chunkref;
	my $ret = 0;
	my $hls_transport = ${*$self}{'_hls_transport'} ;
	my $hls_mpeg2ts_pespids = ${*$self}{'_hls_mpeg2ts_pespids'} ;
	
	my $hls_mpeg2_audio_pid  = ${*$self}{'_hls_mpeg2_audio_pid'}  ; 
	my $hls_mpeg2_audio_type = ${*$self}{'_hls_mpeg2_audio_type'} ;
	my $hls_mpeg2_metadata_pid =${*$self}{'_hls_mpeg2_metadata_pid'}  ; 
	
	# Never wait for the backup beyond the deadline when the player needs this chunk now
	if (scalar @$chunks && $chunks->[0]->{'backup'} && !$chunks->[0]->{'chunkref'}
		&& defined $chunks->[0]->{'bk_deadline'} && Time::HiRes::time() > $chunks->[0]->{'bk_deadline'}) {
		$self->_backupFailed($chunks->[0], 'deadline passed');
	}

	if (scalar @$chunks) {
		$chunkref = $chunks->[0]->{'chunkref'};
	} elsif (${*$self}{'_pl_noupdate'}) {
		$log->debug("no chunks left - closing");
		return 0;
	}

	if ($chunkref) {
		$_[1] = "";
		my $nextpos = $chunks->[0]->{'nextpos'} ||= 0;

#
# HLS can have four types of trasnport
#  MPEG-2
#  Fragmented MPEG-4
#  Packed Audio	
#  WebVTT
#
# Scanning stream has determined the audio format and transprot - only 3 types supported MPEG2-ADTS, MPEG2-MP3 Packed-AAC and PAcked-MP3
#
		if ($hls_transport eq 'MPEG2TS-ADTS' || $hls_transport eq 'MPEG2TS-MP3') {
			if ($nextpos == 0 && !$chunks->[0]->{'adts'}) {

#  HLS uses a restricted set of MPEG-2 format.  Each chunk includes a PAT, PMT and audio all in same chunk. There is a single audio stream.
#  So all MPEG2 data (e.g.PIDs, PES, program number) are self contained.

				my $mpegdata = Plugins::PlayHLS::HLSmpeg2::ParseMPEG2chunk(${$chunks->[0]->{'chunkref'}},$hls_mpeg2_audio_pid, $hls_mpeg2_metadata_pid);
				if ((my $skip = delete $chunks->[0]->{'skip'}) && $mpegdata) {
					$mpegdata = _dropLeadingAudio($mpegdata, $skip);
				}
				$chunks->[0]->{'chunkref'} = $chunkref = $mpegdata;
				$chunks->[0]->{'adts'} = 1;

				# Remember the audio format, so audio from a backup stream can be checked against it
				if (${*$self}{'_bk'} && !defined ${*$self}{'_adts_key'} && $hls_transport eq 'MPEG2TS-ADTS' && $mpegdata) {
					my $info = _adtsFrames($mpegdata);
					${*$self}{'_adts_key'} = $info->{'key'} if $info;
				}
			}
			# a chunk filled from the backup that starts with an overlap (switch back): dropped now, when it is played
			if ($nextpos == 0 && (my $skip = delete $chunks->[0]->{'skip'})) {
				$chunks->[0]->{'chunkref'} = $chunkref = _dropLeadingAudio($chunkref, $skip);
			}
			
			if ($nextpos <= length($$chunkref) && length($_[1]) < $maxBytes ) {
				
				my $availbytes = (length($$chunkref) - $nextpos);
				$availbytes = $maxBytes if ($availbytes > $maxBytes); 
				$_[1] .= substr($$chunkref, $nextpos, $availbytes);
				$nextpos += $availbytes;
				$ret  = $availbytes;
			}
#
#  Check to see if current chunk all used up
#
			if ($nextpos >= length($$chunkref)) {
				my $played = shift @$chunks;
				
				${*$self}{'_played'} = $played->{'chunknum'};
				${*$self}{'_played_bk'} = $played->{'synthetic'} ? 1 : 0;   # made from the backup
				$log->is_info && $log->info("played [$played->{chunknum}]");
			} else {
				$chunks->[0]->{'nextpos'} = $nextpos;
			}
		}
	
# HLS  aac trasnport "packed Audio" - this is ADTS frames must have ID3 metadata before with PRIV com.apple.streaming.transportStreamTimestamp
# Other ID3 tags must also be habdled.
		if ($hls_transport eq 'Packed-AAC') {
			if ($nextpos <= length($$chunkref) && length($_[1]) < $maxBytes ) {
				if ($nextpos == 0) {
					my %tagshash;
					my $bytesused = Plugins::PlayHLS::SegmentUtils::getID3frames(\%tagshash,$$chunkref);
					$log->info("ID3 Bytes skipped $bytesused");
					if ($bytesused) {
#						$log->info(" Sysread Tags found".Dumper(\%tagshash)) ;
						$song->pluginData('id3hash',\%tagshash);
						$song->pluginData('testid3hash','test set '.length($$chunkref));
						
						if (exists($tagshash{'TIT2'})) {
							if (($song->pluginData('oldtitle') ne $tagshash{'TIT2'}{'TEXT_description'})) {
									$log->debug('New title - tell clients "'. $tagshash{'TIT2'}{'TEXT_description'}.'"');
									$song->pluginData('oldtitle', $tagshash{'TIT2'}{'TEXT_description'});
									$song->owner->master->currentPlaylistUpdateTime(Time::HiRes::time());
									Slim::Control::Request::notifyFromArray($song->owner->master, [ 'newmetadata' ]);
							}
						}
					}
					$nextpos +=$bytesused;
#					$log->error(sprintf "Segment %0*v2X\n", " ", substr($$chunkref, $nextpos, 16) ) if ($bytesused) ;
				} ;
				
				my $availbytes = (length($$chunkref) - $nextpos);
				$availbytes = $maxBytes if ($availbytes > $maxBytes); 
				$_[1] .= substr($$chunkref, $nextpos, $availbytes);
				$nextpos += $availbytes;
				$ret  = $availbytes;
				$log->info ("Packed AAC sysread - returned $availbytes bytes - requested $maxBytes  nextpos =$nextpos length ". length($$chunkref));
			}
#
#  Check to see if current chunk all used up
#
			if ($nextpos >= length($$chunkref)) {
				my $played = shift @$chunks;
				${*$self}{'_played'} = $played->{'chunknum'};
				${*$self}{'_played_bk'} = $played->{'synthetic'} ? 1 : 0;   # made from the backup
				$log->is_info && $log->info("played [$played->{chunknum}]");
			} else {
				$chunks->[0]->{'nextpos'} = $nextpos;
				$log->debug ("sysread - update chunknum " . $chunks->[0]->{'chunknum'} . "  nextpos set to $nextpos");
			}
		} ;

		if ($hls_transport eq 'Packed-MP3' ) {
			$log->info("Packed MP3 ");
			if ($nextpos <= length($$chunkref) && length($_[1]) < $maxBytes ) {
				if ($nextpos == 0) {
					my %tagshash;
					my $bytesused = Plugins::PlayHLS::SegmentUtils::getID3frames(\%tagshash,$$chunkref);
					$log->info("ID3 Bytes skipped $bytesused");
					if ($bytesused) {
						$log->info(" Tags found".Dumper(\%tagshash)) ;
						$song->pluginData('id3hash',\%tagshash);
					}
					$nextpos +=$bytesused;
				} ;
				
				my $availbytes = (length($$chunkref) - $nextpos);
				$availbytes = $maxBytes if ($availbytes > $maxBytes); 
				$_[1] .= substr($$chunkref, $nextpos, $availbytes);
				$nextpos += $availbytes;
				$ret  = $availbytes;
				$log->info ("Packed MP3 sysread - returned $availbytes bytes - requested $maxBytes  nextpos =$nextpos length ". length($$chunkref));
			}
#
#  Check to see if current chunk all used up
#
			if ($nextpos >= length($$chunkref)) {
				my $played = shift @$chunks;
				${*$self}{'_played'} = $played->{'chunknum'};
				${*$self}{'_played_bk'} = $played->{'synthetic'} ? 1 : 0;   # made from the backup
				$log->is_info && $log->info("played [$played->{chunknum}]");
			} else {
				$chunks->[0]->{'nextpos'} = $nextpos;
				$log->debug ("sysread - update chunknum " . $chunks->[0]->{'chunknum'} . "  nextpos set to $nextpos");
			}			
		} ;
	}	

	# refetch playlist if not a fixed list
	if (${*$self}{'_pl_refetch'} && ( time() > ${*$self}{'_pl_refetch'}) ) {
		$self->_fetchPL(${*$self}{'_pl_url'});
	}

	# while the backup carries playback, keep making chunks from it, also while a playlist request hangs
	if ((my $fo = ${*$self}{'_fo'}) && ${*$self}{'_bk'} && !${*$self}{'_pl_noupdate'}) {
		if (Time::HiRes::time() >= ($fo->{'next_extend'} // 0)) {
			$fo->{'next_extend'} = Time::HiRes::time() + FAILOVER_EXTEND;
			$self->_extendFromBackup;
		}
	}

	# keep the backup stream's timeline up to date, so it is precise when it is needed
	if ((my $bk = ${*$self}{'_bk'}) && !${*$self}{'_pl_noupdate'}) {
		if (Time::HiRes::time() >= $bk->{'next_poll'}) {
			$bk->{'next_poll'} = Time::HiRes::time() + ($bk->{'poll_interval'} || BACKUP_POLL_INTERVAL);
			$self->_withBackupPL(0, undef, sub {});
		}
	}

	# fetch more chunks

	for my $i (0 .. PRE_FETCH) {
		my $new = $chunks->[$i];
		if ($new && !$new->{'chunkref'} && !$new->{'fetching'}
			&& (!$new->{'retry_at'} || Time::HiRes::time() >= $new->{'retry_at'})) {
			if ($new->{'backup'}) {
				$self->_backupAttempt($new);
			} else {
				$self->_fetchChunk($new);
			}
			last;
		}
	}
	$log->debug("Returning $ret bytes" )  if $ret;
	
	return $ret if $ret;

	# otherwise come back later - use EINTR as we don't have a file handle to put on select
	# In July 2018 a bug in Select was fixed - so can return EWOULDBLOCK necessary for no delay with live streams on Windows 10

	$! = IO_SELECT_FIXED ? EWOULDBLOCK : EINTR;

	return undef;
}

1;
