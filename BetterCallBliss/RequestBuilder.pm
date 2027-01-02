package Plugins::BetterCallBliss::RequestBuilder;

use strict;
use JSON::PP ();
use JSON::XS ();
use Scalar::Util qw(blessed);
use Time::HiRes qw(time);
use Slim::Schema;
use Slim::Utils::Log;
use Slim::Player::Client;
use Slim::Player::Playlist;
use Slim::Player::Source;
use Plugins::BetterCallBliss::BlissCompatibility;
use Plugins::BetterCallBliss::CandidateInventory;
use Plugins::BetterCallBliss::CandidateLibrary;
use Plugins::BetterCallBliss::DurationTarget;
use Plugins::BetterCallBliss::GuidanceProviderDiscovery;
use Plugins::BetterCallBliss::JobOptions;
use Plugins::BetterCallBliss::ExtrasDefaults;
use Plugins::BetterCallBliss::RepeatIdentity;

my $log = Slim::Utils::Log::logger('plugin.bettercallbliss');
my $guidance_lease_serial = 0;

sub _yield_to_lms {
    main::idleStreams() if defined &main::idleStreams;
}

sub _job_seed {
    my $job_id = shift;
    my $hash = 2166136261;
    for my $byte (unpack('C*', $job_id || '')) {
        $hash ^= $byte;
        $hash = ($hash * 16777619) % 4294967296;
    }
    return $hash;
}

sub _database_file {
    my ($track, $roots) = @_;
    my $database_file =
        Plugins::BetterCallBliss::CandidateInventory::database_file_for_track(
            $track, $roots,
        );
    die "Track is outside the configured music folders"
        unless defined $database_file;
    return $database_file;
}

sub _json_integer {
    my ($value, $name) = @_;
    $name ||= 'JSON integer';
    die "$name is missing" unless defined $value;
    die "$name must be an integer"
        if ref($value) || "$value" !~ /^-?\d+$/;
    return int($value);
}

sub _json_number {
    my ($value, $name) = @_;
    $name ||= 'JSON number';
    die "$name is missing" unless defined $value;
    die "$name must be a number"
        if ref($value)
            || "$value" !~ /^-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$/;
    return 0.0 + $value;
}

sub _normalize_integers {
    my ($object, @names) = @_;
    return unless ref($object) eq 'HASH';
    for my $name (@names) {
        $object->{$name} = _json_integer($object->{$name}, $name)
            if defined $object->{$name};
    }
}

sub _normalize_booleans {
    my ($object, @names) = @_;
    return unless ref($object) eq 'HASH';
    for my $name (@names) {
        next unless exists $object->{$name};
        $object->{$name} = $object->{$name}
            ? JSON::XS::true : JSON::XS::false;
    }
}

# Providers may use JSON::PP booleans. JSON::XS does not serialize those on
# all Lyrion Perl installations, so translate them without changing other data.
sub _normalize_provider_json_booleans {
    my $value = shift;
    return $value ? JSON::XS::true : JSON::XS::false if JSON::PP::is_bool($value);
    if (ref($value) eq 'HASH') {
        return {map { $_ => _normalize_provider_json_booleans($value->{$_}) } keys %$value};
    }
    if (ref($value) eq 'ARRAY') {
        return [map { _normalize_provider_json_booleans($_) } @$value];
    }
    return $value;
}

sub _normalize_feature_weights {
    my $request = shift;
    return unless ref($request->{scoring}) eq 'HASH';
    return unless ref($request->{scoring}->{feature_weights}) eq 'ARRAY';
    my $index = 0;
    for my $weight (@{$request->{scoring}->{feature_weights}}) {
        $request->{scoring}->{feature_weights}->[$index] = _json_number(
            $weight, 'feature_weights[' . $index . ']',
        );
        $index++;
    }
}

sub normalize_request_types {
    my $request = shift;
    die 'Optimizer request must be an object'
        unless ref($request) eq 'HASH';

    _normalize_integers($request, 'schema_version');
    _normalize_integers(
        $request->{scoring}->{adaptive},
        qw(seed_limit learned_percent),
    );
    _normalize_feature_weights($request);
    _normalize_integers(
        $request->{scoring}->{captured_blissmixer_preferences},
        qw(
            num_seed_tracks no_repeat_artist
            no_repeat_album no_repeat_track weight_tempo weight_timbre
            weight_loudness weight_chroma
        ),
    );
    _normalize_booleans(
        $request->{scoring}->{captured_blissmixer_preferences},
        qw(
            use_adaptive_weights use_forest filter_genres filter_xmas
            match_all_genres use_track_genre
        ),
    );
    _normalize_booleans(
        $request->{candidate_policy}->{genre},
        qw(
            restrict_genres exclude_christmas match_all_genres
            use_track_genre
        ),
    );
    _normalize_integers(
        $request->{selection},
        qw(
            variation_percent generation_seed
            recording_guidance_percent artist_guidance_percent
            guidance_as_of_unix_seconds last_played_horizon_days
            library_age_horizon_days
            playcount_influence last_played_influence library_age_influence
        ),
    );
    for my $entry (@{$request->{guidance_policy} || []}) {
        next unless ref($entry) eq 'HASH';
        $entry->{weight} = _json_number($entry->{weight}, 'guidance weight')
            if exists $entry->{weight};
        $entry->{target_percent} = _json_integer(
            $entry->{target_percent}, 'guidance target_percent',
        ) if exists $entry->{target_percent};
        die 'guidance target_percent must be between 0 and 100'
            if exists $entry->{target_percent}
                && ($entry->{target_percent} < 0
                    || $entry->{target_percent} > 100);
    }
    for my $addon (@{$request->{guidance_addons} || []}) {
        $addon = _normalize_provider_json_booleans($addon);
        _normalize_integers($addon, 'spi_version') if ref($addon) eq 'HASH';
    }
    _normalize_integers(
        $request->{route}->{search},
        qw(
            deterministic_seed restart_count candidate_limit
            time_budget_ms
        ),
    );
    _normalize_integers(
        $request->{repeat_windows},
        qw(artist album track),
    );
    _normalize_integers(
        $request->{extension},
        qw(
            additional_track_count target_track_count candidate_limit
            max_tracks_per_gap max_added_tracks shortlist_limit
        ),
    );
    _normalize_integers(
        $request->{extension}->{duration_target},
        qw(source_ms minimum_ms maximum_ms),
    );
    if (defined $request->{extension}->{trigger_percentile}) {
        $request->{extension}->{trigger_percentile} = _json_number(
            $request->{extension}->{trigger_percentile},
            'trigger_percentile',
        );
    }
    _normalize_booleans(
        $request->{extension},
        qw(allow_opening_track allow_closing_track),
    );
    _normalize_integers(
        $request->{output},
        'max_rejected_candidates',
    );
    _normalize_booleans(
        $request->{output},
        qw(include_private_paths include_rejected_candidates),
    );
    return $request;
}

sub _queue_scope {
    my $scope = shift || 'full';
    die "Queue scope must be full queue, now-playing plus upcoming, or upcoming only"
        unless $scope eq 'full'
            || $scope eq 'current_and_upcoming'
            || $scope eq 'upcoming_only';
    return $scope;
}

sub _queue_client {
    my $player_id = shift || '';
    $player_id =~ s/^\s+|\s+$//g;
    die "Choose a player queue to use as input" unless length $player_id;
    my $client = Slim::Player::Client::getClient($player_id);
    die "The selected queue player is no longer connected" unless blessed($client);
    $client = $client->master if $client->can('master');
    return $client;
}

sub _queue_snapshot {
    my ($player_id, $scope) = @_;
    $scope = _queue_scope($scope);
    my $client = _queue_client($player_id);
    my $count = eval { Slim::Player::Playlist::count($client) } || 0;
    die "The selected player queue is empty" unless $count > 0;

    my $mode = eval { Slim::Player::Source::playmode($client) } || '';
    my $has_current = ($mode eq 'play' || $mode eq 'pause') ? 1 : 0;
    my $current = eval { Slim::Player::Source::playingSongIndex($client) };
    $current = 0 unless defined $current && "$current" =~ /^\d+$/;
    $current = 0 if $current < 0;
    $current = $count - 1 if $current >= $count;

    my $start = 0;
    if ($scope eq 'current_and_upcoming') {
        $start = $has_current ? $current : 0;
    } elsif ($scope eq 'upcoming_only') {
        $start = $has_current ? $current + 1 : 0;
    }
    die "The selected queue scope contains fewer than two upcoming local tracks"
        if $start >= $count;

    my @tracks;
    for my $index ($start .. $count - 1) {
        my $track = Slim::Player::Playlist::track($client, $index, 1, 0);
        die "Queue snapshot contains a stream or non-library item at position "
            . ($index + 1)
            unless $track && !$track->remote && $track->can('id');
        push @tracks, $track;
        _yield_to_lms();
    }
    die "Queue snapshot requires at least two local tracks" unless @tracks >= 2;

    return {
        player_id => eval { $client->id } || $player_id,
        player_name => eval { $client->name } || $player_id,
        scope => $scope,
        queue_count => 0 + $count,
        current_index => 0 + $current,
        start_index => 0 + $start,
        active => $has_current,
        tracks => \@tracks,
        track_urls => [map { $_->url } @tracks],
        current_url => $has_current
            ? eval {
                my $track = Slim::Player::Playlist::track($client, $current, 1, 0);
                $track ? $track->url : undef;
            }
            : undef,
    };
}
sub _track_bundle {
    my ($tracks, $capability, $error_prefix, $minimum) = @_;
    $minimum = 2 unless defined $minimum;
    die "$error_prefix requires at least $minimum local tracks"
        unless ref($tracks) eq 'ARRAY' && @$tracks >= $minimum;

    my (@source_tracks, %labels, %original_positions, %track_urls);
    my $position = 0;
    for my $track (@$tracks) {
        die "$error_prefix contains a non-local item"
            unless $track && !$track->remote;
        die "$error_prefix contains a track without an LMS id"
            unless $track->can('id') && defined $track->id;
        my $id = 'lms-track-' . $track->id;
        my $artist = $track->artistName || 'Unknown Artist';
        my $title = $track->title || $track->path;
        my $album = $track->albumname || '';
        my $recording_mbid = eval { $track->musicbrainz_id } || undef;
        my $primary_artist = eval { $track->artist };
        my $artist_mbid = eval {
            $primary_artist ? $primary_artist->musicbrainz_id : undef
        } || undef;
        my $primary_artist_identity_key =
            Plugins::BetterCallBliss::RepeatIdentity::contributor_artist_key(
                $primary_artist,
            );
        my (@artist_identity_keys, @artist_mbids, %seen_artist_key, %seen_artist_mbid);
        for my $credited_artist (eval { $track->artists }) {
            my $key =
                Plugins::BetterCallBliss::RepeatIdentity::contributor_artist_key(
                    $credited_artist,
                );
            push @artist_identity_keys, $key
                if defined $key && !$seen_artist_key{$key}++;
            my $mbid = eval { $credited_artist->musicbrainz_id } || '';
            $mbid = lc $mbid;
            $mbid =~ s/^\s+|\s+$//g;
            push @artist_mbids, $mbid
                if length $mbid && !$seen_artist_mbid{$mbid}++;
        }
        if (defined $primary_artist_identity_key
            && !$seen_artist_key{$primary_artist_identity_key}++) {
            unshift @artist_identity_keys, $primary_artist_identity_key;
        }
        if (defined $artist_mbid) {
            my $normalized = lc $artist_mbid;
            $normalized =~ s/^\s+|\s+$//g;
            unshift @artist_mbids, $normalized
                unless $seen_artist_mbid{$normalized}++;
        }
        @artist_identity_keys = sort @artist_identity_keys;
        @artist_mbids = sort @artist_mbids;
        push @source_tracks, {
            id            => $id,
            lms_url       => $track->url,
            database_file => _database_file($track, $capability->{music_roots}),
            title         => $title,
            artist        => $artist,
            album         => $album,
            (defined $recording_mbid ? (recording_mbid => $recording_mbid) : ()),
            artist_mbids => \@artist_mbids,
            artist_identity_keys => \@artist_identity_keys,
            (defined $primary_artist_identity_key
                ? (primary_artist_identity_key => $primary_artist_identity_key) : ()),
        };
        $labels{$id} = {artist => $artist, title => $title, album => $album};
        $original_positions{$id} = ++$position;
        $track_urls{$id} = $track->url;
        _yield_to_lms();
    }

    return (\@source_tracks, \%labels, \%original_positions, \%track_urls);
}

sub provider_job_context {
    my ($request, $artifacts, $policies) = @_;
    # The optimizer prepares source anchors first, then history. Its changing
    # acoustic shortlists are not known here; use the frozen inventory on disk.
    my @anchors;
    for my $track (@{$request->{source_tracks} || []}, @{$request->{history_tracks} || []}) {
        push @anchors, {
            anchor_id => $track->{id}, candidate_id => $track->{id},
            (map { exists $track->{$_} ? ($_ => $track->{$_}) : () }
                qw(database_file title artist album recording_mbid)),
            artist_mbids => [@{$track->{artist_mbids} || []}],
        };
    }
    return {
        job_id => $request->{job_id}, anchors => \@anchors,
        selected_channels => [map { +{
            channel => $_->{channel}, weight => $_->{weight},
            policy => $_->{target_percent} ? 'target_share' : 'bounded_influence',
            (exists($_->{target_percent}) ? (target_percent => $_->{target_percent}) : ()),
        } } @$policies],
        candidate_identity_artifact => {%{$artifacts->{candidate_identities}}},
        track_identity_snapshot => ref($artifacts->{track_identities}) eq 'HASH'
            ? $artifacts->{track_identities}->{path} : undef,
        track_identity_snapshot_sha256 => ref($artifacts->{track_identities}) eq 'HASH'
            ? $artifacts->{track_identities}->{sha256} : undef,
    };
}

sub guidance_plan {
    my ($request, $capability, $artifacts) = @_;
    die 'Optimizer request must be an object'
        unless ref($request) eq 'HASH';
    $capability ||= {};
    $artifacts ||= {};

    my @plan;

    my $provider_policies = ref($artifacts->{provider_policies}) eq 'HASH'
        ? $artifacts->{provider_policies} : {};
    for my $provider (@{ref($capability->{discovered_guidance_providers}) eq 'ARRAY'
        ? $capability->{discovered_guidance_providers} : []}) {
        next unless ref($provider) eq 'HASH' && $provider->{available};
        my $provider_id = $provider->{provider_id} || next;
        my $resolved = $provider_policies->{$provider_id};
        next unless ref($resolved) eq 'HASH' && $resolved->{valid}
            && $resolved->{enabled} && ref($resolved->{effective}) eq 'HASH';
        my $descriptor = $provider->{descriptor} || {};
        my $native = $descriptor->{native_spi} || {};
        my @provider_policy;
        for my $control (@{$descriptor->{controls} || []}) {
            next unless ref($control) eq 'HASH' && $control->{guidance_channel};
            my $value = $resolved->{effective}->{$control->{key}};
            next unless defined $value && !ref($value) && $value =~ /^-?\d+$/ && $value;
            my $policy_kind = $control->{guidance_policy} || 'bounded_influence';
            unless ($policy_kind eq 'bounded_influence' || $policy_kind eq 'target_share'
                    || $policy_kind eq 'target_share_or_bounded') {
                push @{$artifacts->{guidance_provider_diagnostics}}, {
                    provider_id => $provider_id,
                    state => 'unsupported',
                    message => 'unsupported guidance policy for channel ' . $control->{guidance_channel},
                };
                $log->warn("Guidance provider $provider_id: unsupported policy for channel $control->{guidance_channel}");
                next;
            }
            my %entry = (
                provider_id => $native->{provider_id},
                channel => $control->{guidance_channel},
                weight => int($value) / 100,
            );
            if ($policy_kind eq 'target_share_or_bounded') {
                my $mode_key = $control->{guidance_mode_key} || '';
                my $mode = $resolved->{effective}->{$mode_key} || 'target_share';
                unless (!ref($mode) && $mode =~ /^(?:target_share|bounded_influence)$/) {
                    push @{$artifacts->{guidance_provider_diagnostics}}, {
                        provider_id => $provider_id,
                        state => 'unsupported',
                        message => 'unsupported guidance mode for channel ' . $control->{guidance_channel},
                    };
                    $log->warn("Guidance provider $provider_id: unsupported mode for channel $control->{guidance_channel}");
                    next;
                }
                $policy_kind = $mode;
            }
            if ($policy_kind eq 'target_share') {
                $entry{weight} = 1;
                $entry{target_percent} = int($value);
            }
            if ($value > 100 || $value < ($policy_kind eq 'target_share' ? 0 : -100)) {
                push @{$artifacts->{guidance_provider_diagnostics}}, {
                    provider_id => $provider_id,
                    state => 'unsupported',
                    message => 'guidance value out of range for channel ' . $control->{guidance_channel},
                };
                $log->warn("Guidance provider $provider_id: value out of range for channel $control->{guidance_channel}");
                next;
            }
            push @provider_policy, \%entry;
        }
        next unless @provider_policy;
        next unless ref($artifacts->{candidate_identities}) eq 'HASH'
            && $artifacts->{candidate_identities}->{path}
            && $artifacts->{candidate_identities}->{sha256};
        push @plan, {provider=>$provider, effective=>$resolved->{effective}, policies=>\@provider_policy};
    }
    return \@plan;
}

sub configure_guidance_addons {
    my ($request, $capability, $artifacts) = @_;
    $artifacts ||= {};
    my $plan = $artifacts->{guidance_plan} || guidance_plan($request, $capability, $artifacts);
    my $selection = $request->{selection} ||= {};
    my (@policy, @addons);
    for my $item (@$plan) {
        next if $item->{unavailable};
        my $provider = $item->{provider};
        my $provider_id = $provider->{provider_id};
        my @provider_policy = @{$item->{policies}};
        my $acquired = $item->{acquired} || {};
        my $artifact_lease = $acquired->{provider_artifact_lease_v1};
        my $registry = $artifacts->{guidance_lease_registry};
        $registry = undef unless blessed($registry)
            && $registry->can('hold') && $registry->can('matches')
            && $registry->can('bind_optimizer') && $registry->can('settle_from_optimizer');
        my ($registered_lease, $registration_called);
        my $config = eval {
            my $provider_artifacts = ref($artifacts->{provider_artifacts}) eq 'HASH'
                && ref($artifacts->{provider_artifacts}->{$provider_id}) eq 'HASH'
                    ? $artifacts->{provider_artifacts}->{$provider_id} : {};
            Plugins::BetterCallBliss::GuidanceProviderDiscovery::native_spi_config(
                $provider, {%{$item->{effective}}}, {
                    %$provider_artifacts,
                    %$acquired,
                    %{provider_job_context($request, $artifacts, \@provider_policy)},
                    bounded_signal_families_v1 => $capability->{bounded_signal_families_v1} ? 1 : 0,
                    as_of_unix_seconds => _json_integer(
                        $selection->{guidance_as_of_unix_seconds},
                        'guidance_as_of_unix_seconds',
                    ),
                    ($registry ? (register_resource_lease_v1 => sub {
                        die 'duplicate resource lease registration' if $registration_called++;
                        $registered_lease = shift;
                        return 1;
                    }) : ()),
                },
            );
        };
        if (!$config || $@ || ($artifact_lease && !$registered_lease)) {
            Plugins::BetterCallBliss::GuidancePreparation::release_unused(
                $artifact_lease, sub { $log->warn(@_) }) if $artifact_lease;
            push @{$artifacts->{guidance_provider_diagnostics}}, {
                provider_id => $provider_id,
                state => 'neutral_failure',
                message => 'native provider configuration was unavailable',
            };
            next;
        }
        if ($registered_lease || grep { ref($_) eq 'HASH' && ref($_->{consistency}) eq 'HASH'
                && ($_->{consistency}{kind} || '') =~ /^(?:snapshot|generation_guard)$/ }
                @{ref($config->{resources_v3}) eq 'ARRAY' ? $config->{resources_v3} : []}) {
            # Bind the same explicit list after serialization for artifact-only leases.
            $config->{resources_v3} = [] if !exists($config->{resources_v3})
                && ($config->{spi_version} || 0) == 3
                && ref($config->{resources}) eq 'ARRAY' && !@{$config->{resources}};
            my $lease_id = 'bcb-' . ++$guidance_lease_serial;
            my $held = $registry && ref($config->{artifacts}) eq 'ARRAY'
                && ref($config->{resources_v3}) eq 'ARRAY'
                && defined($config->{id}) && !ref($config->{id}) && length($config->{id})
                && eval { $registry->hold($lease_id, $registered_lease,
                    $config->{resources_v3}, $config->{artifacts}) };
            if ($held) {
                push @{$artifacts->{guidance_lease_records}}, {
                    lease_id => $lease_id, provider_id => $config->{id}, plugin_provider_id => $provider_id,
                };
                push @policy, @provider_policy;
                push @addons, $config;
                next;
            }
            Plugins::BetterCallBliss::GuidancePreparation::release_unused(
                $artifact_lease, sub { $log->warn(@_) }) if $artifact_lease;
            push @{$artifacts->{guidance_provider_diagnostics}}, {
                provider_id => $provider_id,
                state => 'neutral_failure',
                message => 'immutable resource lease lifecycle is not yet supported',
            };
            $log->warn("Guidance provider $provider_id unavailable: immutable resource lease lifecycle is not yet supported");
            next;
        }
        push @policy, @provider_policy;
        push @addons, $config;
    }

    delete @{$selection}{qw(
        recording_guidance_percent artist_guidance_percent artist_guidance_mode
        guidance_as_of_unix_seconds last_played_horizon_days library_age_horizon_days
        playcount_influence last_played_influence library_age_influence
    )};
    $request->{guidance_policy} = \@policy;
    $request->{guidance_addons} = \@addons;
    normalize_request_types($request);
    return $request;
}

sub _repeat_key {
    my $value = shift;
    return '' unless defined $value;
    $value = lc "$value";
    $value =~ s/^\s+|\s+$//g;
    $value =~ s/\s+/ /g;
    return $value;
}

sub _minimum_tracks_for_repeat_window {
    my ($source_tracks, $field, $window) = @_;
    return scalar @$source_tracks unless $window && $window > 0;
    my %counts;
    for my $track (@$source_tracks) {
        my $key = _repeat_key($track->{$field});
        next unless length $key;
        $counts{$key}++;
    }
    my $minimum = scalar @$source_tracks;
    for my $count (values %counts) {
        next unless $count > 1;
        my $needed = ($count - 1) * ($window + 1) + 1;
        $minimum = $needed if $needed > $minimum;
    }
    return $minimum;
}

sub _minimum_tracks_for_artist_window {
    my ($source_tracks, $window, $mode) = @_;
    return scalar @$source_tracks unless $window && $window > 0;
    my %counts;
    for my $track (@$source_tracks) {
        my %seen;
        for my $key (
            Plugins::BetterCallBliss::RepeatIdentity::repeat_keys_for_track(
                $track, $mode,
            )
        ) {
            $counts{$key}++ if length($key || '') && !$seen{$key}++;
        }
    }
    my $minimum = scalar @$source_tracks;
    for my $count (values %counts) {
        next unless $count > 1;
        my $needed = ($count - 1) * ($window + 1) + 1;
        $minimum = $needed if $needed > $minimum;
    }
    return $minimum;
}

sub _minimum_repeat_safe_target {
    my ($source_tracks, $options) = @_;
    my $minimum = scalar @$source_tracks;
    my $artist_minimum = _minimum_tracks_for_artist_window(
        $source_tracks, $options->{artist_window},
        $options->{artist_repeat_mode},
    );
    my $album_minimum = _minimum_tracks_for_repeat_window(
        $source_tracks, 'album', $options->{album_window},
    );
    $minimum = $artist_minimum if $artist_minimum > $minimum;
    $minimum = $album_minimum if $album_minimum > $minimum;
    return $minimum;
}

sub _assert_reorder_repeat_feasibility {
    my ($source_tracks, $options) = @_;
    my $minimum = _minimum_repeat_safe_target($source_tracks, $options);
    my $count = scalar @$source_tracks;
    die "The selected repeat constraints cannot be satisfied by reordering these $count tracks: at least $minimum tracks are needed. Reduce the repeat windows or disable repeat constraints for this preview.\n"
        if $minimum > $count;
    return 1;
}

sub _minimum_repeat_spacing_additions_for_order {
    my ($source_tracks, $options) = @_;
    return 0 unless ref($source_tracks) eq 'ARRAY' && @$source_tracks > 1;

    my @cumulative = (0) x scalar(@$source_tracks);
    for my $right (1 .. $#$source_tracks) {
        $cumulative[$right] = $cumulative[$right - 1];
        for my $left (0 .. $right - 1) {
            my $window = 0;
            if (($options->{artist_window} || 0) > 0
                && Plugins::BetterCallBliss::RepeatIdentity::tracks_repeat_artist(
                    $source_tracks->[$left], $source_tracks->[$right],
                    $options->{artist_repeat_mode},
                )) {
                $window = 0 + $options->{artist_window};
            }
            if (($options->{album_window} || 0) > $window) {
                my $left_album = _repeat_key($source_tracks->[$left]->{album});
                my $right_album = _repeat_key($source_tracks->[$right]->{album});
                $window = 0 + $options->{album_window}
                    if length($left_album) && $left_album eq $right_album;
            }
            if (($options->{track_window} || 0) > $window) {
                my $left_id = $source_tracks->[$left]->{id} || '';
                my $right_id = $source_tracks->[$right]->{id} || '';
                $window = 0 + $options->{track_window}
                    if length($left_id) && $left_id eq $right_id;
            }
            next unless $window > 0;
            my $required = $cumulative[$left] + $window + 1 - ($right - $left);
            $cumulative[$right] = $required
                if $required > $cumulative[$right];
        }
    }
    return $cumulative[-1];
}

sub _repeat_safe_target_error {
    my ($source_count, $target, $minimum) = @_;
    my $needed = $minimum - $source_count;
    my $requested = $target - $source_count;
    $requested = 0 if $requested < 0;
    return 'The selected repeat windows need a final playlist of at least '
        . $minimum . ' tracks for this source ('
        . $needed
        . ($needed == 1 ? ' additional track' : ' additional tracks')
        . '), but the current request targets '
        . $target . ' tracks ('
        . $requested
        . ($requested == 1 ? ' addition' : ' additions')
        . '). Increase the chosen amount, use Add spacing tracks as needed with a large enough maximum, or relax the repeat windows.';
}

sub _build_sequence_request {
    my ($args) = @_;
    my $build_started_at = time();
    my @build_timings;
    my $phase_started_at = $build_started_at;
    my $record_timing = sub {
        my $name = shift;
        my $now = time();
        push @build_timings, [$name, int(1000 * ($now - $phase_started_at))];
        $phase_started_at = $now;
    };
    my $job_id = $args->{job_id};
    my $semantic_path = $args->{semantic_path};
    my $job_input = $args->{job_input};
    my $tracks = $args->{tracks};
    my $title = $args->{title};
    my $playlist = $args->{playlist};
    my $error_prefix = $args->{error_prefix} || 'Source';
    my $route_rejoins_queue = $args->{route_rejoins_queue} ? 1 : 0;
    my $route_destination_track_count =
        0 + ($args->{route_destination_track_count} || 1);

    my $capability = Plugins::BetterCallBliss::BlissCompatibility::snapshot();
    $record_timing->('capability');
    _yield_to_lms();
    die join('; ', @{$capability->{problems}}) unless $capability->{ready};
    my $options = Plugins::BetterCallBliss::JobOptions::normalize(
        $capability, $job_input,
    );
    $record_timing->('options');
    _yield_to_lms();
    # Guidance providers must see the same reference instant for every
    # bounded batch in this job. This is deliberately captured once before
    # candidate inventory preparation, not recomputed in a provider.
    $options->{guidance_as_of_unix_seconds} = int(time())
        unless defined $options->{guidance_as_of_unix_seconds};
    my $candidate_library =
        Plugins::BetterCallBliss::CandidateLibrary::describe(
            $options->{candidate_library_id},
        );
    $record_timing->('candidate_library');
    _yield_to_lms();
    $options->{candidate_library_id} = $candidate_library->{id};
    $options->{candidate_library_name} = $candidate_library->{name};
    $options->{generation_seed} = _job_seed($job_id)
        unless defined $options->{generation_seed};

    my ($source_tracks, $labels, $original_positions, $track_urls)
        = _track_bundle($tracks, $capability, $error_prefix, 2);
    $record_timing->('source_tracks');
    _yield_to_lms();
    my $minimum_route_tracks =
        1 + $route_destination_track_count + ($route_rejoins_queue ? 1 : 0);
    die "$error_prefix does not contain the complete destination block"
        if $options->{extension_mode} eq 'destination_route'
            && @$source_tracks < $minimum_route_tracks;
    my ($history_tracks, $history_labels, $history_positions, $history_urls)
        = _track_bundle($args->{history_tracks} || [], $capability,
            'Listening history', 0);
    $record_timing->('history_tracks');
    _yield_to_lms();
    $labels = {%$history_labels, %$labels};
    $track_urls = {%$history_urls, %$track_urls};
    my $source_count = scalar @$source_tracks;
    _assert_reorder_repeat_feasibility($source_tracks, $options)
        if ($options->{extension_mode} || '') eq 'none'
            && ($options->{ordering_policy} || '') eq 'optimize_order';
    my $internal_gap_count = $source_count - 1;
    my $endpoint_capacity = 2;
    if ($options->{extension_mode} eq 'fixed_gap_count') {
        my $additions = $options->{tracks_per_gap} * $internal_gap_count;
        my $final_count = $source_count + $additions;
        die 'Fill every gap with N bridge tracks would exceed the 500-track final-size limit'
            . chr(10)
            if $final_count > 500;
        $options->{additional_track_count} = $additions;
        $options->{target_track_count} = $final_count;
    }
    if (($options->{addition_purpose} || '') eq 'satisfy_constraints'
        || (($options->{addition_purpose} || '') eq 'automatic_improvement'
            && $options->{satisfy_repeat_windows})) {
        my $preserve_order = ($options->{ordering_policy} || '') eq 'preserve_order';
        my $minimum_repeat_safe_target = _minimum_repeat_safe_target(
            $source_tracks, $options,
        );
        my $needed = $preserve_order
            ? _minimum_repeat_spacing_additions_for_order($source_tracks, $options)
            : $minimum_repeat_safe_target - $source_count;
        die 'The selected repeat windows are already feasible for this source; no spacing tracks are necessary. Use Reorder only or Improve difficult transitions instead.'
            . chr(10)
            if $preserve_order && $needed <= 0
                && ($options->{addition_purpose} || '') ne 'automatic_improvement';
        die _repeat_safe_target_error(
                $source_count,
                $source_count + $options->{max_added_tracks},
                $source_count + $needed,
            )
            . chr(10)
            if $needed > $options->{max_added_tracks};
        $options->{target_track_count} = $source_count + $needed;
        $options->{extension_mode} = 'repeat_window_repair'
            unless ($options->{addition_purpose} || '') eq 'automatic_improvement';
        $options->{constraint_spacing} = 1;
    }
    if (($options->{addition_purpose} || '') eq 'extend_playlist') {
        if (($options->{addition_amount_mode} || '') eq 'target_duration') {
            die 'Reach a target duration requires a compatible bliss-playlist-optimizer' . chr(10)
                unless $capability->{duration_extension_available};
            $options->{duration_preflight} =
                Plugins::BetterCallBliss::DurationTarget::preflight_lms_tracks(
                    $tracks, $options->{target_duration_minutes},
                    $options->{duration_tolerance_below_percent},
                    $options->{duration_tolerance_above_percent},
                );
            my $source_ms = Plugins::BetterCallBliss::DurationTarget::lms_source_milliseconds($tracks);
            my $target_ms = _json_integer($options->{target_duration_minutes}) * 60000;
            my $minimum_ms = $target_ms * (100 - $options->{duration_tolerance_below_percent}) / 100;
            my $maximum_ms = $target_ms * (100 + $options->{duration_tolerance_above_percent}) / 100;
            die 'The source playlist is longer than the maximum permitted duration; '
                . 'increase the target or tolerance, or choose a shorter source.' . chr(10)
                if $source_ms > $maximum_ms;
            $options->{duration_target} = {
                source_ms => _json_integer($source_ms),
                minimum_ms => _json_integer($minimum_ms),
                maximum_ms => _json_integer($maximum_ms),
            };
            $options->{target_track_count} = $source_count + ($source_ms < $minimum_ms ? 1 : 0);
            $options->{additional_track_count} = $options->{target_track_count} - $source_count;
        } elsif (($options->{addition_amount_mode} || '') eq 'target_count') {
            die 'Target track count must exceed the source playlist size'
                if $options->{bridge_target_track_count} <= $source_count;
            $options->{target_track_count} = $options->{bridge_target_track_count};
            $options->{additional_track_count} =
                $options->{target_track_count} - $source_count;
        } elsif (($options->{addition_amount_mode} || '') eq 'double_count') {
            $options->{target_track_count} = 2 * $source_count;
            $options->{additional_track_count} = $source_count;
        } else {
            $options->{target_track_count} =
                $source_count + $options->{additional_track_count};
        }
        die 'Extended playlist final size must not exceed 500 tracks'
            if $options->{target_track_count} > 500;
        die 'Extend playlist target must exceed the source playlist size'
            if $options->{target_track_count} <= $source_count
                && ($options->{addition_amount_mode} || '') ne 'target_duration';
        $options->{extension_mode} = 'fixed_source_extension';
    }
    if ($options->{extension_mode} eq 'automatic'
        || ($options->{extension_mode} eq 'automatic_improvement'
            && !$options->{satisfy_repeat_windows})) {
        my $minimum_repeat_safe_target = _minimum_repeat_safe_target(
            $source_tracks, $options,
        );
        my $preserved_local_conflict = $options->{extension_mode} eq 'automatic_improvement'
            && ($options->{ordering_policy} || '') eq 'preserve_order'
            && _minimum_repeat_spacing_additions_for_order($source_tracks, $options) > 0;
        if ($minimum_repeat_safe_target > $source_count || $preserved_local_conflict) {
            if ($options->{extension_mode} eq 'automatic_improvement') {
                die 'The source tracks cannot satisfy the selected repeat windows without spacing tracks. Enable the spacing goal, increase the maximum-additions budget if necessary, or relax the repeat windows.'
                    . chr(10);
            }
            die 'The source tracks cannot satisfy the selected repeat windows without spacing tracks. Choose Add spacing tracks as needed, increase its maximum-additions budget if necessary, or relax the repeat windows.'
                . chr(10);
        }
    }
    my $exact_like_extension = $options->{extension_mode} eq 'exact_count'
        || $options->{extension_mode} eq 'target_count'
        || $options->{extension_mode} eq 'double_count';
    if ($options->{extension_mode} eq 'target_count') {
        die 'Target track count must exceed the source playlist size'
            if $options->{bridge_target_track_count} <= $source_count;
        $options->{target_track_count} = $options->{bridge_target_track_count};
        $options->{additional_track_count} =
            $options->{target_track_count} - $source_count;
    } elsif ($options->{extension_mode} eq 'double_count') {
        $options->{target_track_count} = 2 * $source_count;
        $options->{additional_track_count} = $source_count;
    }
    if ($exact_like_extension) {
        my $maximum = $internal_gap_count;
        $maximum += $endpoint_capacity
            if $options->{extension_mode} eq 'target_count'
                || $options->{extension_mode} eq 'double_count';
        my $capacity_reason = $options->{extension_mode} eq 'exact_count'
            ? ' because Add exactly N uses one bridge per internal transition.'
            : ' with one bridge per internal transition plus opening/closing slots.';
        die 'The requested target needs ' . $options->{additional_track_count}
            . ($options->{additional_track_count} == 1 ? ' additional track' : ' additional tracks')
            . ', but this source currently supports at most ' . $maximum
            . ($maximum == 1 ? ' addition' : ' additions')
            . $capacity_reason
            . chr(10)
            if $options->{additional_track_count} > $maximum;
    }
    if ($options->{extension_mode} eq 'fixed_source_extension') {
        die 'Extend playlist target must exceed the source playlist size'
            if $options->{target_track_count} <= $source_count
                && ($options->{addition_amount_mode} || '') ne 'target_duration';
        die 'Extend playlist target must not exceed 500 tracks'
            if $options->{target_track_count} > 500;
        my $minimum_repeat_safe_target = _minimum_repeat_safe_target(
            $source_tracks, $options,
        );
        die _repeat_safe_target_error(
                $source_count,
                $options->{target_track_count},
                $minimum_repeat_safe_target,
            )
            . chr(10)
            if $options->{target_track_count} < $minimum_repeat_safe_target
                && !(($options->{addition_amount_mode} || '') eq 'target_duration'
                    && $options->{additional_track_count} > 0);
    }

    my $artifacts = {
        database => {
            path => $capability->{database},
            schema_identity => 'TracksV2',
        },
    };
    $artifacts->{learned_matrix} = {path => $capability->{matrix}}
        if $capability->{matrix_available};

    my %adaptive_gap_context = $options->{algorithm} eq 'adaptive'
        ? (gap_context_mode => $options->{gap_context_mode}) : ();

    my $request = {
        schema_version => 1,
        job_id => $job_id,
        artifacts => $artifacts,
        source_tracks => $source_tracks,
        (@$history_tracks ? (history_tracks => $history_tracks) : ()),
        scoring => {
            algorithm => $options->{algorithm},
            adaptive => {
                seed_limit => _json_integer($options->{seed_limit}, 'seed_limit'),
                learned_percent => _json_integer(
                    $options->{learned_percent}, 'learned_percent',
                ),
            },
            feature_weights => [
                map { _json_number($_, 'feature_weight') }
                @{ref($options->{static_weights}) eq 'HASH'
                    ? Plugins::BetterCallBliss::ExtrasDefaults::expand_weights($options->{static_weights})
                    : ($capability->{feature_weights} || [])}
            ],
            captured_blissmixer_preferences => {
                algorithm => $capability->{algorithm},
                use_adaptive_weights => $capability->{use_adaptive_weights}
                    ? JSON::XS::true : JSON::XS::false,
                use_forest => $capability->{use_forest}
                    ? JSON::XS::true : JSON::XS::false,
                filter_genres => $capability->{filter_genres}
                    ? JSON::XS::true : JSON::XS::false,
                filter_xmas => $capability->{filter_xmas}
                    ? JSON::XS::true : JSON::XS::false,
                genre_groups => $capability->{genre_groups} || [],
                match_all_genres => $capability->{match_all_genres}
                    ? JSON::XS::true : JSON::XS::false,
                use_track_genre => $capability->{use_track_genre}
                    ? JSON::XS::true : JSON::XS::false,
                num_seed_tracks => _json_integer($capability->{seed_limit}),
                no_repeat_artist => _json_integer($capability->{artist_window}),
                no_repeat_album => _json_integer($capability->{album_window}),
                no_repeat_track => _json_integer($capability->{track_window}),
                weight_tempo => _json_integer(
                    $capability->{static_weight_sliders}->{tempo},
                ),
                weight_timbre => _json_integer(
                    $capability->{static_weight_sliders}->{timbre},
                ),
                weight_loudness => _json_integer(
                    $capability->{static_weight_sliders}->{loudness},
                ),
                weight_chroma => _json_integer(
                    $capability->{static_weight_sliders}->{chroma},
                ),
            },
        },
        candidate_policy => {
            genre => {
                restrict_genres => $capability->{filter_genres}
                    ? JSON::XS::true : JSON::XS::false,
                exclude_christmas => $capability->{exclude_christmas}
                    ? JSON::XS::true : JSON::XS::false,
                genre_groups => $capability->{genre_groups} || [],
                match_all_genres => $capability->{match_all_genres}
                    ? JSON::XS::true : JSON::XS::false,
                use_track_genre => $capability->{use_track_genre}
                    ? JSON::XS::true : JSON::XS::false,
            },
        },
        selection => {
            variation_percent => _json_integer(
                $options->{variation_percent}, 'variation_percent',
            ),
            generation_seed => _json_integer(
                $options->{generation_seed}, 'generation_seed',
            ),
            playcount_influence => $options->{extension_mode} ne 'none'
                ? _json_integer($options->{playcount_influence}) : 0,
            last_played_influence => $options->{extension_mode} ne 'none'
                ? _json_integer($options->{last_played_influence}) : 0,
            library_age_influence => $options->{extension_mode} ne 'none'
                ? _json_integer($options->{library_age_influence}) : 0,
            recording_guidance_percent => $options->{extension_mode} ne 'none'
                ? _json_integer($options->{lastfm_track_guidance_percent}) : 0,
            artist_guidance_percent => $options->{extension_mode} ne 'none'
                ? _json_integer($options->{lastfm_artist_guidance_percent}) : 0,
            artist_guidance_mode => $options->{lastfm_artist_mode},
            guidance_as_of_unix_seconds => _json_integer(
                $options->{guidance_as_of_unix_seconds},
                'guidance_as_of_unix_seconds',
            ),
            last_played_horizon_days => _json_integer(
                $options->{last_played_horizon_days},
                'last_played_horizon_days',
            ),
            library_age_horizon_days => _json_integer(
                $options->{library_age_horizon_days},
                'library_age_horizon_days',
            ),
        },
        route => {
            ordering_policy => $options->{extension_mode} eq 'destination_route'
                ? 'queue_destination' : $options->{ordering_policy},
            ($options->{extension_mode} eq 'destination_route' ? (
                start_track_id => $source_tracks->[
                    -$minimum_route_tracks
                ]->{id},
                destination_track_id => $source_tracks->[
                    -$minimum_route_tracks + 1
                ]->{id},
                ($route_destination_track_count > 1 ? (
                    destination_track_ids => [
                        map { $source_tracks->[$_]->{id} }
                        (-$minimum_route_tracks + 1)
                            .. (-$minimum_route_tracks + $route_destination_track_count)
                    ],
                ) : ()),
                ($route_rejoins_queue ? (
                    rejoin_track_id => $source_tracks->[-1]->{id},
                ) : ()),
            ) : ()),
            objective => 'bottleneck_then_sum',
            search => {
                deterministic_seed => $options->{variation_percent} > 0
                    ? _json_integer($options->{generation_seed}) : 20260721,
                restart_count => _json_integer($options->{restart_count}),
            },
        },
        repeat_windows => {
            artist => _json_integer($options->{artist_window}),
            album => _json_integer($options->{album_window}),
            track => _json_integer($options->{track_window}),
            artist_identity_mode => $options->{artist_repeat_mode},
        },
        extension => $options->{extension_mode} eq 'automatic_improvement' ? {
                mode => 'automatic_improvement',
                %adaptive_gap_context,
                candidate_limit => _json_integer(16),
                shortlist_limit => _json_integer(256),
                max_added_tracks => _json_integer($options->{max_added_tracks}),
                satisfy_repeat_windows => $options->{satisfy_repeat_windows}
                    ? JSON::XS::true : JSON::XS::false,
                smooth_transitions => $options->{smooth_transitions}
                    ? JSON::XS::true : JSON::XS::false,
                ($options->{smooth_transitions} ? (
                    trigger_percentile => $options->{trigger_percent} / 100,
                ) : ()),
            }
            : $options->{extension_mode} eq 'automatic' ? {
                mode => 'automatic',
                %adaptive_gap_context,
                candidate_limit => _json_integer(5),
                shortlist_limit => _json_integer(256),
                max_added_tracks => _json_integer($options->{max_added_tracks}),
                trigger_percentile => $options->{trigger_percent} / 100,
            }
            : $options->{extension_mode} eq 'fixed_gap_count' ? {
                mode => 'fixed_gap_count',
                %adaptive_gap_context,
                candidate_limit => _json_integer(16),
                shortlist_limit => _json_integer(256),
                tracks_per_gap => _json_integer(
                    $options->{tracks_per_gap}, 'tracks_per_gap',
                ),
            }
            : $options->{extension_mode} eq 'repeat_window_repair' ? {
                mode => 'repeat_window_repair',
                %adaptive_gap_context,
                candidate_limit => _json_integer(16),
                shortlist_limit => _json_integer(256),
                max_added_tracks => _json_integer($options->{max_added_tracks}),
            }
            : $exact_like_extension ? {
                mode => 'exact_count',
                %adaptive_gap_context,
                candidate_limit => _json_integer(5),
                shortlist_limit => _json_integer(256),
                max_tracks_per_gap => _json_integer(1),
                allow_opening_track => ($options->{extension_mode} ne 'exact_count'
                    && $options->{additional_track_count} > $internal_gap_count)
                    ? JSON::XS::true : JSON::XS::false,
                allow_closing_track => ($options->{extension_mode} ne 'exact_count'
                    && $options->{additional_track_count} > $internal_gap_count)
                    ? JSON::XS::true : JSON::XS::false,
                additional_track_count => _json_integer($options->{additional_track_count}),
            }
            : $options->{extension_mode} eq 'fixed_source_extension' ? {
                mode => 'fixed_source_extension',
                shortlist_limit => _json_integer(256),
                target_track_count => _json_integer($options->{target_track_count}),
                (($options->{addition_amount_mode} || '') eq 'target_duration' ? (
                    duration_target => $options->{duration_target},
                ) : ()),
                (($options->{constraint_spacing} || 0) ? (
                    max_added_tracks => _json_integer($options->{max_added_tracks}),
                ) : ()),
            }
            : $options->{extension_mode} eq 'destination_route' ? {
                mode => 'destination_route',
                destination_mode => $options->{route_length_policy},
                search_effort => $options->{route_search_effort},
                ($options->{route_length_policy} eq 'automatic' ? (
                    direct_transition_caution => $options->{route_direct_caution},
                ) : ()),
                candidate_limit => _json_integer(
                    $options->{route_search_effort} eq 'thorough' ? 16
                        : $options->{route_search_effort} eq 'balanced' ? 8 : 6,
                ),
                shortlist_limit => _json_integer(
                    $options->{route_search_effort} eq 'thorough' ? 512
                        : $options->{route_search_effort} eq 'balanced' ? 256 : 128,
                ),
                max_added_tracks => _json_integer(
                    $options->{route_length_policy} eq 'exact'
                        ? $options->{route_exact_intermediates}
                        : $options->{route_max_intermediates},
                ),
                ($options->{route_length_policy} eq 'automatic' ? (
                    min_added_tracks => _json_integer(
                        $options->{route_min_intermediates},
                    ),
                ) : ()),
                trigger_percentile => $options->{trigger_percent} / 100,
                ($options->{route_length_policy} eq 'exact' ? (
                    additional_track_count => _json_integer(
                        $options->{route_exact_intermediates},
                    ),
                ) : ()),
            }
            : {mode => 'none'},
        semantic_evidence => {
            path => $semantic_path,
            schema_identity => 'semantic-evidence-v1',
        },
        output => {
            include_private_paths => JSON::XS::false,
            include_rejected_candidates => JSON::XS::false,
        },
    };
    normalize_request_types($request);

    $record_timing->('request');
    my $total_ms = int(1000 * (time() - $build_started_at));
    if ($total_ms >= 1000 || (main::DEBUGLOG && $log->is_debug)) {
        $log->info(
            'job=' . ($job_id || 'unknown')
            . ' request_build_timing total_ms=' . $total_ms
            . ' phases=' . join(',', map { $_->[0] . ':' . $_->[1] }
                @build_timings)
        );
    }

    return {
        request => $request,
        playlist => $playlist,
        playlist_title => $title,
        labels => $labels,
        original_positions => $original_positions,
        track_urls => $track_urls,
        capability => $capability,
        history_track_ids => [map { $_->{id} } @$history_tracks],
        options => $options,
        candidate_library => $candidate_library,
    };
}

sub build_sequence_request {
    my ($title, $tracks, $job_id, $semantic_path, $job_input, $history_tracks,
        $route_rejoins_queue, $route_destination_track_count) = @_;
    return _build_sequence_request({
        title => $title,
        tracks => $tracks,
        job_id => $job_id,
        semantic_path => $semantic_path,
        history_tracks => $history_tracks,
        route_rejoins_queue => $route_rejoins_queue,
        route_destination_track_count => $route_destination_track_count,
        job_input => $job_input,
        error_prefix => $title || 'Source',
    });
}

sub build_queue_request {
    my ($player_id, $scope, $job_id, $semantic_path, $job_input) = @_;
    my $snapshot = _queue_snapshot($player_id, $scope);
    my $title = 'Queue snapshot: ' . $snapshot->{player_name};
    $title .= ' (' . $snapshot->{scope} . ')';
    my $built = _build_sequence_request({
        title => $title,
        tracks => $snapshot->{tracks},
        job_id => $job_id,
        semantic_path => $semantic_path,
        job_input => $job_input,
        error_prefix => 'Queue snapshot',
    });
    $built->{queue_snapshot} = $snapshot;
    return $built;
}
sub build_reorder_request {
    my ($playlist_id, $job_id, $semantic_path, $job_input) = @_;
    my $playlist = Slim::Schema->find('Playlist', $playlist_id);
    die "Saved playlist not found" unless $playlist && $playlist->can('tracks');
    my $capture_started_at = time();
    my $track_resultset = $playlist->tracks;
    my @tracks;
    if (blessed($track_resultset) && $track_resultset->can('next')) {
        while (my $track = $track_resultset->next) {
            push @tracks, $track;
            _yield_to_lms();
        }
    } else {
        @tracks = $playlist->tracks;
        _yield_to_lms() for @tracks;
    }
    my $capture_ms = int(1000 * (time() - $capture_started_at));
    if ($capture_ms >= 1000 || (main::DEBUGLOG && $log->is_debug)) {
        $log->info(
            'job=' . ($job_id || 'unknown')
            . ' source_capture_timing total_ms=' . $capture_ms
            . ' tracks=' . scalar(@tracks)
        );
    }
    die "At least two local tracks are required" unless @tracks >= 2;
    return _build_sequence_request({
        playlist => $playlist,
        title => undef,
        tracks => \@tracks,
        job_id => $job_id,
        semantic_path => $semantic_path,
        job_input => $job_input,
        error_prefix => 'Playlist',
    });
}

1;
