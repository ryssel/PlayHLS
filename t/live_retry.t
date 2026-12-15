use strict; use warnings; no warnings 'redefine';
sub Slim::Utils::Misc::userAgentString {"x"}
sub Slim::Formats::Playlists::registerParser {}
sub Slim::Player::ProtocolHandlers::registerHandler {}
use Slim::Utils::Versions; use IO::Handle; use Time::HiRes;
require $ARGV[0];
package main;
my $C='Plugins::PlayHLS::HLSPLAY';
*Plugins::PlayHLS::HLSPLAY::_parsePL = sub { $main::parsed++ };
sub mk { my $s = IO::Handle->new; bless $s,$C; ${*$s}{'_chunks'}=[]; ${*$s}{'_played'}=0; ${*$s}{'_pl_noupdate'}=shift; $s }
my ($ok,$fail)=(0,0); sub t { my($n,$c)=@_; if($c){$ok++;print "ok   $n\n"}else{$fail++;print "FAIL $n\n"} }

# 1 live segment 404 x3 -> skipped, not closed
{ my $s=mk(0); my @c=map {{url=>"u$_",chunknum=>$_}} 1..3; ${*$s}{'_chunks'}=[@c];
  @MyAnyEvent::HTTPhls::RESP=(404,404,404);
  for (1..3){ delete $c[0]{retry_at}; $s->_fetchChunk($c[0]) }
  t("live seg 404x3: not closed", !${*$s}{'_close'});
  t("live seg 404x3: chunk skipped", scalar(@{${*$s}{'_chunks'}})==2 && ${*$s}{'_chunks'}[0]{chunknum}==2);
  t("live seg: _played advanced", ${*$s}{'_played'}==1); }
# 2 live segment 404 then 200 -> recovered
{ my $s=mk(0); my $c={url=>"u",chunknum=>5}; ${*$s}{'_chunks'}=[$c];
  @MyAnyEvent::HTTPhls::RESP=(404,200); $s->_fetchChunk($c);
  t("live seg 404: retry scheduled", $c->{retry_at} && !${*$s}{'_close'});
  $s->_fetchChunk($c); t("live seg recovered", $c->{chunkref} && @{${*$s}{'_chunks'}}==1); }
# 3 live playlist 404 x10 retries, 11th closes; success resets
{ my $s=mk(0); @MyAnyEvent::HTTPhls::RESP=((404) x 10);
  $s->_fetchPL("p") for 1..10; t("live PL 404x10: still open", !${*$s}{'_close'} && ${*$s}{'_pl_refetch'});
  @MyAnyEvent::HTTPhls::RESP=(200); $s->_fetchPL("p"); t("live PL success resets count", ${*$s}{'_pl_failcount'}==0);
  @MyAnyEvent::HTTPhls::RESP=((404) x 11); $s->_fetchPL("p") for 1..11; t("live PL 404x11: closed", ${*$s}{'_close'}); }
# 4 VOD segment 404 -> abort after 3
{ my $s=mk(1); my $c={url=>"u",chunknum=>1}; ${*$s}{'_chunks'}=[$c];
  @MyAnyEvent::HTTPhls::RESP=(404,404); $s->_fetchChunk($c) for 1..2; t("VOD seg 404x2: open", !${*$s}{'_close'});
  @MyAnyEvent::HTTPhls::RESP=(404); $s->_fetchChunk($c); t("VOD seg 404x3: closed", ${*$s}{'_close'}); }
# 5 VOD playlist 404 -> closes immediately (unchanged)
{ my $s=mk(1); @MyAnyEvent::HTTPhls::RESP=(404); $s->_fetchPL("p"); t("VOD PL 404: closed at once", ${*$s}{'_close'}); }
print "$ok passed, $fail failed\n"; exit($fail?1:0);
