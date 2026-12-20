package Plugins::BetterCallBliss::GuidanceReporting;

use strict;
use File::Basename qw(dirname);
use lib dirname(__FILE__);
use Plugins::BlissGuidance::Presentation;

sub summary {
    my ($contributions, $presentation) = @_;
    $presentation = {} unless ref($presentation) eq 'HASH';
    my $providers = ref($presentation->{providers}) eq 'HASH' ? $presentation->{providers} : {};
    return 'no optional guidance adjustment'
        unless ref($contributions) eq 'ARRAY' && @$contributions;

    my @parts;
    for my $item (@$contributions) {
        next unless ref($item) eq 'HASH';
        my $channel = $item->{channel} || '';
        my $label = $channel eq 'playcount' ? 'play-count'
            : $channel eq 'last_played' ? 'last-played'
            : $channel eq 'album_playcount' ? 'album play-count'
            : $channel eq 'artist_playcount' ? 'artist play-count'
            : $channel eq 'album_last_played' ? 'album last-played'
            : $channel eq 'artist_last_played' ? 'artist last-played'
            : $channel eq 'library_age' ? 'library-age'
            : $channel eq 'lastfm_track' ? 'Last.fm similar-track'
            : $channel eq 'lastfm_artist' ? 'Last.fm similar-artist'
            : $channel eq 'listenbrainz_track' ? 'ListenBrainz similar-track'
            : $channel eq 'listenbrainz_artist' ? 'ListenBrainz similar-artist'
            : ($item->{provider_id} || 'optional guidance') . " $channel";
        my $metadata = $providers->{$item->{provider_id} || ''};
        if (ref($metadata) eq 'HASH' && ref($metadata->{channel_labels}) eq 'HASH'
                && exists $metadata->{channel_labels}->{$channel}) {
            my $translated_label = Plugins::BlissGuidance::Presentation::channel_label(
                $metadata, $channel, $presentation->{translate});
            $label = $translated_label if length($translated_label) && $translated_label ne $channel;
        }
        my $contribution = 0 + ($item->{contribution} || 0);
        my $effect = $contribution > 0 ? 'boost'
            : $contribution < 0 ? 'penalty' : 'neutral adjustment';
        my $amount = sprintf('%+.4f', $contribution);
        my $rationale = $item->{rationale};
        if (ref($item->{explanations}) eq 'ARRAY'
                && (ref($metadata) eq 'HASH' || !defined($rationale) || !length($rationale))) {
            my (@explanations, @translated);
            for my $explanation (@{$item->{explanations}}) {
                my $text = Plugins::BlissGuidance::Presentation::explanation(
                    $metadata, $explanation, $presentation->{translate});
                next unless length $text;
                push @explanations, $text;
                my $fallback = Plugins::BlissGuidance::Presentation::explanation(undef, $explanation, undef);
                push @translated, $text if $text ne $fallback;
            }
            if (@translated) {
                $rationale = join('; ', @translated);
            } elsif ((!defined($rationale) || !length($rationale)) && @explanations) {
                $rationale = join('; ', @explanations);
            }
        }
        push @parts, "$label $effect $amount"
            . (defined $rationale && length $rationale ? " ($rationale)" : '');
    }
    return @parts ? join('; ', @parts) : 'no optional guidance adjustment';
}

1;
