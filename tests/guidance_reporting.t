use strict;
use warnings;
use Test::More;
require './BetterCallBliss/GuidanceReporting.pm';

my $summary = Plugins::BetterCallBliss::GuidanceReporting::summary([
    { provider_id => 'library-signals-guidance', channel => 'album_playcount', contribution => 0.2 },
    { provider_id => 'library-signals-guidance', channel => 'artist_last_played', contribution => -0.1 },
]);
like($summary, qr/album play-count boost \+0\.2000/, 'album influence is explained in the result');
like($summary, qr/artist last-played penalty -0\.1000/, 'artist influence is explained in the result');
my $listenbrainz = Plugins::BetterCallBliss::GuidanceReporting::summary([
    { provider_id => 'listenbrainz-guidance', channel => 'listenbrainz_artist', contribution => 0.3 },
    { provider_id => 'listenbrainz-guidance', channel => 'listenbrainz_track', contribution => 0.1 },
]);
like($listenbrainz, qr/ListenBrainz similar-artist boost \+0\.3000/, 'ListenBrainz artist guidance is labelled');
like($listenbrainz, qr/ListenBrainz similar-track boost \+0\.1000/, 'ListenBrainz track guidance is labelled');
done_testing();
