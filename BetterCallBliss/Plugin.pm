package Plugins::BetterCallBliss::Plugin;

use strict;
use base qw(Slim::Plugin::Base);
use JSON::XS ();

use File::Basename qw(dirname);
use Config qw(%Config);
use File::Spec::Functions qw(catdir catfile);
use Slim::Control::Request;
use Slim::Music::Import;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Strings;

use Plugins::BetterCallBliss::BlissCompatibility;
use Plugins::BetterCallBliss::CandidateInventory;
use Plugins::BetterCallBliss::CandidateLibrary;
use Plugins::BetterCallBliss::ContextMenu;
use Plugins::BetterCallBliss::Defaults qw(
    preference_defaults
    ensure_preference_defaults
    ensure_guidance_provider_state
    migrate_artist_identity
);
use Plugins::BetterCallBliss::GuidanceLeaseCoordinator;
use Plugins::BetterCallBliss::Jobs;
use Plugins::BetterCallBliss::RouteMode;
use Plugins::BetterCallBliss::UserNotification;
use Plugins::BetterCallBliss::Web;

my $log = Slim::Utils::Log->addLogCategory({
    category     => 'plugin.bettercallbliss',
    defaultLevel => 'WARN',
    description  => 'DEBUG_PLUGIN_BETTERCALLBLISS',
    logGroups    => 'SCANNER',
});
my $prefs = preferences('plugin.bettercallbliss');
my $initialized = 0;
my $optimizer_binary;
my %binary_version_output;
my $optimizer_supports_destination_blocks;
my $optimizer_supports_fixed_gap_count;
my $optimizer_supports_repeat_window_repair;
my $optimizer_supports_duration_extension;
my $optimizer_supports_automatic_improvement;

sub getDisplayName { return 'PLUGIN_BETTERCALLBLISS_NAME'; }

sub initPlugin {
    my $class = shift;
    return 1 if $initialized;

    my $preference_defaults_version =
        $prefs->get('preference_defaults_version') || 0;
    migrate_artist_identity($prefs);
    $prefs->init(preference_defaults());
    ensure_preference_defaults($prefs);
    ensure_guidance_provider_state($prefs);
    if ($preference_defaults_version < 3) {
        # New policy and saturation preferences are backfilled by
        # ensure_preference_defaults above. Record that this installation has
        # seen their defaults so future migrations can remain explicit.
        $prefs->set('preference_defaults_version', 3);
    }
    my $dir = dirname(__FILE__);
    _loadStrings($dir);
    if (main::ISWINDOWS) {
        Slim::Utils::Misc::addFindBinPaths(catdir($dir, 'Bin', 'windows'));
    } elsif (main::ISMAC) {
        Slim::Utils::Misc::addFindBinPaths(catdir($dir, 'Bin', 'mac'));
    } else {
        for my $platform (_linuxBinaryPlatforms()) {
            Slim::Utils::Misc::addFindBinPaths(catdir($dir, 'Bin', $platform));
        }
    }
    $optimizer_binary = Slim::Utils::Misc::findbin('bliss-playlist-optimizer');
    my $optimizer_supports_progress = _optimizerSupportsProgress($optimizer_binary);
    my $optimizer_supports_trusted_request =
        _optimizerSupportsTrustedRequest($optimizer_binary);
    my $optimizer_supports_genre_policy =
        _optimizerSupportsGenrePolicy($optimizer_binary);
    my $optimizer_supports_candidate_library_scope =
        _optimizerSupportsCandidateLibraryScope($optimizer_binary);
    my $optimizer_supports_guidance_spi_v2 =
        _optimizerSupportsGuidanceSpiV2($optimizer_binary);
    my $optimizer_supports_v3_reader_lifecycle =
        Plugins::BetterCallBliss::GuidanceLeaseCoordinator::supports_optimizer(
            _binaryVersionOutput($optimizer_binary));
    my $optimizer_supports_provider_env =
        Plugins::BetterCallBliss::Jobs::supports_optimizer_provider_environment(
            _binaryVersionOutput($optimizer_binary));
    $optimizer_supports_destination_blocks =
        _optimizerSupportsDestinationBlocks($optimizer_binary);
    $optimizer_supports_fixed_gap_count =
        _optimizerSupportsFixedGapCount($optimizer_binary);
    $optimizer_supports_repeat_window_repair =
        _optimizerSupportsRepeatWindowRepair($optimizer_binary);
    $optimizer_supports_duration_extension =
        _optimizerSupportsDurationExtension($optimizer_binary);
    $optimizer_supports_automatic_improvement =
        _optimizerSupportsAutomaticImprovement($optimizer_binary);
    my $optimizer_supports_bounded_signal_families =
        _optimizerSupportsBoundedSignalFamilies($optimizer_binary);
    Plugins::BetterCallBliss::BlissCompatibility::init(
        $optimizer_binary,
        $optimizer_supports_genre_policy,
        $optimizer_supports_candidate_library_scope,
        $optimizer_supports_guidance_spi_v2,
        $optimizer_supports_fixed_gap_count,
        $optimizer_supports_repeat_window_repair,
        $optimizer_supports_duration_extension,
        $optimizer_supports_automatic_improvement,
        $optimizer_supports_bounded_signal_families,
    );
    Plugins::BetterCallBliss::Jobs::init(
        $optimizer_binary,
        $optimizer_supports_progress,
        $optimizer_supports_trusted_request,
        $optimizer_supports_v3_reader_lifecycle,
        $optimizer_supports_provider_env,
    );
    Plugins::BetterCallBliss::ContextMenu::init(
        $optimizer_supports_destination_blocks,
    );

    if (main::WEBUI) {
        require Plugins::BetterCallBliss::Settings;
        Plugins::BetterCallBliss::Settings->new;
        Plugins::BetterCallBliss::Web::init();
    }

    $class->SUPER::initPlugin();
    Slim::Control::Request::addDispatch(
        ['bettercallbliss', 'status'],
        [0, 1, 0, \&statusCommand],
    );

    Slim::Control::Request::addDispatch(
        ['bettercallbliss', 'route_to'],
        [1, 0, 1, \&routeToCommand],
    );

    Slim::Control::Request::addDispatch(
        ['bettercallbliss', 'job', '_cmd'],
        [0, 0, 1, \&jobCommand],
    );
    $initialized = 1;
    $log->info('initialized optimizer=' . ($optimizer_binary || 'missing')
        . ' progress=' . ($optimizer_supports_progress ? 'supported' : 'unsupported')
        . ' trusted_request='
        . ($optimizer_supports_trusted_request ? 'supported' : 'unsupported')
        . ' genre_policy='
        . ($optimizer_supports_genre_policy ? 'supported' : 'unsupported')
        . ' candidate_library_scope='
        . ($optimizer_supports_candidate_library_scope ? 'supported' : 'unsupported')
        . ' guidance_spi_v2='
        . ($optimizer_supports_guidance_spi_v2 ? 'supported' : 'unsupported')
        . ' destination_blocks='
        . ($optimizer_supports_destination_blocks ? 'supported' : 'unsupported')
        . ' fixed_gap_count_v1='
        . ($optimizer_supports_fixed_gap_count ? 'supported' : 'unsupported')
        . ' repeat_window_repair_v1='
        . ($optimizer_supports_repeat_window_repair ? 'supported' : 'unsupported'));
    return 1;
}

sub _optimizerSupportsProgress {
    my $binary = shift;
    my $output = _binaryVersionOutput($binary);
    return 1 if $output =~ /"progress_sidecar"\s*:\s*true/;
    my $version;
    if ($output =~ /"version"\s*:\s*"(\d+)\.(\d+)\.(\d+)"/) {
        $version = [$1, $2, $3];
    } else {
        return 0;
    }
    return 1 if $version->[0] > 0;
    return 1 if $version->[0] == 0 && $version->[1] > 1;
    return 1 if $version->[0] == 0 && $version->[1] == 1 && $version->[2] >= 3;
    return 0;
}

sub _optimizerSupportsTrustedRequest {
    my $binary = shift;
    my $output = _binaryVersionOutput($binary);
    return $output =~ /"trusted_request"\s*:\s*true/ ? 1 : 0;
}

sub _optimizerSupportsGenrePolicy {
    my $binary = shift;
    my $output = _binaryVersionOutput($binary);
    return $output =~ /"genre_policy"\s*:\s*true/ ? 1 : 0;
}

sub _optimizerSupportsCandidateLibraryScope {
    my $binary = shift;
    my $output = _binaryVersionOutput($binary);
    return $output =~ /"candidate_library_scope"\s*:\s*true/ ? 1 : 0;
}

sub _optimizerSupportsGuidanceSpiV2 {
    my $binary = shift;
    my $output = _binaryVersionOutput($binary);
    return $output =~ /"guidance_spi_v2"\s*:\s*true/ ? 1 : 0;
}

sub _optimizerSupportsDestinationBlocks {
    my $binary = shift;
    my $output = _binaryVersionOutput($binary);
    return $output =~ /"destination_blocks"\s*:\s*true/ ? 1 : 0;
}

sub _optimizerSupportsFixedGapCount {
    my $binary = shift;
    my $output = _binaryVersionOutput($binary);
    return $output =~ /"fixed_gap_count_v1"\s*:\s*true/ ? 1 : 0;
}

sub _optimizerSupportsRepeatWindowRepair {
    my $binary = shift;
    my $output = _binaryVersionOutput($binary);
    return $output =~ /"repeat_window_repair_v1"\s*:\s*true/ ? 1 : 0;
}

sub _optimizerSupportsDurationExtension {
    my $binary = shift;
    my $output = _binaryVersionOutput($binary);
    return $output =~ /"duration_extension_v1"\s*:\s*true/ ? 1 : 0;
}

sub _optimizerSupportsAutomaticImprovement {
    my $binary = shift;
    my $output = _binaryVersionOutput($binary);
    return $output =~ /"automatic_improvement_v1"\s*:\s*true/ ? 1 : 0;
}

sub _optimizerSupportsBoundedSignalFamilies {
    my $binary = shift;
    my $output = _binaryVersionOutput($binary);
    return $output =~ /"bounded_signal_families_v1"\s*:\s*true/ ? 1 : 0;
}

sub _binaryVersionOutput {
    my $binary = shift;
    return 0 unless $binary && -x $binary;
    return $binary_version_output{$binary}
        if exists $binary_version_output{$binary};
    my $quoted = $binary;
    $quoted =~ s/"/\\"/g;
    return $binary_version_output{$binary} =
        eval { qx("$quoted" version --json) } || '';
}

sub _loadStrings {
    my $dir = shift;
    my $strings = catfile($dir, 'strings.txt');
    return unless -r $strings;

    Slim::Utils::Strings::loadFile($strings);
    _activateStringsFile($strings);
}

sub _activateStringsFile {
    my $strings = shift;
    my $language = uc(Slim::Utils::Strings::getLanguage() || 'EN');
    my ($base_language) = split /_/, $language;
    my ($token, %values_by_token);

    if (open my $fh, '<:utf8', $strings) {
        while (my $line = <$fh>) {
            chomp $line;
            $line =~ s/\r\z//;
            next if $line =~ /^\s*\z/ || $line =~ /^#/;
            if ($line =~ /^(\S+)\z/) {
                $token = $1;
                next;
            }
            if (defined $token && $line =~ /^\t(\S*)\t(.+)\z/) {
                my $lang = uc($1 || $language);
                $values_by_token{$token}{$lang} = $2;
            }
        }
        close $fh;
    }

    for my $name (keys %values_by_token) {
        my $values = $values_by_token{$name};
        my $value = $values->{$language}
            || $values->{$base_language}
            || $values->{EN}
            || $values->{DE};
        Slim::Utils::Strings::setString($name, $value) if defined $value;
    }
}

sub _linuxBinaryPlatforms {
    my $signature = lc($Config{archname} || '');

    return ('aarch64-linux') if $signature =~ /\b(aarch64|arm64)\b/;
    return ('x86_64-linux') if $signature =~ /\b(x86_64|amd64)\b/;
    return ('armhf-linux') if $signature =~ /\b(armv6|armv7|armhf)\b/ || $signature =~ /gnueabihf/;

    return ('x86_64-linux', 'aarch64-linux', 'armhf-linux');
}

sub shutdownPlugin {
    Plugins::BetterCallBliss::Web::shutdown() if main::WEBUI;
    Plugins::BetterCallBliss::ContextMenu::shutdown();
    Plugins::BetterCallBliss::Jobs::shutdown();
    $initialized = 0;
}

sub optimizerBinary { return $optimizer_binary; }

sub _job_mode_label {
    my $job = shift || {};
    my $options = ref($job->{options}) eq 'HASH' ? $job->{options} : {};
    my $purpose = $options->{addition_purpose} || '';
    return Plugins::BetterCallBliss::RouteMode::action_name(
        $job->{route_source},
    ) if $job->{route_to_track};
    return 'Reorder only' if ($options->{extension_mode} || 'none') eq 'none';
    return 'Improve playlist automatically' if $purpose eq 'automatic_improvement'
        || ($options->{extension_mode} || '') eq 'automatic_improvement';
    return 'Improve difficult transitions' if $purpose eq 'automatic'
        || ($options->{extension_mode} || '') eq 'automatic';
    return 'Add spacing tracks as needed'
        if $purpose eq 'satisfy_constraints';
    return 'Extend playlist' if $purpose eq 'extend_playlist'
        || ($options->{extension_mode} || '') eq 'fixed_source_extension';
    return 'Fill every gap with N bridge tracks'
        if $purpose eq 'fixed_gap_count'
            || ($options->{extension_mode} || '') eq 'fixed_gap_count';
    return 'Strict gap bridge placement';
}

sub _job_payload {
    my $job = shift || {};
    my $options = ref($job->{options}) eq 'HASH' ? $job->{options} : {};
    my $started = int($job->{started_at} || 0);
    my $finished = int($job->{finished_at} || 0);
    my $elapsed = int(($finished || time()) - ($job->{started_at} || time()));
    $elapsed = 0 if $elapsed < 0;
    my $state = $job->{state} || 'unknown';
    my $status = $job->{stage} || $state;
    if ($state eq 'failed') {
        $status = 'Failed: ' . ($job->{error_code} || 'UNKNOWN_FAILURE');
    } elsif ($state eq 'completed') {
        $status = 'Completed';
        $status .= ' - added ' . (0 + ($job->{added_track_count} || 0))
            if ($options->{extension_mode} || 'none') ne 'none';
    } elsif ($state eq 'cancelled') {
        $status = 'Cancelled';
    }
    return {
        id => $job->{id} || '',
        state => $state,
        stage => $job->{stage} || '',
        status => $status,
        status_detail => Plugins::BetterCallBliss::Jobs::status_detail($job),
        status_detail_lines => Plugins::BetterCallBliss::Jobs::status_detail_lines($job),
        title => $job->{playlist_title} || 'Untitled source',
        mode => _job_mode_label($job),
        started_at => $started,
        started_text => Plugins::BetterCallBliss::Jobs::start_text($started),
        finished_at => $finished,
        elapsed_seconds => $elapsed,
        duration_text => Plugins::BetterCallBliss::Jobs::duration_text($elapsed),
        live_status => Plugins::BetterCallBliss::Jobs::compact_status($job),
        can_cancel => $state eq 'running' ? 1 : 0,
        error_code => $job->{error_code} || '',
        error => Plugins::BetterCallBliss::Web::_localized_job_error($job->{error} || ''),
        write_state => $job->{write_state} || '',
        write_error_code => $job->{write_error_code} || '',
        write_error => $job->{write_error} || '',
        source_track_count => 0 + ($job->{track_count} || 0),
        final_track_count => 0 + ($job->{final_track_count} || 0),
        added_track_count => 0 + ($job->{added_track_count} || 0),
    };
}

sub _job_lists_payload {
    my @summaries = map { _job_payload($_) } Plugins::BetterCallBliss::Jobs::all();
    my @running = grep { ($_->{state} || '') eq 'running' } @summaries;
    my @recent = grep { ($_->{state} || '') ne 'running' } @summaries;
    my $limit = Plugins::BetterCallBliss::Jobs::history_limit();
    splice(@recent, $limit) if defined($limit) && @recent > $limit;
    return (\@running, \@recent);
}

sub routeToCommand {
    my $request = shift;
    my $client = $request->client();
    my $target_track_id = $request->getParam('target_track_id');
    my $target_album_id = $request->getParam('target_album_id');
    my $route_source = Plugins::BetterCallBliss::RouteMode::normalize_source(
        $request->getParam('route_source'),
    );
    my $candidate_library_id = $request->getParam('candidate_library_id');
    my $track_target = defined $target_track_id && "$target_track_id" =~ /^\d+$/;
    my $album_target = defined $target_album_id && "$target_album_id" =~ /^\d+$/;
    if (!$client || ($track_target ? 1 : 0) + ($album_target ? 1 : 0) != 1) {
        $request->addResult('state', 'failed');
        $request->addResult('error_code', 'INVALID_ROUTE_CONTEXT');
        $request->addResult(
            'error',
            'Bliss me there requires a selected player and exactly one local track or album destination',
        );
        $request->setStatusBadParams();
        return;
    }
    if (!defined $route_source) {
        $request->addResult('state', 'failed');
        $request->addResult('error_code', 'INVALID_ROUTE_SOURCE');
        $request->addResult(
            'error',
            'Bliss me there received an unknown route source',
        );
        $request->setStatusBadParams();
        return;
    }
    if ($album_target && !$optimizer_supports_destination_blocks) {
        $request->addResult('state', 'failed');
        $request->addResult('error_code', 'ALBUM_DESTINATION_UNSUPPORTED');
        $request->addResult(
            'error',
            'The installed playlist optimizer does not support complete-album destinations',
        );
        $request->setStatusBadParams();
        return;
    }

    if ($^O eq 'MSWin32' && Slim::Music::Import->stillScanning()) {
        my $message = $request->string(
            'PLUGIN_BETTERCALLBLISS_LIBRARY_SCAN_IN_PROGRESS',
        );
        $log->info(
            'stage=RouteToTrackRejected player=' . ($client->id || 'unknown')
            . ($album_target ? " target_album=$target_album_id"
                : " target_track=$target_track_id")
            . ' code=LIBRARY_SCAN_IN_PROGRESS'
        );
        $request->addResult('state', 'failed');
        $request->addResult('error_code', 'LIBRARY_SCAN_IN_PROGRESS');
        $request->addResult('error', $message);
        $request->addResult('message', $message);
        Plugins::BetterCallBliss::UserNotification::scan_blocked($client->id, $message);
        $request->addResult('offset', 0);
        $request->addResult('count', 1);
        $request->setResultLoopHash('item_loop', 0, {
            text => $message,
            type => 'text',
            # Material wraps a lone non-clickable text result in presentation
            # markup before reusing its title as a nextWindow notification.
            # Marking this transient result as a normal item prevents that
            # wrapper; nextWindow consumes it before it can be opened.
            style => 'item',
        });
        $request->setStatusDone();
        return;
    }

    my ($job, $error);
    eval {
        $candidate_library_id = Plugins::BetterCallBliss::CandidateLibrary::route_context_id(
            $client, $candidate_library_id, $request->getParam('library_id'),
        );
        $job = Plugins::BetterCallBliss::Jobs::start_route_to_track_preview_deferred(
            $client->id,
            $track_target ? 0 + $target_track_id : undef,
            {
                quick_route => 1,
                auto_apply => 1,
                route_source => $route_source,
                candidate_library_id => $candidate_library_id,
                ($album_target ? (target_album_id => 0 + $target_album_id) : ()),
            },
        );
    };
    $error = $@;
    if ($error || !$job) {
        $error ||= 'Could not start Bliss me there';
        $error =~ s/\s+at\s+\S+\s+line\s+\d+\.?\s*$//;
        $error =~ s/\s+/ /g;
        $error = substr($error, 0, 500);
        $log->error(
            'stage=RouteToTrackStartFailed player=' . ($client->id || 'unknown')
            . ($album_target ? " target_album=$target_album_id"
                : " target_track=$target_track_id")
            . " message=$error"
        );
        $request->addResult('state', 'failed');
        $request->addResult('error_code', 'ROUTE_START_FAILED');
        $request->addResult('error', $error);
        $request->addResult('message', $error);
        $request->setStatusDone();
        return;
    }

    $request->addResult('state', 'running');
    $request->addResult('job_id', $job->{id});
    $request->addResult(
        'message',
        $route_source eq 'round_trip'
            ? 'Building an excursion through the selected '
                . ($album_target ? 'album' : 'track')
                . ' and back to the upcoming queue; it will be inserted after the current song when ready.'
        : $route_source eq 'now_playing'
            ? 'Building a fluent route from the currently playing song; it will replace the upcoming queue with the route and selected '
                . ($album_target ? 'album' : 'track') . ' when ready.'
            : 'Building a fluent route from the queue end; the selected '
                . ($album_target ? 'album' : 'track') . ' will be appended when ready.',
    );
    $request->setStatusDone();
}

sub jobCommand {
    my $request = shift;
    my $cmd = $request->getParam('_cmd') || '';
    if ($request->paramUndefinedOrNotOneOf($cmd, ['status', 'cancel']) ) {
        $request->setStatusBadParams();
        return;
    }

    my $job_id = $request->getParam('job_id') || '';
    if (!$job_id) {
        $request->setStatusBadParams();
        return;
    }

    my ($job, $error);
    if ($cmd eq 'cancel') {
        eval { $job = Plugins::BetterCallBliss::Jobs::cancel($job_id); };
        $error = $@;
    } else {
        $job = Plugins::BetterCallBliss::Jobs::get($job_id);
    }

    if ($error) {
        $error =~ s/\s+/ /g;
        $request->addResult('state', 'failed');
        $request->addResult('error_code', 'JOB_COMMAND_FAILED');
        $request->addResult('error', $error);
    } elsif (!$job) {
        $request->addResult('state', 'not_found');
        $request->addResult('error_code', 'JOB_NOT_FOUND');
        $request->addResult('error', Slim::Utils::Strings::string('PLUGIN_BETTERCALLBLISS_JOB_NOT_FOUND'));
    } else {
        $request->addResult('job', _job_payload($job));
    }

    my ($running, $recent) = _job_lists_payload();
    $request->addResult('running_jobs', $running);
    $request->addResult('recent_jobs', $recent);
    $request->setStatusDone();
}

sub statusCommand {
    my $request = shift;
    my $status = Plugins::BetterCallBliss::BlissCompatibility::snapshot();
    $request->addResult('ready', 0 + $status->{ready});
    $request->addResult('problem_count', scalar @{$status->{problems}});
    $request->addResult('notice_count', scalar @{$status->{notices} || []});
    $request->addResult('blissmixer_enabled', 0 + $status->{bliss_enabled});
    $request->addResult('blissmixer_version', $status->{bliss_version} || '');
    $request->addResult(
        'blissmixerlab_enabled', 0 + $status->{blissmixerlab_enabled},
    );
    $request->addResult(
        'blissmixerlab_version', $status->{blissmixerlab_version} || '',
    );
    $request->addResult(
        'personalization_state', $status->{personalization_state} || 'unknown',
    );
    $request->addResult(
        'learned_matrix_available', 0 + $status->{matrix_available},
    );
    my $inventory = Plugins::BetterCallBliss::CandidateInventory::status();
    $request->addResult('candidate_inventory_ready', 0 + $inventory->{ready});
    $request->addResult(
        'non_lms_bliss_row_count', 0 + $inventory->{unmatched_row_count},
    ) if defined $inventory->{unmatched_row_count};
    $request->addResult(
        'candidate_library_id', $inventory->{candidate_library_id} || '',
    ) if $inventory->{ready};
    $request->addResult(
        'candidate_library_name',
        $inventory->{candidate_library_name} || 'All tracks',
    ) if $inventory->{ready};
    $request->addResult(
        'candidate_library_track_count',
        0 + ($inventory->{candidate_library_track_count} || 0),
    ) if $inventory->{ready};
    $request->addResult(
        'candidate_library_allowed_bliss_row_count',
        0 + ($inventory->{allowed_row_count} || 0),
    ) if $inventory->{ready};
    $request->addResult(
        'candidate_library_excluded_bliss_row_count',
        0 + ($inventory->{virtual_library_excluded_bliss_row_count} || 0),
    ) if $inventory->{ready};
    $request->addResult('non_lms_bliss_audit_path', $inventory->{audit_path})
        if $inventory->{audit_path};
    $request->addResult('ux_contract', 'extras-job-editor-v23');
    $request->addResult(
        'working_mode',
        'per-job-adaptive/optimize-or-preserve/none-auto-extend/context-route-to-track/playlist-or-queue-output',
    );
    $request->setStatusDone();
}

1;
