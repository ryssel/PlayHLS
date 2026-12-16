package Slim::Formats::Playlists::Base;
sub playlistEntryIsValid { 1 }
sub _updateMetaData { my ($c, $url, $meta) = @_; return { url => $url, %$meta } }
1;
