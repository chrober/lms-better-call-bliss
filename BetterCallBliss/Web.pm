package Plugins::BetterCallBliss::Web;

use strict;
use File::Basename qw(basename dirname);
use POSIX qw(strftime);
use Scalar::Util qw(looks_like_number);
use lib dirname(__FILE__);
use URI::Escape qw(uri_escape_utf8);
use Slim::Schema;
use Slim::Player::Client;
use Slim::Player::Playlist;
use Slim::Player::Source;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Misc;
use Slim::Utils::Unicode;
use Slim::Utils::Strings qw(string);
use Slim::Web::HTTP;
use Slim::Web::Pages;
use Plugins::BetterCallBliss::AlbumDestination;
use Plugins::BetterCallBliss::BlissCompatibility;
use Plugins::BetterCallBliss::CandidateInventory;
use Plugins::BetterCallBliss::CandidateLibrary;
use Plugins::BetterCallBliss::DurationTarget;
use Plugins::BetterCallBliss::GuidanceReporting;
use Plugins::BlissGuidance::SettingsModel;
use Plugins::BetterCallBliss::JobOptions;
use Plugins::BetterCallBliss::ExtrasDefaults;
use Plugins::BetterCallBliss::Jobs;
use Plugins::BetterCallBliss::PlaylistWriter;
use Plugins::BetterCallBliss::RouteMode;

my $log = Slim::Utils::Log::logger('plugin.bettercallbliss');
my $plugin_prefs = preferences('plugin.bettercallbliss');
my $page = 'plugins/BetterCallBliss/index.html';
my $icon =
    'plugins/BetterCallBliss/html/images/bettercallbliss_svg.png';

sub init {
    Slim::Web::Pages->addPageFunction($page, \&handler);
    Slim::Web::Pages->addPageLinks(
        'plugins', {'PLUGIN_BETTERCALLBLISS_NAME' => $page},
    );
    Slim::Web::Pages->addPageLinks(
        'icons', {'PLUGIN_BETTERCALLBLISS_NAME' => $icon},
    );
}

sub shutdown {
    Slim::Web::Pages->addPageLinks(
        'plugins', {'PLUGIN_BETTERCALLBLISS_NAME' => undef},
    );
    Slim::Web::Pages->addPageLinks(
        'icons', {'PLUGIN_BETTERCALLBLISS_NAME' => undef},
    );
}

sub _playlist_title {
    my $playlist = shift;
    my $url = eval { $playlist->url } || '';
    if ($url =~ /^file:/i) {
        my $path = Slim::Utils::Misc::pathFromFileURL($url);
        my $decoded = Slim::Utils::Unicode::utf8decode_locale($path || '');
        my $filename = basename($decoded || '');
        $filename =~ s/\.[^.]+$//;
        return $filename if length $filename;
    }
    return $playlist->title || $playlist->name;
}

sub _playlist_title_from_values {
    my ($url, $title) = @_;
    $url ||= '';
    if ($url =~ /^file:/i) {
        my $path = Slim::Utils::Misc::pathFromFileURL($url);
        my $decoded = Slim::Utils::Unicode::utf8decode_locale($path || '');
        my $filename = basename($decoded || '');
        $filename =~ s/\.[^.]+$//;
        return $filename if length $filename;
    }
    return defined $title && length $title ? $title : $url;
}

sub _players {
    my @rows;
    for my $player (Slim::Player::Client::clients()) {
        next unless $player;
        my $id = eval { $player->id } || '';
        next unless length $id;
        my $name = eval { $player->name } || $id;
        push @rows, {
            id => $id,
            name => $name,
            power => eval { $player->power } ? 1 : 0,
            queue_count => 0 + (eval { Slim::Player::Playlist::count($player) } || 0),
            current_index => 0 + (eval { Slim::Player::Source::playingSongIndex($player) } || 0),
            active => ((eval { Slim::Player::Source::playmode($player) } || '') =~ /^(?:play|pause)$/) ? 1 : 0,
        };
    }
    @rows = sort { lc($a->{name} || '') cmp lc($b->{name} || '') } @rows;
    return \@rows;
}

sub _player_name {
    my $player_id = shift || '';
    return '' unless length $player_id;
    my $player = Slim::Player::Client::getClient($player_id);
    return $player ? (eval { $player->name } || $player_id) : $player_id;
}

sub _track_label {
    my $track_id = shift;
    return '' unless defined $track_id && "$track_id" =~ /^\d+$/;
    my $track = Slim::Schema->find('Track', int($track_id));
    return '' unless $track;
    my $artist = eval { $track->artistName } || 'Unknown Artist';
    my $title = eval { $track->title } || eval { $track->path } || 'Unknown Title';
    return "$artist - $title";
}

sub _route_context {
    my $form = shift || {};
    return unless ($form->{source_mode} || '') eq 'route_to_track';
    my $target_album_id = $form->{route_target_album_id};
    my $target_label = _track_label($form->{route_target_track_id});
    my $target_is_album =
        defined $target_album_id && "$target_album_id" =~ /^\d+$/ ? 1 : 0;
    if ($target_is_album) {
        my $album = Slim::Schema->find('Album', int($target_album_id));
        $target_label = Plugins::BetterCallBliss::AlbumDestination::label($album);
    }
    my $target_track_count = $target_is_album
        ? 0 + ($form->{route_target_album_track_count} || 1) : 1;
    my $route_source = Plugins::BetterCallBliss::RouteMode::normalize_source(
        $form->{route_source},
    ) || 'queue_end';
    return {
        player_id => $form->{route_player_id} || $form->{queue_player_id} || '',
        player_name => _player_name($form->{route_player_id} || $form->{queue_player_id}),
        route_source => $route_source,
        target_track_id => $form->{route_target_track_id},
        target_album_id => $target_album_id,
        target_label => $target_label,
        target_is_album => $target_is_album,
        source_track_count => 1 + $target_track_count
            + ($route_source eq 'round_trip' ? 1 : 0),
    };
}
sub _playlists {
    my @rows;
    my ($playlist_ids_sql, $bind) =
        Slim::Schema->rs('Playlist')->getPlaylistIdsSQL('all', {});
    return \@rows unless $playlist_ids_sql && $bind;
    my $statement = Slim::Schema->dbh->prepare(
        'SELECT tracks.id, tracks.title, tracks.url, COUNT(playlist_track.track) '
        . 'FROM tracks JOIN playlist_track ON playlist_track.playlist = tracks.id '
        . "WHERE tracks.id IN ($playlist_ids_sql) "
        . 'GROUP BY tracks.id, tracks.title, tracks.url'
    );
    $statement->execute(@$bind);
    while (my ($id, $title, $url, $count) = $statement->fetchrow_array) {
        $count = 0 + ($count || 0);
        next unless $count >= 2;
        push @rows, {
            id => 0 + $id,
            title => _playlist_title_from_values($url, $title),
            count => $count,
        };
    }
    $statement->finish;
    return [sort {
        lc($a->{title} || '') cmp lc($b->{title} || '')
    } @rows];
}

sub _escape_html {
    my $value = defined $_[0] ? $_[0] : '';
    $value =~ s/&/&amp;/g;
    $value =~ s/</&lt;/g;
    $value =~ s/>/&gt;/g;
    $value =~ s/"/&quot;/g;
    $value =~ s/'/&#39;/g;
    return $value;
}

sub _form_from_params {
    my ($params, $defaults) = @_;
    my $form = {%$defaults};
    for my $name (qw(
        source_mode playlist_id source_player_id source_queue_scope route_player_id route_target_track_id route_target_album_id route_target_album_track_count route_source quick_route ordering_policy extension_mode addition_purpose addition_amount_mode algorithm seed_limit
        learned_percent artist_window artist_repeat_mode album_window track_window restart_count repeat_constraints_enabled
        variation_percent generation_seed playcount_influence last_played_influence library_age_influence
        route_length_policy route_direct_caution route_min_intermediates route_max_intermediates route_exact_intermediates
        gap_context_mode tracks_per_gap last_played_horizon_days library_age_horizon_days
        satisfy_repeat_windows smooth_transitions
        max_added_tracks trigger_percent additional_track_count bridge_target_track_count target_track_count
        target_duration_minutes duration_tolerance_below_percent duration_tolerance_above_percent output_mode output_name
        queue_player_id queue_action queue_start_playback candidate_library_id
        preview_job_id
        extras_weight_tempo extras_weight_timbre extras_weight_loudness extras_weight_chroma
    )) {
        $form->{$name} = $params->{$name} if defined $params->{$name};
    }
    for my $goal (qw(satisfy_repeat_windows smooth_transitions)) {
        if (exists $params->{$goal . '_present'}) {
            $form->{$goal} = $params->{$goal} ? 1 : 0;
            $form->{$goal . '_present'} = 1;
        }
    }
    if (exists $params->{repeat_constraints_enabled_present}) {
        $form->{repeat_constraints_enabled} = $params->{repeat_constraints_enabled} ? 1 : 0;
    }
    if (!$form->{repeat_constraints_enabled} && exists $params->{saved_satisfy_repeat_windows}) {
        $form->{satisfy_repeat_windows} = $params->{saved_satisfy_repeat_windows} ? 1 : 0;
    }
    for my $name (keys %$params) {
        next unless $name =~ /^guidance_provider_[a-z][a-z0-9-]{1,63}_[a-z][a-z0-9_]{1,63}$/;
        $form->{$name} = $params->{$name};
    }
    $form->{source_mode} = 'saved_playlist'
        unless ($form->{source_mode} || '') eq 'route_to_track'
            || ($form->{source_mode} || '') eq 'player_queue';
    $form->{source_queue_scope} ||= 'full';
    return $form;
}

sub _migrate_legacy_automatic_goals {
    my ($form, $capability) = @_;
    return unless $capability->{automatic_improvement_available};
    my $purpose = $form->{addition_purpose} || '';
    return unless $purpose eq 'automatic' || $purpose eq 'satisfy_constraints';
    $form->{addition_purpose} = 'automatic_improvement';
    $form->{extension_mode} = 'automatic_improvement';
    $form->{satisfy_repeat_windows} = $purpose eq 'satisfy_constraints' ? 1 : 0;
    $form->{smooth_transitions} = $purpose eq 'automatic' ? 1 : 0;
}

sub _guidance_provider_sections {
    my ($capability, $form) = @_;
    $capability ||= {};
    $form ||= {};
    my @sections;
    for my $provider (@{ref($capability->{discovered_guidance_providers}) eq 'ARRAY'
        ? $capability->{discovered_guidance_providers} : []}) {
        next unless ref($provider) eq 'HASH' && $provider->{provider_id};
        my $descriptor = ref($provider->{descriptor}) eq 'HASH'
            ? $provider->{descriptor} : {};
        my $policy = ref($provider->{host_policy}) eq 'HASH'
            ? $provider->{host_policy} : {};
        my $effective = ref($policy->{effective}) eq 'HASH'
            ? $policy->{effective} : {};
        my @controls;
        for my $control (@{$descriptor->{controls} || []}) {
            next unless ref($control) eq 'HASH' && $control->{key}
                && $control->{host_overridable};
            my $field = 'guidance_provider_' . $provider->{provider_id}
                . '_' . $control->{key};
            my $fallbacks = ref($policy->{fallbacks}) eq 'HASH' ? $policy->{fallbacks} : {};
            my $fallback = $fallbacks->{$control->{key}};
            $fallback = $provider->{status}->{effective_default_fallbacks}->{$control->{key}}
                if !defined($fallback)
                    && (($policy->{origins} || {})->{$control->{key}} || '') eq 'provider_default'
                    && ref($provider->{status}) eq 'HASH'
                    && ref($provider->{status}->{effective_default_fallbacks}) eq 'HASH';
            my $tokens = ref($control->{unavailable_value_fallback_tokens}) eq 'HASH'
                ? $control->{unavailable_value_fallback_tokens} : {};
            push @controls, {
                %$control,
                field_name => $field,
                value => exists $form->{$field}
                    ? $form->{$field} : $effective->{$control->{key}},
                fallback_note_token => !exists($form->{$field}) && defined($fallback)
                    ? $tokens->{$fallback} : undef,
                enum_options => Plugins::BlissGuidance::SettingsModel::enum_options($control),
                render_as => $control->{render_as}
                    || ($control->{type} eq 'integer' ? 'slider' : ''),
            };
        }
        my $enabled_field = 'guidance_provider_' . $provider->{provider_id} . '_enabled';
        my $enabled = exists $form->{$enabled_field . '_present'}
            ? ($form->{$enabled_field} ? 1 : 0) : ($policy->{enabled} ? 1 : 0);
        push @sections, {
            provider_id => $provider->{provider_id},
            display_name => $descriptor->{display_name} || $provider->{provider_id},
            available => $provider->{available} ? 1 : 0,
            enabled => $enabled,
            enabled_field => $enabled_field,
            valid => $policy->{valid} ? 1 : 0,
            diagnostic => $provider->{diagnostic} || $policy->{diagnostic} || '',
            controls => \@controls,
        };
    }
    return \@sections;
}

sub _form_from_job {
    my ($job, $defaults) = @_;
    my $options = ref($job->{options}) eq 'HASH' ? $job->{options} : {};
    my %params = (%$options, playlist_id => $job->{playlist_id});
    if (exists $options->{repeat_constraints_enabled} && !$options->{repeat_constraints_enabled}) {
        $params{satisfy_repeat_windows} = $options->{saved_satisfy_repeat_windows}
            if exists $options->{saved_satisfy_repeat_windows};
        for my $name (qw(artist_window album_window track_window)) {
            $params{$name} = $options->{'saved_' . $name} if exists $options->{'saved_' . $name};
        }
    }
    for my $provider_id (keys %{ref($options->{guidance_provider_policies}) eq 'HASH'
        ? $options->{guidance_provider_policies} : {}}) {
        my $policy = $options->{guidance_provider_policies}->{$provider_id};
        next unless ref($policy) eq 'HASH' && ref($policy->{effective}) eq 'HASH';
        my $enabled_field = 'guidance_provider_' . $provider_id . '_enabled';
        $params{$enabled_field . '_present'} = 1;
        $params{$enabled_field} = $policy->{enabled} ? 1 : 0;
        for my $key (keys %{$policy->{effective}}) {
            $params{'guidance_provider_' . $provider_id . '_' . $key}
                = $policy->{effective}->{$key};
        }
    }
    my $captured_weights = ref($options->{static_weights}) eq 'HASH'
        ? $options->{static_weights}
        : ref($job->{capability}) eq 'HASH' ? $job->{capability}->{static_weight_sliders} : undef;
    if (ref($captured_weights) eq 'HASH') {
        $params{'extras_weight_' . $_} = $captured_weights->{$_}
            for qw(tempo timbre loudness chroma);
    }
    if (($job->{source_mode} || '') eq 'player_queue') {
        $params{source_mode} = 'player_queue';
        $params{source_player_id} = $job->{source_player_id};
        $params{source_queue_scope} = $job->{source_queue_scope};
    }
    if ($job->{route_to_track}) {
        $params{source_mode} = 'route_to_track';
        $params{route_player_id} = $job->{route_player_id};
        $params{route_target_track_id} = $job->{route_target_track_id};
        $params{route_target_album_id} = $job->{route_target_album_id};
        $params{route_target_album_track_count} =
            $job->{route_target_album_track_count};
        $params{route_source} = $job->{route_source} || 'queue_end';
        $params{queue_player_id} = $options->{queue_player_id} || $job->{route_player_id};
        $params{quick_route} = $job->{quick_route} ? 1 : 0;
    }
    my $form = _form_from_params(\%params, $defaults);
    $form->{output_name_generated} =
        $options->{output_name_generated} ? 1 : 0;
    $form->{generation_seed} = ''
        unless $options->{generation_seed_supplied};
    return $form;
}


sub _job_mode_label {
    my $job = shift || {};
    my $options = ref($job->{options}) eq 'HASH' ? $job->{options} : {};
    my $purpose = $options->{addition_purpose} || '';
    return Plugins::BetterCallBliss::RouteMode::action_name(
        $job->{route_source},
    ) if $job->{route_to_track};
    return string('PLUGIN_BETTERCALLBLISS_JOB_REORDER') if ($options->{extension_mode} || 'none') eq 'none';
    return string('PLUGIN_BETTERCALLBLISS_AUTO_IMPROVE') if $purpose eq 'automatic_improvement'
        || ($options->{extension_mode} || '') eq 'automatic_improvement';
    return string('PLUGIN_BETTERCALLBLISS_JOB_DIFFICULT_TRANSITIONS') if $purpose eq 'automatic'
        || ($options->{extension_mode} || '') eq 'automatic';
    return string('PLUGIN_BETTERCALLBLISS_EXTRAS_OLD_SPACING')
        if $purpose eq 'satisfy_constraints';
    return string('PLUGIN_BETTERCALLBLISS_EXTEND_PLAYLIST') if $purpose eq 'extend_playlist'
        || ($options->{extension_mode} || '') eq 'fixed_source_extension';
    return string('PLUGIN_BETTERCALLBLISS_EXTRAS_FIXED_GAP_OPTION')
        if $purpose eq 'fixed_gap_count'
            || ($options->{extension_mode} || '') eq 'fixed_gap_count';
    return string('PLUGIN_BETTERCALLBLISS_JOB_STRICT_GAP');
}

sub _job_summary {
    my $job = shift || {};
    my $options = ref($job->{options}) eq 'HASH' ? $job->{options} : {};
    my $started = int($job->{started_at} || 0);
    my $finished = int($job->{finished_at} || 0);
    my $elapsed = int(($finished || time()) - ($job->{started_at} || time()));
    $elapsed = 0 if $elapsed < 0;
    my $state = $job->{state} || 'unknown';
    my $status = $job->{stage} || $state;
    if ($state eq 'failed') {
        $status = string('PLUGIN_BETTERCALLBLISS_JOB_FAILED', $job->{error_code} || 'UNKNOWN_FAILURE');
    } elsif ($state eq 'completed') {
        $status = ($options->{extension_mode} || 'none') ne 'none'
            ? string('PLUGIN_BETTERCALLBLISS_JOB_COMPLETED_ADDED', 0 + ($job->{added_track_count} || 0))
            : string('PLUGIN_BETTERCALLBLISS_JOB_COMPLETED');
    } elsif ($state eq 'cancelled') {
        $status = string('PLUGIN_BETTERCALLBLISS_JOB_CANCELLED');
    }
    return {
        id => $job->{id},
        state => $state,
        stage => $job->{stage} || '',
        status => $status,
        status_detail => Plugins::BetterCallBliss::Jobs::status_detail($job),
        status_detail_lines => Plugins::BetterCallBliss::Jobs::status_detail_lines($job),
        title => $job->{playlist_title} || string('PLUGIN_BETTERCALLBLISS_EXTRAS_UNTITLED'),
        mode => _job_mode_label($job),
        started_at => $started,
        started_text => Plugins::BetterCallBliss::Jobs::start_text($started),
        duration_text => Plugins::BetterCallBliss::Jobs::duration_text($elapsed),
        live_status => Plugins::BetterCallBliss::Jobs::compact_status($job),
        elapsed_seconds => $elapsed,
        can_cancel => $state eq 'running' ? 1 : 0,
        can_open => 1,
    };
}

sub _job_lists {
    my @summaries = map { _job_summary($_) } Plugins::BetterCallBliss::Jobs::all();
    my @running = grep { ($_->{state} || '') eq 'running' } @summaries;
    my @recent = grep { ($_->{state} || '') ne 'running' } @summaries;
    my $limit = Plugins::BetterCallBliss::Jobs::history_limit();
    splice(@recent, $limit) if defined($limit) && @recent > $limit;
    return (\@running, \@recent);
}

sub _guidance_stats {
    my $additions = shift;
    my %stats = (
        total => 0,
        lastfm_any => 0,
        lastfm_artist => 0,
        lastfm_track => 0,
        listenbrainz_any => 0,
        listenbrainz_artist => 0,
        listenbrainz_track => 0,
        playcount => 0,
        last_played => 0,
        album_playcount => 0,
        artist_playcount => 0,
        album_last_played => 0,
        artist_last_played => 0,
        library_age => 0,
        other => 0,
        other_providers => {},
        none => 0,
    );
    for my $addition (@{$additions || []}) {
        next unless ref($addition) eq 'HASH';
        $stats{total}++;
        my ($lastfm_any, $lastfm_artist, $lastfm_track, $playcount, $last_played, $library_age) = (0, 0, 0, 0, 0, 0);
        my ($listenbrainz_any, $listenbrainz_artist, $listenbrainz_track) = (0, 0, 0);
        my ($any, $other) = (0, 0);
        my %aggregate;
        my %other_providers;
        for my $contribution (@{$addition->{guidance_contributions} || []}) {
            next unless ref($contribution) eq 'HASH';
            my $provider = lc($contribution->{provider_id} || '');
            my $channel = lc($contribution->{channel} || '');
            next unless length($provider) && length($channel);
            next if defined($contribution->{contribution})
                && looks_like_number($contribution->{contribution})
                && $contribution->{contribution} == 0;
            $any = 1;
            if ($provider eq 'lastfm-guidance' && $channel =~ /^lastfm_(?:track|artist)$/) {
                $lastfm_any = 1;
                if ($channel eq 'lastfm_track') {
                    $lastfm_track = 1;
                } elsif ($channel eq 'lastfm_artist') {
                    $lastfm_artist = 1;
                }
            }
            if ($provider eq 'listenbrainz-guidance') {
                $listenbrainz_artist = 1 if $channel eq 'listenbrainz_artist';
                $listenbrainz_track = 1 if $channel eq 'listenbrainz_track';
                $listenbrainz_any = 1 if $listenbrainz_artist || $listenbrainz_track;
            }
            $playcount = 1 if $provider eq 'library-signals-guidance'
                && $channel eq 'playcount';
            $last_played = 1 if $provider eq 'library-signals-guidance'
                && $channel eq 'last_played';
            $library_age = 1 if $provider eq 'library-signals-guidance'
                && $channel eq 'library_age';
            if ($provider eq 'library-signals-guidance'
                && $channel =~ /^(?:album|artist)_(?:playcount|last_played)$/) {
                $aggregate{$channel} = 1;
                $playcount = 1 if $channel =~ /_playcount$/;
                $last_played = 1 if $channel =~ /_last_played$/;
            }
            unless (($provider eq 'lastfm-guidance' && $channel =~ /^lastfm_(?:track|artist)$/)
                || ($provider eq 'listenbrainz-guidance' && $channel =~ /^listenbrainz_(?:track|artist)$/)
                || ($provider eq 'library-signals-guidance' && $channel =~ /^(?:(?:album|artist)_)?(?:playcount|last_played)$|^library_age$/)) {
                $other = 1;
                $other_providers{$provider} = 1;
            }
        }
        $stats{lastfm_any}++ if $lastfm_any;
        $stats{lastfm_artist}++ if $lastfm_artist;
        $stats{lastfm_track}++ if $lastfm_track;
        $stats{listenbrainz_any}++ if $listenbrainz_any;
        $stats{listenbrainz_artist}++ if $listenbrainz_artist;
        $stats{listenbrainz_track}++ if $listenbrainz_track;
        $stats{playcount}++ if $playcount;
        $stats{last_played}++ if $last_played;
        $stats{library_age}++ if $library_age;
        $stats{$_}++ for keys %aggregate;
        $stats{other}++ if $other;
        $stats{other_providers}->{$_}++ for keys %other_providers;
        $stats{none}++ unless $any;
    }
    return \%stats;
}

sub _guidance_summary_lines {
    my ($stats, $options) = @_;
    $stats ||= {};
    $options ||= {};
    my $policies = ref($options->{guidance_provider_policies}) eq 'HASH'
        ? $options->{guidance_provider_policies} : {};
    my $lastfm = ref($policies->{lastfm}) eq 'HASH' ? $policies->{lastfm} : undef;
    my $listenbrainz = ref($policies->{listenbrainz}) eq 'HASH' ? $policies->{listenbrainz} : undef;
    my $library = ref($policies->{'library-signals'}) eq 'HASH' ? $policies->{'library-signals'} : undef;
    my @lines;
    if (($lastfm ? $lastfm->{enabled} : $options->{lastfm_enabled}) || $stats->{lastfm_any}) {
        push @lines, string('PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_LASTFM',
            @$stats{qw(lastfm_any total lastfm_track lastfm_artist)});
    }
    if (($listenbrainz && $listenbrainz->{enabled}) || $stats->{listenbrainz_any}) {
        push @lines, string('PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_LISTENBRAINZ',
            @$stats{qw(listenbrainz_any total listenbrainz_track listenbrainz_artist)});
    }
    my $effective = $library && ref($library->{effective}) eq 'HASH' ? $library->{effective} : $options;
    my $library_enabled = $library ? $library->{enabled} : 1;
    for my $item (
        ['playcount', [qw(playcount_influence album_playcount_influence artist_playcount_influence)], 'PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_PLAYCOUNT'],
        ['last_played', [qw(last_played_influence album_last_played_influence artist_last_played_influence)], 'PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_LAST_PLAYED'],
        ['library_age', ['library_age_influence'], 'PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_LIBRARY_AGE'],
    ) {
        my ($field, $influences, $token) = @$item;
        next unless $stats->{$field} || ($library_enabled && grep { $effective->{$_} } @$influences);
        push @lines, string($token, $stats->{$field}, $stats->{total});
    }
    push @lines, string('PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_OTHER', @$stats{qw(other total)})
        if $stats->{other};
    if (ref($stats->{other_providers}) eq 'HASH') {
        for my $provider (sort keys %{$stats->{other_providers}}) {
            push @lines, string('PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_PROVIDER',
                $provider, $stats->{other_providers}->{$provider}, $stats->{total});
        }
    }
    push @lines, string('PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_NONE', @$stats{qw(none total)});
    return \@lines;
}

sub _guidance_summary {
    my $artifact = shift || {};
    my @diagnostics = @{ref($artifact->{guidance_addon_diagnostics}) eq 'ARRAY'
        ? $artifact->{guidance_addon_diagnostics} : []};
    return {present => 0} unless @diagnostics;

    my @parts;
    for my $diagnostic (@diagnostics) {
        next unless ref($diagnostic) eq 'HASH';
        my $provider = $diagnostic->{provider_id} || $diagnostic->{configured_id}
            || 'guidance provider';
        if (($diagnostic->{state} || '') eq 'prepared') {
            push @parts, sprintf(
                '%s: %d score batch%s, %d returned signal%s, %d accepted',
                $provider,
                0 + ($diagnostic->{score_batches} || 0),
                (0 + ($diagnostic->{score_batches} || 0)) == 1 ? '' : 'es',
                0 + ($diagnostic->{returned_signals} || 0),
                (0 + ($diagnostic->{returned_signals} || 0)) == 1 ? '' : 's',
                0 + ($diagnostic->{accepted_signals} || 0),
            );
        } elsif (($diagnostic->{state} || '') eq 'policy_conflict') {
            push @parts, sprintf('%s: %s', $provider,
                $diagnostic->{message} || 'conflicting guidance policy was not applied');
        } else {
            push @parts, sprintf(
                '%s unavailable: %s',
                $provider,
                $diagnostic->{message} || 'no diagnostics available',
            );
        }
    }
    return {
        present => @parts ? 1 : 0,
        text => join('; ', @parts),
    };
}

sub _addition_reason_label {
    my $reason = shift || '';
    return string('PLUGIN_BETTERCALLBLISS_RESULT_REASON_SPACING') if $reason eq 'spacing';
    return string('PLUGIN_BETTERCALLBLISS_RESULT_REASON_SMOOTHING') if $reason eq 'smoothing';
    return '';
}

sub _guidance_presentation {
    my $capability = shift || {};
    my %providers;
    for my $provider (@{ref($capability->{discovered_guidance_providers}) eq 'ARRAY'
            ? $capability->{discovered_guidance_providers} : []}) {
        next unless ref($provider) eq 'HASH' && $provider->{available};
        my $descriptor = $provider->{descriptor};
        next unless ref($descriptor) eq 'HASH' && ref($descriptor->{native_spi}) eq 'HASH'
            && ref($descriptor->{presentation}) eq 'HASH';
        my $id = $descriptor->{native_spi}->{provider_id};
        next unless defined($id) && !ref($id) && length($id);
        $providers{$id} = $descriptor->{presentation};
    }
    return {providers => \%providers, translate => sub { string($_[0]) }};
}

sub _result_view {
    my ($job, $capability) = @_;
    return unless $job;
    my $presentation = _guidance_presentation($capability);
    my $view = {
        id => $job->{id},
        state => $job->{state},
        stage => $job->{stage},
        status_detail => Plugins::BetterCallBliss::Jobs::status_detail($job),
        status_detail_lines => Plugins::BetterCallBliss::Jobs::status_detail_lines($job),
        playlist_title => $job->{playlist_title},
        output_mode => $job->{options}->{output_mode},
        output_name => $job->{options}->{output_name},
        output_name_generated => $job->{options}->{output_name_generated} ? 1 : 0,
        queue_player_id => $job->{options}->{queue_player_id},
        queue_player_name => _player_name($job->{options}->{queue_player_id}),
        queue_action => $job->{options}->{queue_action},
        queue_start_playback => $job->{options}->{queue_start_playback},
        ordering_policy => $job->{options}->{ordering_policy},
        preserve_order => $job->{options}->{ordering_policy} eq 'preserve_order' ? 1 : 0,
        extension_mode => $job->{options}->{extension_mode},
        artist_repeat_mode => $job->{options}->{artist_repeat_mode}
            || 'shared_artist',
        artist_repeat_mode_label =>
            ($job->{options}->{artist_repeat_mode} || 'shared_artist')
                eq 'primary_artist' ? string('PLUGIN_BETTERCALLBLISS_RESULT_ARTIST_PRIMARY')
            : ($job->{options}->{artist_repeat_mode} || 'shared_artist')
                eq 'exact_bliss_credit' ? string('PLUGIN_BETTERCALLBLISS_RESULT_ARTIST_EXACT')
            : string('PLUGIN_BETTERCALLBLISS_RESULT_ARTIST_SHARED'),
        source_track_count => 0 + ($job->{track_count} || 0),
        variation_percent => $job->{options}->{variation_percent},
        generation_seed => $job->{options}->{generation_seed},
        playcount_influence => $job->{options}->{playcount_influence},
        last_played_influence => $job->{options}->{last_played_influence},
        library_age_influence => $job->{options}->{library_age_influence},
        lastfm_track_guidance_percent =>
            $job->{options}->{lastfm_track_guidance_percent},
        lastfm_artist_guidance_percent =>
            $job->{options}->{lastfm_artist_guidance_percent},
        lastfm_artist_mode => $job->{options}->{lastfm_artist_mode},
        lastfm_artist_mode_label =>
            ($job->{options}->{lastfm_artist_mode} || '') eq 'bounded_influence'
                ? string('PLUGIN_BETTERCALLBLISS_RESULT_ARTIST_BOUNDED') : string('PLUGIN_BETTERCALLBLISS_RESULT_ARTIST_TARGET'),
        last_played_horizon_days => $job->{options}->{last_played_horizon_days},
        library_age_horizon_days => $job->{options}->{library_age_horizon_days},
        lastfm_state => $job->{lastfm_state},
        write_state => $job->{write_state},
        write_stage => $job->{write_stage},
        write_error_code => $job->{write_error_code},
        write_error => $job->{write_error},
        persistence => $job->{persistence},
        mixing_strategy => $job->{options}->{algorithm},
        blissmixer_strategy => $job->{capability}->{algorithm},
        learned_matrix_available => $job->{capability}->{matrix_available} ? 1 : 0,
        matrix_provider => $job->{capability}->{matrix_provider} || 'none',
        route_to_track => $job->{route_to_track} ? 1 : 0,
        source_mode => $job->{source_mode} || ($job->{route_to_track} ? 'route_to_track' : 'saved_playlist'),
        source_player_id => $job->{source_player_id},
        source_player_name => $job->{source_player_name},
        source_queue_scope => $job->{source_queue_scope},
        source_queue_count => $job->{source_queue_count},
        source_queue_current_index => $job->{source_queue_current_index},
        source_queue_active => $job->{source_queue_active} ? 1 : 0,
        source_overwrite_supported => ($job->{playlist_id} || 0) > 0 && !$job->{route_to_track} ? 1 : 0,
        route_player_id => $job->{route_player_id},
        route_source => $job->{route_source} || 'queue_end',
        route_queue_action => Plugins::BetterCallBliss::RouteMode::queue_action(
            $job->{route_source},
        ) || 'append',
        route_start_label => $job->{route_start_label},
        route_target_label => $job->{route_target_label},
        route_target_album_id => $job->{route_target_album_id},
        route_target_album_track_count =>
            0 + ($job->{route_target_album_track_count} || 0),
        route_rejoin_label => $job->{route_rejoin_label},
        route_source_context_count => 0 + ($job->{route_source_context_count} || 0),
        route_length_policy => $job->{options}->{route_length_policy},
        route_direct_caution => $job->{options}->{route_direct_caution},
        route_min_intermediates => 0 + ($job->{options}->{route_min_intermediates} || 0),
        route_max_intermediates => 0 + ($job->{options}->{route_max_intermediates} || 0),
        route_exact_intermediates => 0 + ($job->{options}->{route_exact_intermediates} || 0),
        gap_context_mode => $job->{options}->{gap_context_mode} || 'rolling',
        candidate_library_id => $job->{options}->{candidate_library_id} || '',
        candidate_library_name => $job->{options}->{candidate_library_name}
            || 'All tracks',
    };
    if (($view->{mixing_strategy} || '') eq 'static') {
        $view->{mixing_note} = 'Static BlissMixer weights were used for every contextual distance.';
    } elsif (!$view->{learned_matrix_available}) {
        $view->{mixing_note} = 'No BlissMixerLab learned matrix was available. Adaptive used variance for multi-track contexts and Static BlissMixer weights for one-track contexts.';
    } else {
        $view->{mixing_note} = 'Adaptive used the BlissMixerLab learned matrix according to the selected blend.';
    }

    if ($job->{state} eq 'failed') {
        $view->{error_code} = $job->{error_code};
        $view->{error} = _localized_job_error($job->{error});
    } elsif ($job->{state} eq 'completed') {
        my $artifact = $job->{artifact};
        if (ref($artifact->{genre_filter}) eq 'HASH') {
            my $genre = $artifact->{genre_filter};
            $view->{genre_filter_active} = 1;
            $view->{genre_filter_restrict} = $genre->{restrict_genres} ? 1 : 0;
            $view->{genre_filter_christmas} = $genre->{exclude_christmas} ? 1 : 0;
            $view->{genre_filter_excluded} =
                0 + ($genre->{genre_excluded_count} || 0);
            $view->{genre_filter_christmas_excluded} =
                0 + ($genre->{christmas_excluded_count} || 0);
            $view->{genre_filter_acceptable} =
                0 + ($genre->{acceptable_genre_count} || 0);
        }
        my $provenance = ref($artifact->{scoring_provenance}) eq 'HASH'
            ? $artifact->{scoring_provenance} : {};
        if (%$provenance) {
            my %context_labels = (
                'fixed-static-weight-context' =>
                    'One fixed Static feature-weight view',
                'rolling-recent-track-context' =>
                    'Adaptive weights followed the evolving route',
                'rolling-evolving-gap-context' =>
                    'Adaptive weights followed the evolving route',
                'frozen-per-source-gap-context' =>
                    'Adaptive weights were frozen separately for each original source gap',
                'frozen-destination-route-context' =>
                    'One Adaptive view was frozen for the destination route',
                'fixed-source-relevance-then-rolling-route-context' =>
                    'The source set fixed relevance; Adaptive routing followed the evolving route',
            );
            $view->{scoring_context_policy} =
                $context_labels{$provenance->{context_policy}}
                    || $provenance->{context_policy} || 'unknown';
            $view->{scoring_seed_policy} = $provenance->{seed_policy} || 'unknown';
            $view->{scoring_gap_context_mode} =
                $provenance->{gap_context_mode} || '';
            $view->{scoring_configured_blend} =
                0 + ($provenance->{configured_learned_percent} || 0);
            $view->{scoring_effective_blend} =
                0 + ($provenance->{effective_base_learned_percent} || 0);
        }
        my $selected = $artifact->{selected_strategy} || 'adaptive';
        $view->{selected_strategy} = $selected;
        if ($job->{options}->{extension_mode} ne 'none') {
            my $preview = $artifact->{selection_preview} || {};
            $view->{bridge_extension} = 1;
            if ($job->{options}->{extension_mode} eq 'automatic_improvement') {
                $view->{automatic_improvement} = 1;
                $view->{satisfy_repeat_windows} = $job->{options}->{satisfy_repeat_windows} ? 1 : 0;
                $view->{smooth_transitions} = $job->{options}->{smooth_transitions} ? 1 : 0;
                $view->{improvement_budget} = 0 + ($job->{options}->{max_added_tracks} || 0);
                $view->{spacing_additions} = 0 + ($preview->{spacing_additions} || 0);
                $view->{smoothing_additions} = 0 + ($preview->{smoothing_additions} || 0);
            }
            $view->{automatic_extension} = 1
                if $job->{options}->{extension_mode} eq 'automatic';
            $view->{exact_count_extension} = 1
                if $job->{options}->{extension_mode} eq 'exact_count'
                    || $job->{options}->{extension_mode} eq 'target_count'
                    || $job->{options}->{extension_mode} eq 'double_count';
            $view->{fixed_gap_count_extension} = 1
                if $job->{options}->{extension_mode} eq 'fixed_gap_count';
            $view->{tracks_per_gap} =
                0 + ($job->{options}->{tracks_per_gap} || 0);
            $view->{source_gap_count} =
                (0 + ($job->{track_count} || 0)) - 1;
            $view->{target_count_extension} = 1
                if $job->{options}->{extension_mode} eq 'target_count';
            $view->{double_count_extension} = 1
                if $job->{options}->{extension_mode} eq 'double_count';
            $view->{fixed_source_extension} = 1
                if $job->{options}->{extension_mode} eq 'fixed_source_extension';
            if (($job->{options}->{addition_amount_mode} || '') eq 'target_duration'
                && ref($preview->{duration_result}) eq 'HASH') {
                $view->{duration_extension} = 1;
                $view->{duration_report} = Plugins::BetterCallBliss::DurationTarget::report_values(
                    $job->{options}->{target_duration_minutes}, $preview->{duration_result},
                );
            }
            $view->{extend_playlist_extension} = 1
                if $job->{options}->{extension_mode} eq 'fixed_source_extension'
                    && ($job->{options}->{addition_purpose} || '') ne 'satisfy_constraints';
            $view->{constraint_spacing_extension} = 1
                if $job->{options}->{extension_mode} eq 'repeat_window_repair';
            $view->{base_route_objective} = sprintf(
                '%.3f', $artifact->{selected_route_objective},
            );
            $view->{added_track_count} = 0 + ($preview->{added_track_count} || 0);
            $view->{final_track_count} = 0 + ($job->{final_track_count} || 0);
            $view->{max_added_tracks} = 0 + ($preview->{max_added_tracks} || 0);
            $view->{requested_added_tracks} =
                0 + ($preview->{requested_added_tracks} || 0);
            $view->{target_track_count} =
                0 + ($preview->{target_track_count} || 0);
            $view->{relevance_reference_track_count} =
                0 + ($preview->{relevance_reference_track_count} || 0);
            if ($job->{options}->{extension_mode} eq 'fixed_source_extension') {
                my $relevance = $preview->{relevance_summary} || {};
                my $route = $preview->{route_summary} || {};
                $view->{relevance_minimum} = sprintf(
                    '%.4f', 0 + ($relevance->{minimum_distance} || 0),
                );
                $view->{relevance_mean} = sprintf(
                    '%.4f', 0 + ($relevance->{mean_distance} || 0),
                );
                $view->{relevance_maximum} = sprintf(
                    '%.4f', 0 + ($relevance->{maximum_distance} || 0),
                );
                $view->{route_transition_sum} = sprintf(
                    '%.3f', 0 + ($route->{transition_sum} || 0),
                );
                $view->{route_worst_transition} = sprintf(
                    '%.3f', 0 + ($route->{worst_transition} || 0),
                );
                $view->{route_objective} = sprintf(
                    '%.3f', 0 + ($route->{objective} || 0),
                );
                $view->{route_arc_error} = sprintf(
                    '%.3f', 0 + ($route->{arc_error} || 0),
                );
            }
            $view->{maximum_additions_found} =
                0 + (($preview->{search} || {})->{maximum_additions_found} || 0);
            $view->{structural_upper_bound} =
                0 + (($preview->{search} || {})->{structural_upper_bound} || 0);
            $view->{trigger_percent} = int(
                100 * ($artifact->{trigger_percentile} || 0) + 0.5
            );
            if ($job->{route_to_track}) {
                my $first_gap = ($artifact->{gaps} || [])->[0] || {};
                $view->{route_direct_percent} = sprintf(
                    '%.1f', 100 * ($first_gap->{direct_percentile} || 0),
                );
                $view->{route_quality_target_met} =
                    $preview->{quality_target_met} ? 1 : 0;
                $view->{route_best_effort} = $preview->{best_effort} ? 1 : 0;
                $view->{route_best_effort_reason} =
                    $preview->{best_effort_reason} || '';
                $view->{route_no_beneficial_bridge} =
                    ($preview->{best_effort_reason} || '')
                        eq 'no-beneficial-bridge-over-direct' ? 1 : 0;
                $view->{route_achieved_percent} = sprintf(
                    '%.1f',
                    100 * ($preview->{achieved_max_leg_percentile} || 0),
                );
                $view->{route_fallback_direct} =
                    $view->{route_best_effort}
                    && !$view->{added_track_count} ? 1 : 0;
                my $model_selection =
                    ($preview->{route_quality} || {})->{model_selection} || {};
                my %direct_models = map {
                    (($_->{matrix_role} || '') => $_)
                } @{$model_selection->{direct_edge_models} || []};
                if ($direct_models{'adaptive-context'}) {
                    $view->{route_adaptive_model_comparison} = 1;
                    $view->{route_adaptive_direct_percent} = sprintf(
                        '%.1f',
                        100 * ($direct_models{'adaptive-context'}
                            ->{source_relative_percentile} || 0),
                    );
                    $view->{route_adaptive_algorithm} =
                        $model_selection->{adaptive_algorithm} || 'adaptive';
                    if ($direct_models{'static-weights'}) {
                        $view->{route_has_static_model} = 1;
                        $view->{route_static_direct_percent} = sprintf(
                            '%.1f',
                            100 * ($direct_models{'static-weights'}
                                ->{source_relative_percentile} || 0),
                        );
                    }
                    if ($direct_models{'learned-matrix'}) {
                        $view->{route_has_learned_model} = 1;
                        $view->{route_learned_direct_percent} = sprintf(
                            '%.1f',
                            100 * ($direct_models{'learned-matrix'}
                                ->{source_relative_percentile} || 0),
                        );
                    }
                } elsif ($direct_models{'static-weights'}
                    && $direct_models{'learned-matrix'}) {
                    $view->{route_model_comparison} = 1;
                    $view->{route_static_direct_percent} = sprintf(
                        '%.1f',
                        100 * ($direct_models{'static-weights'}
                            ->{source_relative_percentile} || 0),
                    );
                    $view->{route_learned_direct_percent} = sprintf(
                        '%.1f',
                        100 * ($direct_models{'learned-matrix'}
                            ->{source_relative_percentile} || 0),
                    );
                    $view->{route_selected_model_label} =
                        ($model_selection->{selected_matrix_role} || '')
                            eq 'learned-matrix'
                        ? 'learned matrix'
                        : 'static BlissMixer weights';
                }
            }
            $view->{semantic_mode} = $artifact->{semantic_mode};
            $view->{guidance_summary} = _guidance_summary($artifact);
            my @additions;
            for my $addition (@{$job->{additions} || []}) {
                my $label = $job->{labels}->{$addition->{track_id}} || {};
                if ($job->{options}->{extension_mode} eq 'fixed_source_extension') {
                    push @additions, {
                        artist => $label->{artist} || 'Unknown Artist',
                        title => $label->{title} || $addition->{track_id},
                        relevance_distance => sprintf(
                            '%.4f', 0 + ($addition->{relevance_distance} || 0),
                        ),
                        semantic_tier => $addition->{semantic_tier} || 'bliss_only',
                        semantic_pool => $addition->{semantic_pool} || 'bliss_only',
                        guidance_summary => Plugins::BetterCallBliss::GuidanceReporting::summary(
                            $addition->{guidance_contributions}, $presentation,
                        ),
                    };
                    next;
                }
                my $left = $job->{labels}->{$addition->{left_track_id}} || {};
                my $right = $job->{labels}->{$addition->{right_track_id}} || {};
                push @additions, {
                    artist => $label->{artist} || 'Unknown Artist',
                    title => $label->{title} || $addition->{track_id},
                    addition_reason_label => _addition_reason_label($addition->{addition_reason}),
                    left => $left->{title} || $addition->{left_track_id},
                    right => $right->{title} || $addition->{right_track_id},
                    direct_percent => sprintf(
                        '%.1f', 100 * ($addition->{direct_percentile} || 0),
                    ),
                    semantic_pool => $addition->{semantic_pool} || 'bliss_only',
                    semantic_tier => $addition->{semantic_tier} || 'bliss_only',
                    guidance_summary => Plugins::BetterCallBliss::GuidanceReporting::summary(
                        $addition->{guidance_contributions}, $presentation,
                    ),
                };
            }
            $view->{additions} = \@additions;
            # Display rows deliberately retain only presentation fields. Count
            # optional guidance from the native additions so their structured
            # provider contributions are not lost before the result summary.
            $view->{guidance_stats} = _guidance_stats($job->{additions});
            $view->{guidance_summary_lines} = _guidance_summary_lines(
                $view->{guidance_stats}, $job->{options},
            );

            my @decisions;
            for my $decision (@{$preview->{decisions} || []}) {
                my $left = $job->{labels}->{$decision->{left_track_id}} || {};
                my $right = $job->{labels}->{$decision->{right_track_id}} || {};
                my $reason = $decision->{reason} || 'unknown';
                $reason =~ s/_/ /g;
                push @decisions, {
                    left => $left->{title} || $decision->{left_track_id},
                    right => $right->{title} || $decision->{right_track_id},
                    direct_percent => sprintf(
                        '%.1f', 100 * ($decision->{direct_percentile} || 0),
                    ),
                    reason => $reason,
                    semantic_pool => $decision->{semantic_pool} || 'bliss_only',
                };
            }
            $view->{gap_decisions} = \@decisions;
        } else {
            my $candidate = $selected eq 'adaptive-arc'
                ? $artifact->{arc} : $artifact->{primary};
            $view->{objective} = sprintf('%.3f', $candidate->{objective});
            $view->{worst_transition} = sprintf(
                '%.3f', $candidate->{worst_transition},
            );
        }
        my @order;
        my $position = 0;
        my %bridge = map { $_ => 1 } @{$job->{bridge_track_ids} || []};
        my @display_ids = @{$job->{final_track_ids} || []};
        if ($job->{route_to_track} && ($job->{route_output_skip_source_count} || 0) > 0) {
            my $start = $job->{route_output_skip_source_count} - 1;
            @display_ids = @display_ids[$start .. $#display_ids] if $start <= $#display_ids;
        }
        for my $id (@display_ids) {
            my $label = $job->{labels}->{$id} || {};
            push @order, {
                position => ++$position,
                artist => $label->{artist} || 'Unknown Artist',
                title => $label->{title} || $id,
                original_position => $job->{original_positions}->{$id} || 0,
                bridge => $bridge{$id} ? 1 : 0,
            };
        }
        $view->{order} = \@order;
    }
    return $view;
}

sub _localized_capability_problems {
    my ($problems) = @_;
    return [map {
        $_ eq 'an LMS library scan is updating the catalog; preview will resume when it finishes'
            ? string('PLUGIN_BETTERCALLBLISS_EXTRAS_SCAN_PROBLEM') : $_
    } @{ $problems || [] }];
}

sub _localized_job_error {
    my $error = shift;
    return $error unless defined $error;
    return string('PLUGIN_BETTERCALLBLISS_JOB_NOT_FOUND')
        if $error =~ /^Preview job is no longer available(?:\s+at\s.*)?\s*$/;
    return string('PLUGIN_BETTERCALLBLISS_JOB_INTERRUPTED')
        if $error eq 'Lyrion stopped before the preview finished. Adjust the settings and run the preview again.';
    return string('PLUGIN_BETTERCALLBLISS_JOB_TOO_LARGE')
        if $error eq 'This preview exceeded the configured storage limit and was removed. Increase the limit and run it again.';
    return $error;
}

sub _localized_defaults_warnings {
    my $warnings = shift;
    return [map {
        if (/^These preview settings use current plugin defaults: (.*)$/) {
            my $details = $1;
            string('PLUGIN_BETTERCALLBLISS_DEFAULTS_NEW_JOB_SETTINGS') . ' ' . $details;
        } elsif ($_ eq 'Saved preview settings are no longer valid; current plugin defaults will be used.') {
            string('PLUGIN_BETTERCALLBLISS_DEFAULTS_INVALID_JOB');
        } else {
            $_;
        }
    } @{ $warnings || [] }];
}

sub handler {
    my ($client, $params) = @_;
    $params ||= {};
    Plugins::BetterCallBliss::Jobs::note_web_activity();
    my $capability = Plugins::BetterCallBliss::BlissCompatibility::snapshot();
    $capability->{problems} = _localized_capability_problems($capability->{problems});
    my $selected_player_id = $client ? (eval { $client->id } || '') : '';
    my $defaults = Plugins::BetterCallBliss::JobOptions::defaults(
        $capability, $selected_player_id,
    );
    my $candidate_library_was_explicit =
        exists $params->{candidate_library_id} || exists $params->{job_id};
    unless ($candidate_library_was_explicit) {
        $defaults->{candidate_library_id} =
            Plugins::BetterCallBliss::CandidateLibrary::active_id($client);
    }
    my $form = _form_from_params($params, $defaults);
    my ($defaults_view, $editor_error);
    eval {
        ($form, $defaults_view) = Plugins::BetterCallBliss::ExtrasDefaults::prepare_editor(
            $plugin_prefs, $params, $form, $defaults, $capability,
        );
    };
    $editor_error = $@;
    $editor_error =~ s/\s+/ /g if $editor_error;
    _migrate_legacy_automatic_goals($form, $capability);
    if ($params->{select_extras_defaults}) {
        Plugins::BetterCallBliss::Jobs::finish_web_response();
        my $result = $editor_error ? 'error: ' . $editor_error : 'ok';
        return \$result;
    }
    if (($form->{source_mode} || '') eq 'player_queue') {
        $form->{source_player_id} ||= $form->{queue_player_id};
        if (!$form->{source_player_id} && $client) {
            $form->{source_player_id} = eval { $client->id } || '';
        }
        $form->{source_queue_scope} ||= 'full';
    }
    if (($form->{source_mode} || '') eq 'route_to_track') {
        $form->{route_player_id} ||= $form->{queue_player_id};
        if (!$form->{route_player_id} && $client) {
            $form->{route_player_id} = eval { $client->id } || '';
        }
        $form->{route_source} =
            Plugins::BetterCallBliss::RouteMode::normalize_source(
                $form->{route_source},
            ) || 'queue_end';
        $form->{queue_player_id} ||= $form->{route_player_id};
        $form->{queue_action} = Plugins::BetterCallBliss::RouteMode::queue_action(
            $form->{route_source},
        );
        $form->{output_mode} = 'player_queue';
        $form->{ordering_policy} = 'preserve_order';
        $form->{extension_mode} = 'destination_route';
    }
    my $trimmed_output_name = $form->{output_name} || '';
    $trimmed_output_name =~ s/^\s+|\s+$//g;
    $form->{output_name} = $trimmed_output_name;
    $form->{output_name_generated} = length($form->{output_name}) ? 0 : 1;

    my ($job, $error);
    $error = $editor_error if $editor_error;
    if ($params->{cancel_job}) {
        eval {
            die "Preview job is no longer available"
                unless $params->{job_id};
            $job = Plugins::BetterCallBliss::Jobs::cancel($params->{job_id});
        };
        $error = $@;
        $error =~ s/\s+/ /g if $error;
    } elsif ($params->{create_copy}) {
        eval {
            die "Preview job is no longer available"
                unless $params->{job_id};
            $job = Plugins::BetterCallBliss::Jobs::get($params->{job_id});
            die "Preview job is no longer available" unless $job;
            Plugins::BetterCallBliss::Jobs::create_copy($params->{job_id}, $params);
        };
        $error = $@;
        $error =~ s/\s+/ /g if $error;
        $error = undef if $job && ($job->{write_state} || '') eq 'failed';
    } elsif ($params->{overwrite_source}) {
        eval {
            die "Preview job is no longer available"
                unless $params->{job_id};
            $job = Plugins::BetterCallBliss::Jobs::get($params->{job_id});
            die "Preview job is no longer available" unless $job;
            Plugins::BetterCallBliss::Jobs::overwrite_source(
                $params->{job_id}, $params->{confirm_overwrite} ? 1 : 0,
                $params,
            );
        };
        $error = $@;
        $error =~ s/\s+/ /g if $error;
        $error = undef if $job && ($job->{write_state} || '') eq 'failed';
    } elsif ($params->{send_to_queue}) {
        eval {
            die "Preview job is no longer available"
                unless $params->{job_id};
            $job = Plugins::BetterCallBliss::Jobs::get($params->{job_id});
            die "Preview job is no longer available" unless $job;
            Plugins::BetterCallBliss::Jobs::send_to_queue($params->{job_id}, $params);
        };
        $error = $@;
        $error =~ s/\s+/ /g if $error;
        $error = undef if $job && ($job->{write_state} || '') eq 'failed';
    } elsif ($params->{save_extras_defaults} || $params->{load_extras_defaults}) {
        # These editor actions must never launch a preview, including when a
        # previous AJAX submission left a run_preview field in the form.
    } elsif ($params->{quick_route} || $params->{run_route_to_track_preview}
        || ($params->{run_preview} && ($form->{source_mode} || '') eq 'route_to_track')) {
        eval {
            $job = Plugins::BetterCallBliss::Jobs::start_route_to_track_preview(
                $form->{route_player_id} || $form->{queue_player_id},
                $form->{route_target_track_id},
                $form,
            );
        };
        $error = $@;
        $error =~ s/\s+/ /g if $error;
        $log->warn("Could not start route-to-track preview: $error") if $error;
    } elsif ($params->{run_preview}) {
        eval {
            if (($form->{source_mode} || '') eq 'player_queue') {
                $job = Plugins::BetterCallBliss::Jobs::start_queue_preview(
                    $form->{source_player_id}, $form->{source_queue_scope}, $form,
                );
            } else {
                die "Choose a saved playlist"
                    unless defined $form->{playlist_id} && "$form->{playlist_id}" =~ /^\d+$/;
                $job = Plugins::BetterCallBliss::Jobs::start_reorder_preview(
                    int($form->{playlist_id}), $form,
                );
            }
        };
        $error = $@;
        $error =~ s/\s+/ /g if $error;
        $log->warn("Could not start web preview: $error") if $error;
    } elsif ($params->{job_id}) {
        $job = Plugins::BetterCallBliss::Jobs::get($params->{job_id});
        $error = 'Preview job is no longer available' unless $job;
    }

    $error = _localized_job_error($error) if $error;
    if ($params->{ajax_preview}
        && ($params->{run_preview} || $params->{run_route_to_track_preview})) {
        Plugins::BetterCallBliss::Jobs::finish_web_response();
        my $ajax_content = $error
            ? '<div class="bea-error">' . _escape_html($error) . '</div>'
            : '<div class="bea-preview-accepted"></div>';
        return \$ajax_content;
    }

    my $playlists = _playlists();
    my $players = _players();
    $form = _form_from_job($job, $defaults) if $job;
    _migrate_legacy_automatic_goals($form, $capability);

    my ($running_jobs, $recent_jobs) = _job_lists();
    $params->{bettercallbliss_running_jobs} = $running_jobs;
    $params->{bettercallbliss_recent_jobs} = $recent_jobs;
    my $live_job;
    if ($job && ($job->{state} || '') eq 'running') {
        ($live_job) = grep {
            ($_->{id} || '') eq ($job->{id} || '')
        } @$running_jobs;
    }
    $live_job ||= $running_jobs->[0] if @$running_jobs;
    $params->{bettercallbliss_live_job} = $live_job;

    $params->{bettercallbliss_playlists} = $playlists;
    $params->{bettercallbliss_players} = $players;
    $params->{bettercallbliss_candidate_libraries} =
        Plugins::BetterCallBliss::CandidateLibrary::choices($client);
    $params->{bettercallbliss_material_library_autoselect} =
        $candidate_library_was_explicit ? 0 : 1;
    $params->{bettercallbliss_form} = $form;
    if (ref($defaults_view) eq 'HASH' && ref($defaults_view->{warnings}) eq 'ARRAY') {
        $defaults_view->{warnings} = _localized_defaults_warnings($defaults_view->{warnings});
    }
    $params->{bettercallbliss_extras_defaults} = $defaults_view || {};
    $params->{bettercallbliss_guidance_provider_sections} =
        _guidance_provider_sections($capability, $form);
    $params->{bettercallbliss_quick_route} = $job
        ? ($job->{quick_route} ? 1 : 0) : ($form->{quick_route} ? 1 : 0);
    if (($form->{source_mode} || '') eq 'route_to_track') {
        my $player = uri_escape_utf8($form->{route_player_id} || '');
        my $target = uri_escape_utf8($form->{route_target_track_id} || '');
        my $target_album = uri_escape_utf8($form->{route_target_album_id} || '');
        my $route_source = uri_escape_utf8($form->{route_source} || 'queue_end');
        my $candidate_library = uri_escape_utf8(
            $form->{candidate_library_id} || '',
        );
        my $base_route_url = $page
            . '?player=' . $player
            . '&source_mode=route_to_track&route_player_id=' . $player
            . '&queue_player_id=' . $player
            . '&route_source=' . $route_source
            . '&candidate_library_id=' . $candidate_library
            . (length($target_album)
                ? '&route_target_album_id=' . $target_album
                : '&route_target_track_id=' . $target);
        $params->{bettercallbliss_advanced_route_url} = $base_route_url;
        $params->{bettercallbliss_recalculate_route_url}
            = $base_route_url . '&quick_route=1';
    }
    $params->{bettercallbliss_route_context} = _route_context($form);
    $params->{bettercallbliss_defaults} = $defaults;
    $params->{bettercallbliss_capability} = $capability;
    my $inventory_status = Plugins::BetterCallBliss::CandidateInventory::status();
    $params->{bettercallbliss_candidate_inventory} = {
        %$inventory_status,
        audit_is_pending => ($inventory_status->{audit_state} || '') eq 'pending' ? 1 : 0,
        audit_is_failed => ($inventory_status->{audit_state} || '') eq 'failed' ? 1 : 0,
        audit_last_completed_text => $inventory_status->{audit_last_completed_at}
            ? strftime('%Y-%m-%d %H:%M:%S', localtime($inventory_status->{audit_last_completed_at})) : '',
    };
    $params->{bettercallbliss_job} = _result_view($job, $capability) if $job;
    $params->{bettercallbliss_error} = $error if $error;
    my $content = Slim::Web::HTTP::filltemplatefile($page, $params);
    Plugins::BetterCallBliss::Jobs::finish_web_response();
    return $content;
}

1;
