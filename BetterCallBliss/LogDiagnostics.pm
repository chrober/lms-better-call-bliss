package Plugins::BetterCallBliss::LogDiagnostics;

use strict;
use Scalar::Util qw(looks_like_number);
use Plugins::BetterCallBliss::GuidanceReporting;
use Plugins::BetterCallBliss::RouteMode;

use constant INFO_TRACK_LIMIT => 100;

sub _label {
    my ($job, $track_id) = @_;
    my $label = ref($job->{labels}) eq 'HASH'
        ? $job->{labels}->{$track_id} || {} : {};
    return ($label->{artist} || 'Unknown Artist') . ' - '
        . ($label->{title} || $track_id || 'Unknown Track');
}

sub _action_name {
    my $job = shift;
    return Plugins::BetterCallBliss::RouteMode::action_name(
        $job->{route_source},
    ) if $job->{route_to_track};
    my $mode = ($job->{options} || {})->{extension_mode} || 'none';
    my $purpose = ($job->{options} || {})->{addition_purpose} || '';
    return 'Reorder playlist' if $mode eq 'none';
    return 'Improve playlist automatically' if $mode eq 'automatic_improvement';
    return 'Improve difficult transitions' if $mode eq 'automatic';
    return 'Add spacing tracks as needed' if $purpose eq 'satisfy_constraints';
    return 'Fill every gap with N bridge tracks'
        if $mode eq 'fixed_gap_count';
    return 'Extend playlist';
}

sub _artifact {
    my $job = shift;
    return ref($job->{artifact}) eq 'HASH' ? $job->{artifact} : {};
}

sub _scoring_provenance {
    my $job = shift;
    my $artifact = _artifact($job);
    return ref($artifact->{scoring_provenance}) eq 'HASH'
        ? $artifact->{scoring_provenance} : {};
}

sub _source_description {
    my $job = shift;
    if ($job->{route_to_track}) {
        my $description = sprintf(
            'player queue %s; route source %s; %d context tracks; %s -> %s',
            $job->{route_player_id} || 'unknown',
            ($job->{route_source} || 'queue_end') eq 'queue_end'
                ? 'queue end'
                : ($job->{route_source} || '') eq 'round_trip'
                    ? 'now playing with queue rejoin'
                    : 'now playing',
            0 + ($job->{route_source_context_count} || $job->{track_count} || 0),
            $job->{route_start_label} || _label($job, $job->{route_start_track_id}),
            $job->{route_target_label} || _label($job, $job->{route_target_track_id}),
        );
        $description .= ' -> '
            . ($job->{route_rejoin_label}
                || _label($job, $job->{route_rejoin_track_id}))
            if ($job->{route_source} || '') eq 'round_trip';
        return $description;
    }
    if (($job->{source_mode} || '') eq 'player_queue') {
        return sprintf(
            'player queue %s (%s snapshot, %d tracks)',
            $job->{source_player_name} || $job->{source_player_id} || 'unknown',
            $job->{source_queue_scope} || 'full',
            0 + ($job->{track_count} || 0),
        );
    }
    return sprintf(
        'saved playlist "%s" (%d tracks)',
        $job->{playlist_title} || $job->{playlist_id} || 'unknown',
        0 + ($job->{track_count} || 0),
    );
}

sub _track_lines {
    my ($job, $heading, $ids, $limit, $detailed) = @_;
    $ids = [] unless ref($ids) eq 'ARRAY';
    $limit = scalar @$ids unless defined $limit;
    my @lines = (sprintf('%s (%d):', $heading, scalar @$ids));
    my $last = @$ids
        ? ($#$ids < $limit - 1 ? $#$ids : $limit - 1) : -1;
    for (my $index = 0; $index <= $last; $index++) {
        my $id = $ids->[$index];
        my $line = sprintf('  %d. %s', $index + 1, _label($job, $id));
        if ($detailed) {
            my $url = ref($job->{track_urls}) eq 'HASH'
                ? $job->{track_urls}->{$id} : undef;
            $line .= " [id=$id" . (defined $url ? "; url=$url" : '') . ']';
        }
        push @lines, $line;
    }
    push @lines, sprintf('  ... %d additional tracks omitted', @$ids - $limit)
        if @$ids > $limit;
    return @lines;
}

sub _display_route_ids {
    my $job = shift;
    my @ids = @{ref($job->{final_track_ids}) eq 'ARRAY'
        ? $job->{final_track_ids} : []};
    if ($job->{route_to_track} && ($job->{route_output_skip_source_count} || 0) > 0) {
        my $start = $job->{route_output_skip_source_count} - 1;
        @ids = @ids[$start .. $#ids] if $start <= $#ids;
    }
    return \@ids;
}

sub _guidance_counts {
    my $job = shift;
    my ($track, $artist, $playcount, $last_played, $library_age, $neutral) = (0, 0, 0, 0, 0, 0);
    my ($lb_track, $lb_artist) = (0, 0);
    my %other_providers;
    for my $addition (@{ref($job->{additions}) eq 'ARRAY' ? $job->{additions} : []}) {
        my ($has_track, $has_artist, $has_playcount, $has_last_played, $has_library_age) = (0, 0, 0, 0, 0);
        my ($has_lb_track, $has_lb_artist) = (0, 0);
        my $has_any = 0;
        my %other_for_addition;
        for my $contribution (@{ref($addition->{guidance_contributions}) eq 'ARRAY'
            ? $addition->{guidance_contributions} : []}) {
            next unless ref($contribution) eq 'HASH';
            my $provider = $contribution->{provider_id} || '';
            my $channel = $contribution->{channel} || '';
            $has_any = 1 if length($provider) && length($channel)
                && !(defined($contribution->{contribution})
                    && looks_like_number($contribution->{contribution})
                    && $contribution->{contribution} == 0);
            if (length($provider) && length($channel)
                && !(defined($contribution->{contribution})
                    && looks_like_number($contribution->{contribution})
                    && $contribution->{contribution} == 0)
                && !(($provider eq 'lastfm-guidance' && $channel =~ /^lastfm_(?:track|artist)$/)
                    || ($provider eq 'listenbrainz-guidance' && $channel =~ /^listenbrainz_(?:track|artist)$/)
                    || ($provider eq 'library-signals-guidance'
                        && $channel =~ /^(?:(?:album|artist)_)?(?:playcount|last_played)$|^library_age$/))) {
                $other_for_addition{$provider} = 1;
            }
            $has_track = 1 if $provider eq 'lastfm-guidance' && $channel eq 'lastfm_track';
            $has_artist = 1 if $provider eq 'lastfm-guidance' && $channel eq 'lastfm_artist';
            $has_lb_track = 1 if $provider eq 'listenbrainz-guidance' && $channel eq 'listenbrainz_track';
            $has_lb_artist = 1 if $provider eq 'listenbrainz-guidance' && $channel eq 'listenbrainz_artist';
            $has_playcount = 1 if $provider eq 'library-signals-guidance' && $channel =~ /^(?:(?:album|artist)_)?playcount$/;
            $has_last_played = 1 if $provider eq 'library-signals-guidance' && $channel =~ /^(?:(?:album|artist)_)?last_played$/;
            $has_library_age = 1 if $provider eq 'library-signals-guidance' && $channel eq 'library_age';
        }
        $track++ if $has_track;
        $artist++ if $has_artist;
        $playcount++ if $has_playcount;
        $last_played++ if $has_last_played;
        $library_age++ if $has_library_age;
        $lb_track++ if $has_lb_track;
        $lb_artist++ if $has_lb_artist;
        $neutral++ unless $has_any || $has_track || $has_artist || $has_playcount || $has_last_played || $has_library_age || $has_lb_track || $has_lb_artist;
        $other_providers{$_}++ for keys %other_for_addition;
    }
    return ($track, $artist, $playcount, $last_played, $library_age, $neutral, $lb_track, $lb_artist, \%other_providers);
}

sub _guidance_label {
    my $addition = shift;
    return Plugins::BetterCallBliss::GuidanceReporting::summary(
        $addition->{guidance_contributions},
    );
}

sub start_info_lines {
    my $job = shift || {};
    my $options = ref($job->{options}) eq 'HASH' ? $job->{options} : {};
    my $capability = ref($job->{capability}) eq 'HASH' ? $job->{capability} : {};
    my @lines = (
        'User action: ' . _action_name($job),
        'Source: ' . _source_description($job),
        sprintf(
            'Mixing strategy: %s; adaptive context %d; BlissMixerLab learned blend %d%%; learned matrix %s.',
            $options->{algorithm} || 'unknown',
            0 + ($options->{seed_limit} || 0),
            0 + ($options->{learned_percent} || 0),
            $capability->{matrix_available} ? 'available' : 'not available',
        ),
        sprintf(
            'Repeat windows: artist %d, album %d, track %d; route restarts %d; variation %d%%.',
            0 + ($options->{artist_window} || 0),
            0 + ($options->{album_window} || 0),
            0 + ($options->{track_window} || 0),
            0 + ($options->{restart_count} || 0),
            0 + ($options->{variation_percent} || 0),
        ),
    );
    my $mode = $options->{extension_mode} || 'none';
    my $ordering = $mode eq 'repeat_window_repair'
        ? (($options->{ordering_policy} || '') eq 'preserve_order'
            ? 'preserve and freeze source order, then repair its gaps'
            : 'optimize and freeze the source-only order, then repair its gaps')
        : ($options->{ordering_policy} || '') eq 'preserve_order'
            ? 'preserve source order and fill gaps'
            : 'optimize source and added tracks together';
    my $addition = $mode eq 'none' ? 'none'
        : $mode eq 'automatic' ? 'improve difficult transitions'
        : ($options->{addition_purpose} || '') eq 'satisfy_constraints'
            ? 'add spacing tracks as needed'
        : $mode eq 'destination_route' ? sprintf(
            'destination route (%s, %d-%d intermediate tracks, %s effort, target %d%%%s)',
            $options->{route_length_policy} || 'automatic',
            0 + ($options->{route_min_intermediates} || 0),
            0 + ($options->{route_max_intermediates} || 0),
            $options->{route_search_effort} || 'unknown',
            0 + ($options->{trigger_percent} || 0),
            ($options->{route_length_policy} || 'automatic') eq 'automatic'
                ? ', ' . ($options->{route_direct_caution} || 'normal') . ' direct-transition caution' : '',
        ) : $mode;
    push @lines, "Job mode: $ordering; additional tracks: $addition.";
    push @lines, sprintf(
        'Fixed-gap target: exactly %d bridge tracks in each of %d source gaps; %d additions in total.',
        0 + ($options->{tracks_per_gap} || 0),
        (0 + ($job->{track_count} || 0)) - 1,
        (0 + ($options->{tracks_per_gap} || 0))
            * ((0 + ($job->{track_count} || 0)) - 1),
    ) if $mode eq 'fixed_gap_count';
    push @lines, sprintf(
        'Spacing target: start at %d total tracks and grow only if needed, up to %d additions.',
        0 + ($options->{target_track_count} || 0),
        0 + ($options->{max_added_tracks} || 0),
    ) if ($options->{addition_purpose} || '') eq 'satisfy_constraints';
    if ($mode eq 'none') {
        push @lines, 'Local library guidance: not applied because this job adds no tracks.';
    } else {
        my $library_policy = ref($options->{guidance_provider_policies}) eq 'HASH'
            ? $options->{guidance_provider_policies}->{'library-signals'} : {};
        my $provider_state = ref($library_policy) eq 'HASH'
            && $library_policy->{enabled} && $library_policy->{valid}
                ? 'enabled' : 'disabled or unavailable';
        push @lines, sprintf(
            'Local library guidance for generated tracks: play count %+d, last played %+d (horizon %dd), library age %+d (horizon %dd); frozen as of %d; provider %s.',
            0 + ($options->{playcount_influence} || 0),
            0 + ($options->{last_played_influence} || 0),
            0 + ($options->{last_played_horizon_days} || 0),
            0 + ($options->{library_age_influence} || 0),
            0 + ($options->{library_age_horizon_days} || 0),
            0 + ($options->{guidance_as_of_unix_seconds} || 0),
            $provider_state,
        );
    }
    if ($capability->{filter_genres} || $capability->{filter_xmas}) {
        push @lines, sprintf(
            'BlissMixer genre policy: genre restriction %s with %d configured groups; match all source genres %s; per-track genre groups %s; Christmas exclusion %s.',
            $capability->{filter_genres} ? 'enabled' : 'disabled',
            scalar @{ref($capability->{genre_groups}) eq 'ARRAY'
                ? $capability->{genre_groups} : []},
            $capability->{match_all_genres} ? 'enabled' : 'disabled',
            $capability->{use_track_genre} ? 'enabled' : 'disabled',
            !$capability->{filter_xmas} ? 'disabled'
                : $capability->{exclude_christmas} ? 'active'
                : 'configured but inactive during December',
        );
    }
    push @lines, sprintf(
        'Adaptive gap context: %s.',
        ($options->{gap_context_mode} || 'rolling') eq 'frozen'
            ? 'freeze weights once per original source gap'
            : 'follow the evolving route and recalculate weights after additions',
    ) if ($mode eq 'automatic' || $mode eq 'fixed_gap_count')
        && ($options->{algorithm} || '') eq 'adaptive';
    if (ref($job->{candidate_inventory}) eq 'HASH') {
        push @lines, sprintf(
            'Candidate library: %s; %d local LMS-matched Bliss candidates; %d Bliss rows outside the selected virtual library; %d non-LMS rows excluded; cache %s.',
            $job->{candidate_inventory}->{candidate_library_name} || 'All tracks',
            0 + ($job->{candidate_inventory}->{allowed_row_count} || 0),
            0 + ($job->{candidate_inventory}
                ->{virtual_library_excluded_bliss_row_count} || 0),
            0 + ($job->{candidate_inventory}->{unmatched_row_count} || 0),
            $job->{candidate_inventory}->{cache_state} || 'unknown',
        );
    }
    if ($options->{lastfm_enabled}) {
        push @lines, sprintf(
            'Last.fm guidance: enabled; similar-track bounded influence %d%%, similar-artist %s %d%%; failures fall back to Bliss.',
            0 + ($options->{lastfm_track_guidance_percent} || 0),
            ($options->{lastfm_artist_mode} || 'target_share') eq 'bounded_influence'
                ? 'bounded influence' : 'target share',
            0 + ($options->{lastfm_artist_guidance_percent} || 0),
        );
    } else {
        push @lines, 'Last.fm guidance: disabled.';
    }
    push @lines, sprintf(
        'Last.fm similar-artist %s policy is unavailable from the installed provider; that channel is neutral.',
        $options->{lastfm_artist_policy_unavailable},
    ) if $options->{lastfm_artist_policy_unavailable};
    push @lines, _track_lines(
        $job, 'Immutable listening history', $job->{history_track_ids},
        INFO_TRACK_LIMIT, 0,
    ) if $job->{route_to_track} && @{$job->{history_track_ids} || []};
    push @lines, _track_lines(
        $job, $job->{route_to_track} ? 'Route members' : 'Source tracks',
        $job->{source_track_ids}, INFO_TRACK_LIMIT, 0,
    );
    return \@lines;
}

sub _provider_lines {
    my $job = shift;
    my $artifact = _artifact($job);
    my @providers = @{ref($artifact->{provider_states}) eq 'ARRAY'
        ? $artifact->{provider_states} : []};
    return ('Last.fm evidence: ' . ($job->{lastfm_state} || 'unknown') . '.')
        unless @providers;
    return map {
        sprintf(
            'Semantic provider: %s; state %s; %d requests, %d failures%s.',
            $_->{provider} || 'unknown',
            $_->{state} || 'unknown',
            0 + ($_->{request_count} || 0),
            0 + ($_->{failure_count} || 0),
            ref($_->{error_codes}) eq 'ARRAY' && @{$_->{error_codes}}
                ? '; errors ' . join(',', @{$_->{error_codes}}) : '',
        )
    } @providers;
}

sub _destination_quality_lines {
    my $job = shift;
    return () unless $job->{route_to_track};
    my $preview = ((ref($job->{artifact}) eq 'HASH' ? $job->{artifact} : {})
        ->{selection_preview} || {});
    my $quality = ref($preview->{route_quality}) eq 'HASH'
        ? $preview->{route_quality} : {};
    return () unless %$quality;
    my $selection = ref($quality->{model_selection}) eq 'HASH'
        ? $quality->{model_selection} : {};
    my @lines;
    my @direct = @{ref($selection->{direct_edge_models}) eq 'ARRAY'
        ? $selection->{direct_edge_models} : []};
    if (defined $selection->{adaptive_algorithm}) {
        my $seed_count = ref($selection->{adaptive_seed_track_ids}) eq 'ARRAY'
            ? scalar @{$selection->{adaptive_seed_track_ids}} : 0;
        my $fallback = $selection->{fallback_reason}
            ? "; fallback $selection->{fallback_reason}" : '';
        my $variance_failure = $selection->{adaptive_variance_failure}
            ? "; variance calculation failed: $selection->{adaptive_variance_failure}"
            : '';
        push @lines, sprintf(
            'Adaptive destination matrix: %s from %d/%d recent analyzed seed tracks; configured learned share %d%%%s%s.',
            $selection->{adaptive_algorithm},
            $seed_count,
            0 + ($selection->{adaptive_seed_limit} || 0),
            0 + ($selection->{configured_learned_percent} || 0),
            $fallback,
            $variance_failure,
        );
    }
    if (@direct) {
        push @lines, 'Direct transition acoustic comparison: ' . join(', ', map {
            sprintf('%s %.1f%%', $_->{matrix_role} || 'unknown',
                100 * ($_->{source_relative_percentile} || 0))
        } @direct)
            . sprintf(
                '; disagreement %.1f%%; caution %s; disagreement-triggered search %s; governing model %s.',
                100 * ($selection->{model_disagreement_percentile} || 0),
                $selection->{direct_transition_caution} || 'normal',
                $selection->{disagreement_triggered_search} ? 'yes' : 'no',
                $quality->{matrix_role} || 'unknown',
            );
    }
    push @lines, sprintf(
        'Selected route acoustic quality: governing %s worst adjacent percentile %.1f%%%s.',
        $quality->{matrix_role} || 'unknown',
        100 * ($quality->{adjacent_worst_percentile} || 0),
        defined $preview->{quality_target_met}
            ? ($preview->{quality_target_met} ? '; target met' : '; target missed, best effort')
            : '',
    );
    for my $secondary (@{ref($quality->{secondary_models}) eq 'ARRAY'
        ? $quality->{secondary_models} : []}) {
        my $cautious = ($selection->{direct_transition_caution} || 'normal')
            eq 'cautious';
        push @lines, sprintf(
            '%s secondary-model measurement: %s worst adjacent percentile %.1f%%%s.',
            $cautious ? 'Consensus' : 'Advisory',
            $secondary->{matrix_role} || 'unknown',
            100 * ($secondary->{adjacent_worst_percentile} || 0),
            $cautious ? '; included in cautious route acceptance and ranking'
                : '; it did not affect selection',
        );
    }
    if (($selection->{direct_transition_caution} || 'normal') eq 'cautious'
        && defined $preview->{achieved_max_leg_percentile}) {
        push @lines, sprintf(
            'Cautious consensus result: worst available-model adjacent percentile %.1f%%; %s.',
            100 * ($preview->{achieved_max_leg_percentile} || 0),
            $preview->{quality_target_met} ? 'target met' : 'target missed',
        );
    }
    if (($preview->{best_effort_reason} || '')
        eq 'no-beneficial-bridge-over-direct') {
        push @lines,
            'No beneficial bridge was found: every searched repeat-safe bridge path improved the cautious direct result by less than one percentile point, or made it worse; the direct destination was retained.';
    }
    return @lines;
}

sub result_info_lines {
    my $job = shift || {};
    my @lines = (sprintf(
        'Result: %d source tracks -> %d final tracks; %d additions.',
        0 + ($job->{track_count} || 0),
        0 + ($job->{final_track_count} || 0),
        0 + ($job->{added_track_count} || 0),
    ));
    my $artifact = _artifact($job);
    if (ref($artifact->{genre_filter}) eq 'HASH') {
        my $genre = $artifact->{genre_filter};
        push @lines, sprintf(
            'Genre filtering: %d candidates excluded by BlissMixer genre groups; %d Christmas candidates excluded; %d acceptable genres derived from %d source reference tracks.',
            0 + ($genre->{genre_excluded_count} || 0),
            0 + ($genre->{christmas_excluded_count} || 0),
            0 + ($genre->{acceptable_genre_count} || 0),
            0 + ($genre->{reference_track_count} || 0),
        );
    }
    push @lines, sprintf(
        'Optimizer result: strategy %s; %d usable library tracks; %d eligible candidates; %d reference observations; semantic mode %s.',
        $artifact->{selected_strategy} || 'unknown',
        0 + ($artifact->{usable_library_track_count} || 0),
        0 + ($artifact->{eligible_candidate_count} || 0),
        0 + ($artifact->{frozen_reference_count} || 0),
        $artifact->{semantic_mode} || 'not applicable',
    );
    push @lines, _guidance_addon_lines($artifact);
    push @lines, _guidance_candidate_pool_lines($artifact);
    my $provenance = _scoring_provenance($job);
    if (%$provenance) {
        push @lines, sprintf(
            'Scoring provenance: context %s; seeds %s; configured %s with BlissMixerLab learned share %d%%; effective base share %d%%; learned matrix %s.',
            $provenance->{context_policy} || 'unknown',
            $provenance->{seed_policy} || 'unknown',
            $provenance->{configured_algorithm} || 'unknown',
            0 + ($provenance->{configured_learned_percent} || 0),
            0 + ($provenance->{effective_base_learned_percent} || 0),
            $provenance->{learned_matrix_available} ? 'available' : 'not available',
        );
    }
    if (ref($job->{native_performance}) eq 'HASH') {
        push @lines, sprintf(
            'Native optimizer performance: %d ms total; database cache %s.',
            0 + ($job->{native_performance}->{total_ms} || 0),
            $job->{native_performance}->{database_cache} || 'unknown',
        );
    }
    my $search = (($artifact->{selection_preview} || {})->{search} || {});
    push @lines, sprintf(
        'Selection search: %d states evaluated, %d retained; maximum additions found %d of structural upper bound %d.',
        0 + ($search->{evaluated_states} || 0),
        0 + ($search->{retained_states} || 0),
        0 + ($search->{maximum_additions_found} || 0),
        0 + ($search->{structural_upper_bound} || 0),
    ) if %$search;
    my $preview = $artifact->{selection_preview} || {};
    push @lines, sprintf(
        'Repeat-window repair: minimum feasible total %d additions within budget %d; source order, internal-gap placement, uniqueness, and repeat-window proofs passed.',
        0 + ($preview->{added_track_count} || 0),
        0 + ($preview->{max_added_tracks} || 0),
    ) if ($preview->{mode} || '') eq 'repeat_window_repair';
    push @lines, _provider_lines($job)
        if ($job->{options} || {})->{lastfm_enabled}
            || ($job->{options} || {})->{playcount_influence}
            || ($job->{options} || {})->{last_played_influence}
            || ($job->{options} || {})->{library_age_influence};
    my ($track, $artist, $playcount, $last_played, $library_age, $neutral, $lb_track, $lb_artist, $other_providers) = _guidance_counts($job);
    if ($job->{added_track_count}) {
        push @lines, ($job->{options} || {})->{lastfm_enabled}
            ? sprintf(
                'Optional guidance: %d added tracks received Last.fm similar-track guidance, %d similar-artist guidance, %d play-count guidance, %d last-played guidance, %d library-age guidance; %d received no optional adjustment.',
                $track, $artist, $playcount, $last_played, $library_age, $neutral,
            )
            : sprintf('Optional guidance: %d additions received no enabled guidance adjustment.',
                $neutral);
        push @lines, sprintf('ListenBrainz guidance: %d similar-track, %d similar-artist additions.',
            $lb_track, $lb_artist) if $lb_track || $lb_artist;
        push @lines, sprintf('Guidance provider %s: %d addition%s adjusted.',
            $_, $other_providers->{$_}, $other_providers->{$_} == 1 ? '' : 's')
            for sort keys %$other_providers;
    }
    push @lines, _destination_quality_lines($job);
    my $addition_index = 0;
    for my $addition (@{ref($job->{additions}) eq 'ARRAY' ? $job->{additions} : []}) {
        $addition_index++;
        my $detail = _guidance_label($addition);
        $detail .= sprintf('; relevance distance %.4f', $addition->{relevance_distance})
            if defined $addition->{relevance_distance};
        push @lines, sprintf(
            'Addition %d: %s [%s].',
            $addition_index, _label($job, $addition->{track_id}), $detail,
        );
    }
    push @lines, _track_lines(
        $job, 'Selected route', _display_route_ids($job), INFO_TRACK_LIMIT, 0,
    );
    return \@lines;
}

sub _guidance_addon_lines {
    my $artifact = shift || {};
    my @lines;
    for my $diagnostic (@{ref($artifact->{guidance_addon_diagnostics}) eq 'ARRAY'
        ? $artifact->{guidance_addon_diagnostics} : []}) {
        next unless ref($diagnostic) eq 'HASH';
        my $provider = $diagnostic->{provider_id} || $diagnostic->{configured_id}
            || 'guidance provider';
        if (($diagnostic->{state} || '') eq 'prepared') {
            push @lines, sprintf(
                'Guidance provider %s: %d score batches, %d returned signals, %d accepted signals.',
                $provider,
                0 + ($diagnostic->{score_batches} || 0),
                0 + ($diagnostic->{returned_signals} || 0),
                0 + ($diagnostic->{accepted_signals} || 0),
            );
        } elsif (($diagnostic->{state} || '') eq 'policy_conflict') {
            push @lines, sprintf('Guidance provider %s: %s.', $provider,
                $diagnostic->{message} || 'conflicting guidance policy was not applied');
        } else {
            push @lines, sprintf(
                'Guidance provider %s unavailable: %s.',
                $provider,
                $diagnostic->{message} || 'no diagnostics available',
            );
        }
    }
    return @lines;
}

sub _guidance_candidate_pool_lines {
    my $artifact = shift || {};
    my $preview = ref($artifact->{selection_preview}) eq 'HASH'
        ? $artifact->{selection_preview} : {};
    my $pool = ref($preview->{guidance_candidate_pool}) eq 'HASH'
        ? $preview->{guidance_candidate_pool} : {};
    return () unless %$pool;

    my $expansion = $pool->{expanded_for_target_support}
        ? 'expanded for target support' : 'baseline sufficient';
    my @lines = (sprintf(
        'Guidance candidate pool: %d Bliss-ranked; baseline %d; providers scored %d; selection pool %d (%s).',
        0 + ($pool->{bliss_ranked_candidate_count} || 0),
        0 + ($pool->{baseline_candidate_pool_count} || 0),
        0 + ($pool->{provider_scored_candidate_count} || 0),
        0 + ($pool->{selected_candidate_pool_count} || 0),
        $expansion,
    ));
    for my $channel (@{ref($pool->{target_channels}) eq 'ARRAY'
        ? $pool->{target_channels} : []}) {
        next unless ref($channel) eq 'HASH';
        push @lines, sprintf(
            '%s/%s target %d%%: %d supported, multiplier %.3f.',
            $channel->{provider_id} || 'guidance provider',
            $channel->{channel} || 'unknown channel',
            0 + ($channel->{target_percent} || 0),
            0 + ($channel->{supported_candidate_count} || 0),
            0 + ($channel->{multiplier} || 0),
        );
    }
    return @lines;
}

sub _quality_by_role {
    my $quality = shift;
    my %models;
    $models{$quality->{matrix_role} || 'governing'} = {
        matrix_role => $quality->{matrix_role} || 'governing',
        adjacent_legs => $quality->{adjacent_legs} || [],
    };
    for my $secondary (@{ref($quality->{secondary_models}) eq 'ARRAY'
        ? $quality->{secondary_models} : []}) {
        $models{$secondary->{matrix_role} || 'secondary'} = $secondary;
    }
    return \%models;
}

sub result_debug_lines {
    my $job = shift || {};
    my @lines = (sprintf(
        'Artifacts: request=%s result=%s semantic=%s progress=%s database_identity=%s.',
        $job->{request_path} || 'unknown',
        $job->{result_path} || 'unknown',
        $job->{semantic_path} || 'unknown',
        $job->{progress_path} || 'not-supported',
        $job->{database_identity} || 'unknown',
    ));
    push @lines, _track_lines($job, 'Immutable listening-history details',
        $job->{history_track_ids}, undef, 1)
        if $job->{route_to_track} && @{$job->{history_track_ids} || []};
    push @lines, _track_lines($job, 'Source track details',
        $job->{source_track_ids}, undef, 1);
    push @lines, _track_lines($job, 'Selected route details',
        _display_route_ids($job), undef, 1);

    my $artifact = _artifact($job);
    my $provenance = _scoring_provenance($job);
    push @lines, sprintf(
        'Scoring provenance details: context=%s gap_context=%s base_matrix=%s fallback=%s.',
        $provenance->{context_policy} || 'unknown',
        $provenance->{gap_context_mode} || 'not-applicable',
        $provenance->{base_matrix_sha256} || 'unknown',
        $provenance->{fallback_policy} || 'unknown',
    ) if %$provenance;
    for my $gap (@{ref($artifact->{gaps}) eq 'ARRAY' ? $artifact->{gaps} : []}) {
        my $triggering = !defined $gap->{triggering} ? 'not-applicable'
            : $gap->{triggering} ? 'yes' : 'no';
        push @lines, sprintf(
            'Gap %d: %s -> %s; direct distance=%.4f percentile=%.1f%% triggering=%s semantic_pool=%s candidates=%d evaluated=%d accepted=%d rejected_repeat=%d rejected_acoustic=%d shortlisted=%d shortlist_excluded=%d.',
            0 + ($gap->{position} || 0),
            _label($job, $gap->{left_track_id}),
            _label($job, $gap->{right_track_id}),
            0 + ($gap->{direct_distance} || 0),
            100 * ($gap->{direct_percentile} || 0),
            $triggering,
            $gap->{semantic_pool} || 'unknown',
            0 + ($gap->{semantic_candidate_count} || 0),
            0 + ($gap->{evaluated_candidate_count} || 0),
            0 + ($gap->{accepted_candidate_count} || 0),
            0 + ($gap->{repeat_rejected_count} || 0),
            0 + ($gap->{acoustic_rejected_count} || 0),
            0 + ($gap->{shortlisted_candidate_count} || 0),
            0 + ($gap->{shortlist_excluded_count} || 0),
        );
    }

    my $selected = $artifact->{selected_strategy} || '';
    my $route = $selected eq 'adaptive-arc'
        ? $artifact->{arc} : $artifact->{primary};
    if (ref($route) eq 'HASH') {
        for my $leg (@{ref($route->{legs}) eq 'ARRAY' ? $route->{legs} : []}) {
            push @lines, sprintf(
                'Contextual route leg %d: seeds=[%s] -> %s; algorithm=%s distance=%.4f.',
                0 + ($leg->{position} || 0),
                join(', ', map { _label($job, $_) }
                    @{ref($leg->{seed_track_ids}) eq 'ARRAY'
                        ? $leg->{seed_track_ids} : []}),
                _label($job, $leg->{candidate_track_id}),
                $leg->{algorithm} || 'unknown',
                0 + ($leg->{distance} || 0),
            );
        }
    }

    my $preview = ($artifact->{selection_preview} || {});
    my $quality = ref($preview->{route_quality}) eq 'HASH'
        ? $preview->{route_quality} : {};
    if (%$quality) {
        my $models = _quality_by_role($quality);
        my $governing = $quality->{matrix_role} || 'governing';
        my $secondary_label =
            ((($quality->{model_selection} || {})->{direct_transition_caution} || 'normal')
                eq 'cautious') ? 'consensus' : 'advisory';
        for my $leg (@{ref($quality->{adjacent_legs}) eq 'ARRAY'
            ? $quality->{adjacent_legs} : []}) {
            my @measurements;
            for my $role (sort {
                ($a eq $governing ? 0 : 1) <=> ($b eq $governing ? 0 : 1)
                    || $a cmp $b
            } keys %$models) {
                my ($same) = grep {
                    ($_->{position} || 0) == ($leg->{position} || 0)
                        && ($_->{left_track_id} || '') eq ($leg->{left_track_id} || '')
                        && ($_->{right_track_id} || '') eq ($leg->{right_track_id} || '')
                } @{ref($models->{$role}->{adjacent_legs}) eq 'ARRAY'
                    ? $models->{$role}->{adjacent_legs} : []};
                next unless $same;
                push @measurements, sprintf(
                    '%s%s distance=%.4f percentile=%.1f%%',
                    $role, $role eq $governing ? ' (governing)' : " ($secondary_label)",
                    0 + ($same->{distance} || 0),
                    100 * ($same->{source_relative_percentile} || 0),
                );
            }
            push @lines, sprintf(
                'Route leg %d: %s -> %s; %s.',
                0 + ($leg->{position} || 0),
                _label($job, $leg->{left_track_id}),
                _label($job, $leg->{right_track_id}),
                join('; ', @measurements),
            );
        }
    }

    for my $addition (@{ref($job->{additions}) eq 'ARRAY' ? $job->{additions} : []}) {
        my $contributions = ref($addition->{guidance_contributions}) eq 'ARRAY'
            ? $addition->{guidance_contributions} : [];
        if (!@$contributions) {
            push @lines, 'Addition guidance: ' . _label($job, $addition->{track_id})
                . '; no optional adjustment.';
            next;
        }
        for my $item (@$contributions) {
            push @lines, sprintf(
                'Addition guidance: %s; provider=%s channel=%s scope=%s signal_score=%s confidence=%s policy_weight=%s contribution=%s rationale=%s.',
                _label($job, $addition->{track_id}),
                $item->{provider_id} || 'unknown',
                $item->{channel} || 'unknown',
                $item->{scope} || 'unknown',
                defined $item->{signal_score} ? $item->{signal_score} : 'n/a',
                defined $item->{confidence} ? $item->{confidence} : 'n/a',
                defined $item->{policy_weight} ? $item->{policy_weight} : 'n/a',
                defined $item->{contribution} ? $item->{contribution} : 'n/a',
                $item->{rationale} || 'n/a',
            );
        }
    }
    return \@lines;
}

1;
