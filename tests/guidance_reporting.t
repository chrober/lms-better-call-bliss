use strict;
use warnings;
use Test::More;
use lib './BetterCallBliss';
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
my $generic = Plugins::BetterCallBliss::GuidanceReporting::summary([
    {provider_id=>'third-party-rating', channel=>'personal_rating', contribution=>0.2,
        explanations=>[{message_key=>'rating.observed', parameters=>{stars=>4}}]},
], {
    providers=>{'third-party-rating'=>{channel_labels=>{personal_rating=>'RATING_LABEL'},
        explanations=>{'rating.observed'=>'RATING_OBSERVED'}}},
    translate=>sub { return {RATING_LABEL=>'Personal rating', RATING_OBSERVED=>'Rated %{stars} stars'}->{$_[0]} },
});
is($generic, 'Personal rating boost +0.2000 (Rated 4 stars)',
    'third-party contribution uses provider-owned localized presentation');
my $fallback = Plugins::BetterCallBliss::GuidanceReporting::summary([
    {provider_id=>'removed-provider', channel=>'rating', contribution=>-0.1,
        explanations=>[{message_key=>'rating.observed', parameters=>{stars=>2}}]},
]);
is($fallback, 'removed-provider rating penalty -0.1000 (rating.observed (stars=2))',
    'removed provider still has readable generic explanation');
my $legacy = Plugins::BetterCallBliss::GuidanceReporting::summary([
    {provider_id=>'listenbrainz-guidance', channel=>'listenbrainz_track', contribution=>0.1,
        rationale=>'ListenBrainz similar track', explanations=>[{message_key=>'listenbrainz.similar_track'}]},
]);
is($legacy, 'ListenBrainz similar-track boost +0.1000 (ListenBrainz similar track)',
    'existing log formatting is unchanged when no presentation metadata is supplied');
done_testing();
