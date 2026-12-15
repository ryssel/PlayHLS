package MyAnyEvent::HTTPhls; use Exporter 'import'; our @EXPORT=qw(http_request);
our @RESP; our $CALLS=0;
sub http_request { my $cb = pop; my %a=@_; $CALLS++; my $s = shift(@RESP) // 200; $cb->("#EXTM3U\n", {Status=>$s, Reason=>"r$s", URL=>$a{GET}}); return 1 }
1;
