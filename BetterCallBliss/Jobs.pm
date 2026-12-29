package Plugins::BetterCallBliss::Jobs;

use strict;
use Digest::SHA qw(sha256_hex);
use Errno qw(ESRCH);
use File::Basename qw(basename);
use File::Path qw(make_path);
use File::Spec;
use Fcntl qw(:flock);
use File::Slurp qw(read_file write_file);
use Scalar::Util qw(blessed);
use JSON::XS;
use JSON::PP ();
use Proc::Background;
use Time::HiRes qw(time);
use Slim::Music::Import;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Strings ();
use Slim::Utils::Timers;
use Slim::Utils::Unicode;
use Slim::Player::Client;
use Slim::Player::Playlist;
use Slim::Player::Source;
use Plugins::BetterCallBliss::BlissCompatibility;
use Plugins::BetterCallBliss::BridgeResolver;
use Plugins::BetterCallBliss::CandidateInventory;
use Plugins::BetterCallBliss::ScanJobBinding;
use Plugins::BetterCallBliss::CandidateGuidance;
use Plugins::BetterCallBliss::DurationTarget;
use Plugins::BetterCallBliss::GuidanceProviderDiscovery;
use Plugins::BetterCallBliss::AlbumDestination;
use Plugins::BetterCallBliss::JobOptions;
use Plugins::BetterCallBliss::JobHistory;
use Plugins::BetterCallBliss::LogDiagnostics;
use Plugins::BetterCallBliss::RequestBuilder;
use Plugins::BetterCallBliss::PlaylistWriter;
use Plugins::BetterCallBliss::QueueWriter;
use Plugins::BetterCallBliss::RepeatConflicts;
use Plugins::BetterCallBliss::RouteMode;
use Plugins::BetterCallBliss::UserNotification;

my $log = Slim::Utils::Log::logger('plugin.bettercallbliss');
my $server_prefs = preferences('server');
my $plugin_prefs = preferences('plugin.bettercallbliss');
my ($optimizer_binary, $job_root, $library_cache_root,
    $optimizer_supports_progress, $optimizer_supports_trusted_request,
    $optimizer_supports_v3_reader_lifecycle, $optimizer_supports_provider_env);
my %jobs;
my %retention_notices;
my %pre_start_cancels;
my $job_history;
my $history_recheck_scheduled = 0;
my $history_expiry_generation = 0;
my $serial = 0;
my $last_web_activity = 0;
my @pending_web_preparations;
my $background_parallel_workers;

use constant DEFERRED_WEB_PREPARATION_DELAY => 0.5;
use constant WEB_RESPONSE_GRACE => 2;

sub note_web_activity {
    $last_web_activity = time();
}

sub _schedule_web_preparation {
    my $callback = shift;
    my $runner;
    $runner = sub {
        my $idle_for = time() - ($last_web_activity || 0);
        if ($idle_for < WEB_RESPONSE_GRACE) {
            Slim::Utils::Timers::setTimer(
                undef,
                time() + (WEB_RESPONSE_GRACE - $idle_for),
                $runner,
            );
            return;
        }
        my $work = $callback;
        $runner = undef;
        $work->();
    };
    Slim::Utils::Timers::setTimer(
        undef, time() + DEFERRED_WEB_PREPARATION_DELAY, $runner,
    );
}

sub _defer_web_preparation {
    my $callback = shift;
    push @pending_web_preparations, $callback;
}

sub finish_web_response {
    note_web_activity();
    my @ready = splice @pending_web_preparations;
    _schedule_web_preparation($_) for @ready;
}

sub init {
    $optimizer_binary = shift;
    $optimizer_supports_progress = shift ? 1 : 0;
    $optimizer_supports_trusted_request = shift ? 1 : 0;
    $optimizer_supports_v3_reader_lifecycle = shift ? 1 : 0;
    $optimizer_supports_provider_env = shift ? 1 : 0;
    my $cache_root = ($server_prefs->get('cachedir') || Slim::Utils::Prefs::dir())
        . '/bettercallbliss';
    $job_root = $cache_root . '/jobs';
    $library_cache_root = $cache_root . '/library-cache';
    make_path($job_root) unless -d $job_root;
    make_path($library_cache_root) unless -d $library_cache_root;
    Plugins::BetterCallBliss::CandidateInventory::init($cache_root);
    $job_history = Plugins::BetterCallBliss::JobHistory->new($job_root);
    $history_recheck_scheduled = 0;
    for my $job ($job_history->load) {
        # This flag is only an in-process optimization. After a restart,
        # reconcile against the locked result and durable completion marker.
        delete $job->{_guidance_recovered_needs_save};
        $job->{_guidance_recovery_pending} = 1 if $job->{_guidance_unconfirmed_readers};
        if (($job->{state} || '') eq 'running') {
            $job->{state} = 'failed';
            $job->{stage} = 'Interrupted';
            $job->{finished_at} = time();
            $job->{error_code} = 'PREVIEW_INTERRUPTED';
            $job->{error} = 'Lyrion stopped before the preview finished. Adjust the settings and run the preview again.';
            $job->{_history_orphaned} = 1;
        } elsif ($job->{_history_cleanup_pending}) {
            $job->{_history_orphaned} = 1;
        }
        $jobs{$job->{id}} = $job;
    }
    _prune_history();
    # Providers and late native completion proofs may not yet be available.
    # Retry only while an orphan actually requires recovery.
    _schedule_guidance_recovery(10) if grep { $_->{_guidance_recovery_pending} } values %jobs;
}

sub _guidance_recovery_next_delay {
    my $delay = shift;
    return 20 unless defined($delay) && $delay >= 10;
    return $delay < 1800 ? $delay * 2 : 3600;
}

sub _schedule_guidance_recovery {
    my $delay = shift;
    if ($^O eq 'MSWin32') {
        local @INC = (File::Basename::dirname(__FILE__), @INC);
        return unless eval { require Plugins::BlissGuidance::LeaseJournal;
            Plugins::BlissGuidance::LeaseJournal->recovery_supported };
    }
    $delay = 10 unless defined($delay) && $delay >= 10;
    $delay = 3600 if $delay > 3600;
    my $scheduled_history = $job_history;
    Slim::Utils::Timers::setTimer(undef, time() + $delay, sub {
        return unless $job_history && $job_history eq $scheduled_history;
        for my $job (values %jobs) {
            next unless $job->{_guidance_recovery_pending};
            next unless _prepare_recovered_guidance($job);
            _save_recovered_guidance($job, $job_history);
        }
        _prune_history();
        _schedule_guidance_recovery(_guidance_recovery_next_delay($delay))
            if grep { $_->{_guidance_recovery_pending} } values %jobs;
    });
}

# Once provider cleanup succeeded, a history-write retry must not call the
# provider again: its journal may already have been removed.
sub _prepare_recovered_guidance {
    my $job = shift;
    return 0 unless $job->{_guidance_recovery_pending};
    return 1 if $job->{_guidance_recovered_needs_save};
    return 0 unless _recover_guidance_job($job);
    $job->{_guidance_recovered_needs_save} = 1;
    return 1;
}

sub _save_recovered_guidance {
    my ($job, $history) = @_;
    return 0 unless $job->{_guidance_recovered_needs_save};
    delete @{$job}{qw(_guidance_recovery_pending _guidance_unconfirmed_readers _guidance_recovered_needs_save)};
    my $ok = eval { $history->save($job); 1 };
    return 1 if $ok;
    my $error = $@;
    $job->{_guidance_unconfirmed_readers} = 1;
    $job->{_guidance_recovery_pending} = 1;
    $job->{_guidance_recovered_needs_save} = 1;
    $log->warn('Could not save recovered guidance lease state: ' . $error);
    return 0;
}

sub _recover_guidance_job {
    my ($job, $root_override) = @_;
    return 0 unless ref($job) eq 'HASH' && ($job->{id} || '') =~ /\Apreview-\d+-[A-Za-z0-9_-]+\z/;
    my $root = defined($root_override) ? $root_override : $job_root;
    return 0 unless defined($root) && !ref($root);
    my $dir = File::Spec->catdir($root, $job->{id});
    return 0 if -l $dir || !-d $dir;
    my $journal_root = File::Spec->catdir($dir, 'guidance-leases');
    return 0 if -l $journal_root || !-d $journal_root;
    local @INC = (File::Basename::dirname(__FILE__), @INC);
    return 0 unless eval { require Plugins::BlissGuidance::LeaseJournal;
        require Plugins::BetterCallBliss::GuidanceLeaseCoordinator;
        require Plugins::BetterCallBliss::GuidanceRestartRecovery; 1 };
    my $journal = eval { Plugins::BlissGuidance::LeaseJournal->new($journal_root) } or return 0;
    my $registry = _guidance_lease_registry(1) or return 0;
    return 0 unless $registry->can('recover_optimizer');
    my $coordinator = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new($registry, $journal);
    my $discover = eval { Plugins::BetterCallBliss::GuidanceProviderDiscovery::discover() };
    return 0 unless ref($discover) eq 'HASH' && ref($discover->{providers}) eq 'ARRAY';
    my $resolve = sub {
        my ($public, $native, $resources, $artifacts) = @_;
        my @matches = grep { $_->{available} && ($_->{provider_id} || '') eq $public
            && (($_->{descriptor}{native_spi} || {})->{provider_id} || '') eq $native }
            @{$discover->{providers}};
        return unless @matches == 1;
        return Plugins::BetterCallBliss::GuidanceProviderDiscovery::recover_lease(
            $matches[0], $resources, $artifacts);
    };
    my $ok = eval { Plugins::BetterCallBliss::GuidanceRestartRecovery::recover(
        $coordinator, $journal, $job->{id}, File::Spec->catfile($dir, 'request.json'),
        File::Spec->catfile($dir, 'result.json'), $resolve) };
    $log->info('Recovered completed guidance leases for preview ' . $job->{id}) if $ok;
    return $ok ? 1 : 0;
}

sub _prune_history {
    return unless $job_history;
    for my $job (values %jobs) {
        next unless $job->{_history_orphaned};
        next unless _history_process_exited($job->{_history_owner_pid});
        if ($job->{_history_launching}) {
            next if $job_history->result_in_use($job->{id});
        } else {
            next unless _history_process_exited($job->{_history_optimizer_pid});
        }
        my $recovered = _prepare_recovered_guidance($job);
        delete @{$job}{qw(_history_orphaned _history_cleanup_pending _history_external_pending _history_launching)};
        my $ok = $recovered ? _save_recovered_guidance($job, $job_history)
            : eval { $job_history->save($job); 1 };
        unless ($ok) {
            $job->{_history_orphaned} = 1;
            $log->warn('Could not save preview history: ' . $@);
        }
    }
    my %protected = map { $_->{id} => 1 }
        grep { ($_->{state} || '') eq 'running' || $_->{_history_busy} || $_->{_history_orphaned}
            || ($_->{write_state} || '') eq 'running' } values %jobs;
    my @removed = eval { $job_history->prune(\%protected, history_policy()) };
    if ($@) { $log->warn('Could not prune preview history: ' . $@); return; }
    my $oversized = $job_history->last_oversized;
    for my $id (@removed) {
        my $job = delete $jobs{$id};
        $job->{_history_evicted} = 1 if $job;
        next unless $job && $oversized->{$id};
        $retention_notices{$id} = {
            %$job, state => 'failed', stage => 'Not retained',
            error_code => 'PREVIEW_NOT_RETAINED',
            error => 'This preview exceeded the configured storage limit and was removed. Increase the limit and run it again.',
            artifact => undef, final_track_ids => [],
        };
    }
    my @notice_ids = sort { ($retention_notices{$b}{started_at} || 0) <=> ($retention_notices{$a}{started_at} || 0) } keys %retention_notices;
    if (@notice_ids > 8) {
        delete $retention_notices{$_} for @notice_ids[8 .. $#notice_ids];
    }
    my $expiry_generation = ++$history_expiry_generation;
    my $policy = history_policy();
    if (defined $policy->{days}) {
        my $next;
        for my $job (values %jobs) {
            next if $protected{$job->{id}} || ($job->{state} || '') eq 'running';
            my $when = ($job->{started_at} || 0) + $policy->{days} * 86400;
            next if $when <= time();
            $next = $when if !defined($next) || $when < $next;
        }
        if (defined $next) {
            my $scheduled_history = $job_history;
            Slim::Utils::Timers::setTimer(undef, $next + 1, sub {
                return unless $job_history && $job_history eq $scheduled_history
                    && $expiry_generation == $history_expiry_generation;
                _prune_history();
            });
        }
    }
    if (!$history_recheck_scheduled && !main::ISWINDOWS && grep {
        $_->{_history_orphaned}
            && ($_->{_history_owner_pid} || '') =~ /\A[1-9]\d*\z/
            && ($_->{_history_optimizer_pid} || '') =~ /\A[1-9]\d*\z/
    } values %jobs) {
        $history_recheck_scheduled = 1;
        my $scheduled_history = $job_history;
        Slim::Utils::Timers::setTimer(undef, time() + 10, sub {
            return unless $job_history && $job_history eq $scheduled_history;
            $history_recheck_scheduled = 0;
            _prune_history();
        });
    }
}

sub history_limit {
    my $value = $plugin_prefs->get('preview_history_limit');
    return 8 unless defined $value;
    return undef if $value eq '';
    return 8 unless $value =~ /\A\d+\z/ && $value >= 1;
    return 0 + $value;
}

sub history_policy {
    my $size = $plugin_prefs->get('preview_history_size_mb');
    $size = 250 unless defined($size) && $size =~ /\A\d+\z/ && $size >= 1;
    my $days = $plugin_prefs->get('preview_history_days');
    $days = undef unless defined($days) && $days =~ /\A\d+\z/ && $days >= 1;
    return { count => history_limit(), days => $days, max_bytes => $size * 1000000 };
}

sub refresh_history_retention { _prune_history() }

sub _history_process_exited {
    my ($pid) = @_;
    return 0 if main::ISWINDOWS || !defined($pid) || $pid !~ /\A[1-9]\d*\z/;
    local $! = 0;
    return 0 if kill 0, $pid;
    return $! == ESRCH ? 1 : 0;
}

sub _remember_terminal {
    my ($job) = @_;
    return unless $job_history && $job && ($job->{state} || '') =~ /\A(?:completed|failed|cancelled)\z/;
    return if $job->{_history_orphaned} || $job->{_history_evicted};
    if ($job->{_history_busy}) {
        $job->{_history_cleanup_pending} = 1;
    } else {
        delete @{$job}{qw(_history_cleanup_pending _history_external_pending)};
    }
    my $ok = eval { $job_history->save($job); 1 };
    unless ($ok) { $log->warn('Could not save preview history: ' . $@); return; }
    _prune_history();
}

sub _remember_running {
    my ($job) = @_;
    return unless $job_history && $job && ($job->{state} || '') eq 'running';
    $job->{_history_owner_pid} = $$;
    $job->{_history_optimizer_pid} = $$ unless defined $job->{_history_optimizer_pid};
    $job->{_history_external_pending} = ($job->{_history_busy} || 0)
        > ($job->{_history_waiting_optimizer} ? 1 : 0) ? 1 : 0;
    my $ok = eval { $job_history->save($job); 1 };
    $log->warn('Could not save running preview history: ' . $@) unless $ok;
    return $ok;
}

sub _history_busy_begin {
    my ($job) = @_;
    if ($job) {
        $job->{_history_busy}++;
        _remember_running($job);
    }
}

sub _history_busy_end {
    my ($job) = @_;
    return unless $job;
    $job->{_history_busy}-- if $job->{_history_busy};
    _remember_running($job) if ($job->{state} || '') eq 'running';
    _cleanup_scan_snapshot($job)
        if !$job->{_history_busy} && ($job->{state} || '') ne 'running';
    _remember_terminal($job)
        if !$job->{_history_busy} && ($job->{state} || '') ne 'running';
}

sub _cleanup_scan_snapshot {
    my ($job) = @_;
    my $process = $job && $job->{_scan_snapshot_process} || return;
    return if $job->{_history_busy} || $job->{_guidance_unconfirmed_readers};
    if (eval { $process->cleanup(discard_inventory => 1); 1 }) {
        delete $job->{_scan_snapshot_process};
    } else {
        $log->warn('Could not clean up job database snapshots: ' . ($@ || 'unknown error'));
    }
}

sub _guidance_lease_registry {
    my $supported = shift;
    return unless $supported;
    local @INC = (File::Basename::dirname(__FILE__), @INC);
    return unless eval { require Plugins::BlissGuidance::ResourceLease; 1 };
    my $class = 'Plugins::BlissGuidance::ResourceLease';
    return unless $class->can('new') && $class->can('hold') && $class->can('matches')
        && $class->can('bind_optimizer') && $class->can('settle_from_optimizer');
    return eval { $class->new };
}

sub _guidance_journal {
    my $job = shift;
    return unless ref($job) eq 'HASH' && defined($job->{request_path}) && !ref($job->{request_path});
    my $dir = File::Basename::dirname($job->{request_path});
    return unless -d $dir && !-l $dir;
    my $root = File::Spec->catdir($dir, 'guidance-leases');
    return if -l $root;
    eval { make_path($root, {mode=>0700}) unless -d $root; 1 } or return;
    local @INC = (File::Basename::dirname(__FILE__), @INC);
    return unless eval { require Plugins::BlissGuidance::LeaseJournal; 1 };
    return eval { Plugins::BlissGuidance::LeaseJournal->new($root) };
}

sub _bind_guidance_leases {
    my ($job, $registry, $records) = @_;
    return 1 unless defined $records;
    return 0 unless ref($records) eq 'ARRAY';
    return 1 unless @$records;
    return 0 unless $job && blessed($registry)
        && eval { require Plugins::BetterCallBliss::GuidanceLeaseCoordinator; 1 };
    my $journal = _guidance_journal($job) or return 0;
    my $coordinator = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new($registry, $journal);
    $job->{_guidance_unconfirmed_readers} = 1;
    $job->{_guidance_lease_coordinator} = $coordinator;
    # Persist the protection before allowing an optimizer to start: an
    # interrupted server cannot infer that its descendant readers have exited.
    return 0 unless _remember_running($job);
    return eval { $coordinator->bind($job->{id}, $job->{request_path}, $records) } ? 1 : 0;
}

sub _settle_guidance_leases {
    my ($job, $exit) = @_;
    return 0 unless $job && $job->{_guidance_unconfirmed_readers}
        && defined($exit) && !ref($exit) && "$exit" eq '0'
        && blessed($job->{_guidance_lease_coordinator})
        && $job->{_guidance_lease_coordinator}->can('settle')
        && ref($job->{artifact}) eq 'HASH';
    my $ok = eval { $job->{_guidance_lease_coordinator}->settle($job->{request_path}, $job->{artifact}) };
    return 0 unless $ok;
    delete @{$job}{qw(_guidance_unconfirmed_readers _guidance_lease_coordinator)};
    return 1;
}

sub _schedule_guidance_settlement_retry {
    my ($job, $exit, $delay) = @_;
    my $coordinator = $job->{_guidance_lease_coordinator};
    return unless $job->{_guidance_unconfirmed_readers} && blessed($coordinator)
        && $coordinator->can('retryable')
        && eval { $coordinator->retryable($job->{request_path}, $job->{artifact}) };
    $delay ||= 10;
    my $history = $job_history;
    Slim::Utils::Timers::setTimer(undef, time() + $delay, sub {
        return unless $job_history && $history && $job_history eq $history;
        if (_settle_guidance_leases($job, $exit)) {
            _cleanup_scan_snapshot($job);
            _remember_terminal($job) if ($job->{state} || '') ne 'running';
            return;
        }
        _schedule_guidance_settlement_retry($job, $exit, $delay < 1800 ? $delay * 2 : 3600);
    });
}

sub _json {
    return JSON::XS->new->utf8->canonical->pretty;
}

sub _write_json {
    my ($path, $value) = @_;
    write_file($path, {binmode => ':raw'}, _json()->encode($value));
}

sub _artifact_descriptor {
    my ($path) = @_;
    my $bytes = read_file($path, binmode => ':raw');
    return {
        path => $path,
        sha256 => sha256_hex($bytes),
    };
}

sub _file_identity {
    my $path = shift;
    my @stat = stat($path);
    return unless @stat;
    return join(':', @stat[0, 1, 7, 9]);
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

sub _repeat_capacity_hint {
    my $job = shift;
    my $total = $job->{track_count};
    for my $rule (
        ['artist', $job->{options}->{artist_window}],
        ['album', $job->{options}->{album_window}],
    ) {
        my ($field, $window) = @$rule;
        next unless $window > 0;
        my %counts;
        for my $label (values %{$job->{labels}}) {
            my $value = $label->{$field} || '';
            $counts{$value}++ if length $value;
        }
        for my $value (sort keys %counts) {
            my $occurrences = $counts{$value};
            my $available = $total - $occurrences;
            my $required = $window * ($occurrences - 1);
            next if $available >= $required;
            my $kind = ucfirst($field);
            return "$kind repeat window $window cannot be satisfied: "
                . "$occurrences of $total tracks are '$value', but $required "
                . "other-$field separators are required and only $available are available. "
                . "The base route cannot satisfy this; reduce or disable the window "
                . "before using either Reorder only or Extend automatically.";
        }
    }
    return;
}

sub _extension_detail {
    my ($options, $job) = @_;
    my $mode = $options->{extension_mode} || 'none';
    return 'Additional tracks: none; this run only reorders the source set.'
        if $mode eq 'none';
    return 'Additional tracks: automatically improve the playlist; shared maximum '
        . (0 + ($options->{max_added_tracks} || 0)) . ' tracks.'
        if $mode eq 'automatic_improvement';
    return 'Additional tracks: improve difficult transitions; may add up to '
        . (0 + ($options->{max_added_tracks} || 0))
        . ' tracks when transitions exceed the configured trigger.'
        if $mode eq 'automatic';
    return 'Additional tracks: make the playlist exactly '
        . (0 + ($options->{additional_track_count} || 0))
        . ' tracks longer.'
        if $mode eq 'exact_count';
    return 'Additional tracks: reach '
        . (0 + ($options->{target_track_count} || 0))
        . ' total tracks.'
        if $mode eq 'target_count';
    return 'Additional tracks: double the source playlist to '
        . (0 + ($options->{target_track_count} || 0))
        . ' total tracks.'
        if $mode eq 'double_count';
    return 'Additional tracks: add the minimum repeat-window spacing needed, up to '
        . (0 + ($options->{max_added_tracks} || 0))
        . ' additions.'
        if $mode eq 'repeat_window_repair';
    return 'Additional tracks: extend the playlist against the complete source '
        . 'set as the fixed reference.'
        if $mode eq 'fixed_source_extension';
    return 'Destination route: choose between '
        . (0 + ($options->{route_min_intermediates} || 0))
        . ' and ' . (0 + ($options->{route_max_intermediates} || 0))
        . ' intermediate tracks automatically.'
        if $mode eq 'destination_route'
            && ($options->{route_length_policy} || '') eq 'automatic';
    return 'Destination route: use exactly '
        . (0 + ($options->{route_exact_intermediates} || 0))
        . ' intermediate tracks.'
        if $mode eq 'destination_route';
    return 'Additional tracks: ' . $mode;
}

sub _ordering_detail {
    my $options = shift || {};
    if (($options->{extension_mode} || '') eq 'repeat_window_repair'
        || ($options->{extension_mode} || '') eq 'automatic_improvement') {
        return ($options->{ordering_policy} || '') eq 'preserve_order'
            ? 'Ordering: preserve and freeze the source order, then repair its gaps.'
            : 'Ordering: optimize and freeze the source-only order, then repair its gaps.';
    }
    return ($options->{ordering_policy} || '') eq 'preserve_order'
        ? 'Ordering: preserve the source order; additions are placed around those anchors.'
        : 'Ordering: optimize source and added tracks together.';
}

sub _native_progress_detail {
    my $job = shift || {};
    my $progress = ref($job->{native_progress}) eq 'HASH'
        ? $job->{native_progress} : undef;
    return unless $progress && length($progress->{msg} || '');
    my $detail = 'Status: native optimizer - ' . $progress->{msg};
    if (defined $progress->{percent}) {
        $detail .= sprintf(' (%.0f%%', 0 + $progress->{percent});
        if (defined $progress->{current} && defined $progress->{total}) {
            $detail .= ', ' . (0 + $progress->{current}) . '/' . (0 + $progress->{total});
        }
        $detail .= ')';
    } elsif (defined $progress->{current} && defined $progress->{total}) {
        $detail .= ' (' . (0 + $progress->{current}) . '/' . (0 + $progress->{total}) . ')';
    }
    $detail .= '.' unless $detail =~ /[.!?]\s*$/;
    return $detail;
}
sub _running_phase_detail {
    my $job = shift || {};
    my $native = _native_progress_detail($job);
    return $native if $native;
    if (!$job->{process}) {
        my $stage = $job->{stage} || '';
        return 'Status: ' . $stage . '.'
            if $stage eq 'Preparing source and candidate library'
                || $stage eq 'Capturing candidate library'
                || $stage eq 'Capturing library database snapshots'
                || $stage =~ /^Rebuilding candidate library:/
                || $stage eq 'Preparing play-count guidance'
                || $stage eq 'Matching Last.fm guidance to candidate library';
        if (($job->{lastfm_state} || '') eq 'preparing') {
            return 'Status: ' . $job->{lastfm_progress_message}
                if length($job->{lastfm_progress_message} || '');
            return 'Status: collecting optional Last.fm track and artist evidence.';
        }
        return 'Status: preparing the optimizer request.';
    }
    return 'Status: native optimizer is selecting additions and searching the final route.'
        if ($job->{native_command} || '') eq 'bridge';
    return 'Status: native optimizer is searching the best route through the source tracks.';
}

sub status_detail_lines {
    my $job = shift || {};
    my $options = ref($job->{options}) eq 'HASH' ? $job->{options} : {};
    my $state = $job->{state} || 'unknown';
    my @details;

    if ($state eq 'running') {
        push @details, _running_phase_detail($job);
    } elsif ($state eq 'completed') {
        my $added = 0 + ($job->{added_track_count} || 0);
        my $final = 0 + ($job->{final_track_count} || 0);
        push @details, "Status: preview completed; final playlist has $final tracks"
            . ($added ? " with $added additions." : '.');
    } elsif ($state eq 'failed') {
        my $code = $job->{error_code} || 'UNKNOWN_FAILURE';
        my $error = $job->{error} || $job->{native_message} || 'No detail available';
        push @details, "Status: failed with $code - $error";
    } elsif ($state eq 'cancelled') {
        push @details, 'Status: preview was cancelled.';
    } else {
        push @details, 'Status: ' . ($job->{stage} || $state);
    }

    push @details, 'Source: ' . (0 + ($job->{track_count} || 0)) . ' tracks.';
    push @details, _ordering_detail($options);
    push @details, _extension_detail($options, $job);

    push @details, sprintf(
        'Repeat windows: artist %d, album %d, track %d.',
        0 + ($options->{artist_window} || 0),
        0 + ($options->{album_window} || 0),
        0 + ($options->{track_window} || 0),
    );

    if (($options->{extension_mode} || 'none') ne 'none'
        && ref($job->{candidate_inventory}) eq 'HASH') {
        my $inventory = $job->{candidate_inventory};
        push @details, sprintf(
            'Candidate library: %s; %d LMS-matched Bliss candidates, %d outside-library Bliss rows, %d excluded non-LMS rows, cache %s.',
            $inventory->{candidate_library_name} || 'All tracks',
            0 + ($inventory->{allowed_row_count} || 0),
            0 + ($inventory->{virtual_library_excluded_bliss_row_count} || 0),
            0 + ($inventory->{unmatched_row_count} || 0),
            $inventory->{cache_state} || 'unknown',
        );
    }

    if ($options->{lastfm_enabled}) {
        push @details, sprintf(
            'Last.fm evidence: %s; similar-track bounded influence %d%%, similar-artist %s %d%%.',
            $job->{lastfm_state} || 'unknown',
            0 + ($options->{lastfm_track_guidance_percent} || 0),
            ($options->{lastfm_artist_mode} || 'target_share') eq 'bounded_influence'
                ? 'bounded influence' : 'target share',
            0 + ($options->{lastfm_artist_guidance_percent} || 0),
        );
    } else {
        push @details, 'Last.fm evidence: disabled for this job.';
    }

    if (ref($job->{native_performance}) eq 'HASH') {
        my $perf = $job->{native_performance};
        push @details, sprintf(
            'Native optimizer timing: %d ms total, database cache %s.',
            0 + ($perf->{total_ms} || 0),
            $perf->{database_cache} || 'unknown',
        );
    }

    return \@details;
}

sub status_detail {
    my $lines = status_detail_lines(shift);
    return join(' ', @$lines);
}

sub _preview_workflow_total {
    my $job = shift || {};
    my $options = ref($job->{options}) eq 'HASH' ? $job->{options} : {};
    # Compact live status is shown only after a preview job exists. Earlier
    # synchronous work such as source form handling and candidate-inventory
    # lookup must not consume visible step numbers.
    return ($options->{extension_mode} || 'none') ne 'none' ? 7 : 3;
}

sub _extension_optimizer_step {
    my $job = shift || {};
    my $stage = ref($job->{native_progress}) eq 'HASH'
        ? ($job->{native_progress}->{stage} || '') : '';
    return 2 if $stage eq 'route_search';
    return 3 if $stage eq 'candidate_preparation'
        || $stage eq 'frozen_reference'
        || $stage eq 'gap_candidate_scoring'
        || $stage eq 'extension_relevance_model'
        || $stage eq 'extension_candidate_scoring'
        || $stage eq 'extension_candidate_sorting'
        || $stage eq 'extension_semantic_guidance'
        || $stage eq 'extension_selection_pool';
    return 4 if $stage eq 'bridge_selection'
        || $stage eq 'extension_membership_selection';
    return 5 if $stage eq 'extension_route_placement'
        || $stage eq 'extension_route_search';
    return 6 if $stage eq 'completed';
    return 2 if $job->{process};
    return 1;
}

sub _compact_status_step {
    my $job = shift || {};
    my $total = _preview_workflow_total($job);
    my $state = $job->{state} || '';
    return ($total, $total) if $state eq 'completed' || $state eq 'cancelled';
    return ($total, $total) if $state eq 'failed';
    if ($state eq 'running') {
        return (_extension_optimizer_step($job), $total) if $total == 7;
        return (2, $total) if $job->{process} || ref($job->{native_progress}) eq 'HASH';
        return (1, $total);
    }
    return (1, $total);
}

sub compact_status {
    my $job = shift || {};
    my $lines = status_detail_lines($job);
    my $status = @$lines ? ($lines->[0] || '') : '';
    $status =~ s/^Status:\s*//;
    $status =~ s/^native optimizer\s*-\s*//i;
    return $status if $status =~ /^\[\d+\/\d+\]\s/;
    my ($step, $total) = _compact_status_step($job);
    return "[$step/$total] $status";
}

sub duration_text {
    my $seconds = int(shift || 0);
    $seconds = 0 if $seconds < 0;
    my $hours = int($seconds / 3600);
    my $minutes = int(($seconds % 3600) / 60);
    my $secs = $seconds % 60;
    return sprintf('%02d:%02d:%02d', $hours, $minutes, $secs);
}

sub start_text {
    my $epoch = int(shift || 0);
    return '' unless $epoch;
    my ($sec, $min, $hour, $mday, $mon, $year) = localtime($epoch);
    return sprintf('%d.%d.%04d %02d:%02d:%02d',
        $mday, $mon + 1, $year + 1900, $hour, $min, $sec);
}
sub _read_progress {
    my $job = shift || {};
    my $path = $job->{progress_path} || return;
    my $payload = eval { read_file($path, binmode => ':raw') } || return;
    my $progress = eval { _json()->decode($payload) } || return;
    return unless ref($progress) eq 'HASH';
    return unless ($progress->{program} || '') eq 'bliss-playlist-optimizer';
    $job->{native_progress} = $progress;
}

sub _schedule_poll {
    my ($job, $delay) = @_;
    return unless ref($job) eq 'HASH'
        && ($job->{state} || '') eq 'running' && $job->{process};
    return if $job->{poll_scheduled};
    $job->{poll_scheduled} = 1;
    my $job_id = $job->{id};
    Slim::Utils::Timers::setTimer(
        undef, time() + ($delay || 0.5), sub {
            my $current = $jobs{$job_id} || return;
            $current->{poll_scheduled} = 0;
            _poll($job_id);
        },
    );
}

sub _deprioritize_optimizer {
    my $process = shift || return;
    return if main::ISWINDOWS || !$process->can('pid');
    my $pid = $process->pid || return;
    my $ok = eval {
        setpriority(0, $pid, 10);
        1;
    };
    main::DEBUGLOG && $log->is_debug && $log->debug(
        $ok
            ? "Native optimizer pid=$pid started with nice level 10"
            : "Could not lower native optimizer priority for pid=$pid: "
                . ($@ || $!),
    );
}

sub _background_parallel_workers {
    return $background_parallel_workers
        if defined $background_parallel_workers;
    return unless !main::ISWINDOWS && -r '/proc/cpuinfo';
    open my $cpuinfo, '<', '/proc/cpuinfo' or return;
    my $processors = 0;
    while (my $line = <$cpuinfo>) {
        $processors++ if $line =~ /^processor\s*:/;
    }
    close $cpuinfo;
    return unless $processors;
    $background_parallel_workers = $processors > 2 ? $processors - 2 : 1;
    return $background_parallel_workers;
}

sub _acquire_guidance_plan {
    my ($built, $current, $finish) = @_;
    my $request = $built->{request};
    my $artifacts = {
        candidate_identities => $request->{artifacts}{candidate_identities},
        track_identities => $request->{artifacts}{track_identities},
        provider_policies => $built->{options}{guidance_provider_policies},
    };
    my $plan = Plugins::BetterCallBliss::RequestBuilder::guidance_plan(
        $request, $built->{capability}, $artifacts);
    $built->{guidance_plan} = $plan;
    # A legacy semantic bundle has already been acquired and matched against
    # the full candidate inventory. Never run its provider twice.
    my @pending = grep {
        $_->{provider}{provider_id} ne ($built->{prepared_semantic_provider} || '')
    } @$plan;
    return $finish->() unless @pending;
    require Plugins::BetterCallBliss::GuidancePreparation;
    Plugins::BetterCallBliss::GuidancePreparation::acquire(
        \@pending,
        context => sub {
            Plugins::BetterCallBliss::RequestBuilder::provider_job_context(
                $request, $artifacts, $_[0]{policies});
        },
        acquire => \&Plugins::BetterCallBliss::GuidanceProviderDiscovery::acquire_artifacts,
        timer => sub { Slim::Utils::Timers::setTimer(undef, time() + $_[0] / 1000, $_[1]) },
        warn => sub { $log->warn($_[0]) },
        current => $current,
        finish => $finish,
    );
}

sub _prepare_guidance_request {
    my ($job, $built, $semantic_bundle, $registry) = @_;
    _write_json($job->{semantic_path}, $semantic_bundle);
    my $artifacts = {
        semantic_evidence => _artifact_descriptor($job->{semantic_path}),
        candidate_identities => $built->{request}->{artifacts}->{candidate_identities},
        track_identities => $built->{request}->{artifacts}->{track_identities},
        provider_policies => $built->{options}->{guidance_provider_policies},
        guidance_plan => $built->{guidance_plan},
        provider_artifacts => {
            lastfm => {
                lastfm_relations_artifact => {
                    kind => 'resolved-lastfm-evidence-v1',
                    %{_artifact_descriptor($job->{semantic_path})},
                },
            },
        },
        ($registry ? (guidance_lease_registry => $registry) : ()),
    };
    Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons(
        $built->{request}, $built->{capability}, $artifacts,
    );
    Plugins::BetterCallBliss::RequestBuilder::normalize_request_types(
        $built->{request},
    );
    _write_json($job->{request_path}, $built->{request});
    die 'Could not bind guidance resource leases to the optimizer request'
        unless _bind_guidance_leases($job, $registry, $artifacts->{guidance_lease_records});
    return 1;
}

sub _launch_optimizer {
    my ($job, $built, $semantic_bundle) = @_;
    my $registry = _guidance_lease_registry($optimizer_supports_v3_reader_lifecycle);
    my $launch_attempted = 0;
    my $ok = eval { _launch_optimizer_inner($job, $built, $semantic_bundle, $registry, \$launch_attempted); 1 };
    return 1 if $ok;
    my $error = $@ || 'Could not start optimizer';
    if (!$launch_attempted && $registry) {
        $job->{_guidance_unconfirmed_readers} = 1;
        $job->{_guidance_unstarted_registry} = $registry;
        _retry_unstarted_guidance($job, 10);
    }
    die $error;
}

sub _retry_unstarted_guidance {
    my ($job, $delay) = @_;
    my $registry = $job && $job->{_guidance_unstarted_registry} or return;
    my $released = eval { $registry->settle_all_unstarted };
    my $coordinator = $job->{_guidance_lease_coordinator};
    my $cleared = $released && (!$coordinator || (blessed($coordinator) && $coordinator->can('clear_unstarted_journal')
        && eval { $coordinator->clear_unstarted_journal($job->{id}) }));
    if ($released && $cleared) {
        delete @{$job}{qw(_guidance_unconfirmed_readers _guidance_lease_coordinator
            _guidance_unstarted_registry _guidance_unstarted_generation)};
        if (($job->{state} || '') ne 'running') {
            _cleanup_scan_snapshot($job);
            _remember_terminal($job);
        }
        return 1;
    }
    $delay = 10 unless defined($delay) && $delay >= 10;
    $delay = 3600 if $delay > 3600;
    my $next = $delay < 1800 ? $delay * 2 : 3600;
    my $generation = ++$job->{_guidance_unstarted_generation};
    my $history = $job_history;
    Slim::Utils::Timers::setTimer(undef, time() + $delay, sub {
        return unless $job_history && $history && $job_history eq $history
            && ($job->{_guidance_unstarted_generation} || 0) == $generation;
        _retry_unstarted_guidance($job, $next);
    });
    return 0;
}

sub _launch_optimizer_inner {
    my ($job, $built, $semantic_bundle, $registry, $launch_attempted) = @_;
    _prepare_guidance_request($job, $built, $semantic_bundle, $registry);

    open my $result_fh, '>', $job->{result_path}
        or die "Could not open optimizer result: $!";
    flock($result_fh, LOCK_EX | LOCK_NB)
        or die "Could not lock optimizer result: $!" unless main::ISWINDOWS;
    open my $stderr_fh, '>', $job->{stderr_path}
        or die "Could not open optimizer log: $!";

    my @params = (
        $optimizer_binary, $job->{native_command}, '--request',
        $job->{request_path}, '--timings', '--cache-dir', $library_cache_root,
    );
    push @params, '--trusted-request' if $optimizer_supports_trusted_request;
    push @params, '--progress', $job->{progress_path}
        if $optimizer_supports_progress && $job->{progress_path};
    my $retie_stderr = !main::ISWINDOWS && tied(*STDERR) ? 1 : 0;
    untie *STDERR if $retie_stderr;
    $job->{_history_launching} = 1;
    die 'Could not persist preview launch state' unless _remember_running($job);
    my ($process, $launch_error);
    eval {
        _with_guidance_process_environment($built, $optimizer_supports_provider_env, sub {
            $$launch_attempted = 1;
            $process = Proc::Background->new(
                {
                    die_upon_destroy => 1,
                    stdout => $result_fh,
                    stderr => $stderr_fh,
                },
                @params,
            );
        });
    };
    $launch_error = $@;
    tie *STDERR, 'Slim::Utils::Log::Trapper' if $retie_stderr;
    close $result_fh;
    close $stderr_fh;
    die "Could not start optimizer: $launch_error" if $launch_error;
    die "Could not start optimizer" unless $process;
    _deprioritize_optimizer($process);

    $job->{process} = $process;
    $job->{_history_optimizer_pid} = $process->pid if $process->can('pid');
    delete $job->{_history_launching};
    $job->{stage} = $job->{native_command} eq 'bridge'
        ? 'Optimizing and selecting additions' : 'Optimizing';
    _remember_running($job);
    _schedule_poll($job, 0.5);
}

sub _with_guidance_process_environment {
    my ($built, $supports_isolation, $launch) = @_;
    my ($environment, $private_keys) = _guidance_process_environment($built, $supports_isolation);
    local %ENV = %ENV;
    delete @ENV{@$private_keys, 'BLISS_GUIDANCE_PROVIDER_ENV_V1'};
    @ENV{keys %$environment} = values %$environment;
    return $launch->();
}

sub _guidance_process_environment {
    my ($built, $supports_isolation) = @_;
    $built ||= {};
    my %active = map { ($_->{id} || '') => 1 }
        @{$built->{request}->{guidance_addons} || []};
    my $policies = $built->{options}->{guidance_provider_policies};
    $policies = {} unless ref($policies) eq 'HASH';
    my (%environment, %private, %private_keys);
    for my $provider (@{ref($built->{capability}->{discovered_guidance_providers}) eq 'ARRAY'
        ? $built->{capability}->{discovered_guidance_providers} : []}) {
        next unless ref($provider) eq 'HASH' && $provider->{available};
        my $provider_id = $provider->{provider_id} || next;
        my $resolved = $policies->{$provider_id};
        next unless ref($resolved) eq 'HASH' && $resolved->{valid}
            && $resolved->{enabled} && ref($resolved->{effective}) eq 'HASH';
        my $native_id = $provider->{descriptor}->{native_spi}->{provider_id} || '';
        next unless $native_id && $active{$native_id};
        my $provided = Plugins::BetterCallBliss::GuidanceProviderDiscovery::process_environment(
            $provider, $resolved->{effective}, {},
        );
        my $invalid = keys(%$provided) > 64;
        for my $key (keys %$provided) {
            $private_keys{$key} = 1;
            $invalid = 1 if length($key) > 128 || uc($key) eq 'BLISS_GUIDANCE_PROVIDER_ENV_V1'
                || index($provided->{$key}, "\0") >= 0;
        }
        if (keys %$provided) {
            die 'duplicate native provider environment' if exists $private{$native_id};
            my %string_values = map { $_ => sprintf('%s', $provided->{$_}) } keys %$provided;
            $provided = \%string_values;
            my %candidate = (%private, $native_id => $provided);
            my $encoded = eval { JSON::XS->new->canonical->ascii->encode(\%candidate) };
            $invalid = 1 if keys(%candidate) > 64 || !defined($encoded) || length($encoded) > 16 * 1024;
            if ($invalid) {
                $log->warn("Guidance provider $provider_id: invalid or oversized private environment; continuing without its credentials");
                next;
            }
            $private{$native_id} = $provided;
            $log->warn("Guidance provider $provider_id: optimizer cannot isolate its private environment; continuing without its credentials")
                unless $supports_isolation;
        }
    }
    if ($supports_isolation && keys %private) {
        my $encoded = JSON::XS->new->canonical->ascii->encode(\%private);
        if (length($encoded) <= 16 * 1024) {
            $environment{BLISS_GUIDANCE_PROVIDER_ENV_V1} = $encoded;
        } else {
            $log->warn('Guidance provider environments exceed the supported size; continuing without provider credentials');
        }
    }
    if (!exists $ENV{RAYON_NUM_THREADS}) {
        my $workers = _background_parallel_workers();
        $environment{RAYON_NUM_THREADS} = $workers if $workers;
    }
    return (\%environment, [sort keys %private_keys]);
}

sub supports_optimizer_provider_environment {
    my $bytes = shift;
    return 0 unless defined($bytes) && !ref($bytes);
    my $metadata = eval { JSON::PP->new->decode($bytes) };
    return 0 unless ref($metadata) eq 'HASH'
        && defined($metadata->{program}) && !ref($metadata->{program})
        && $metadata->{program} eq 'bliss-playlist-optimizer';
    my $flag = $metadata->{guidance_provider_env_v1};
    return JSON::PP::is_bool($flag) && $flag ? 1 : 0;
}

sub _track_label {
    my $track = shift;
    return 'Unknown track' unless $track;
    my $artist = eval { $track->artistName } || 'Unknown Artist';
    my $title = eval { $track->title } || eval { $track->path } || 'Unknown Title';
    return "$artist - $title";
}

sub _valid_preview_job_id {
    my $job_id = shift;
    return defined $job_id
        && $job_id =~ /\Apreview-\d+-[A-Za-z0-9_-]+\z/;
}

sub _new_job_context {
    my $requested_job_id = shift;
    my $job_id;
    if (_valid_preview_job_id($requested_job_id) && !$jobs{$requested_job_id}) {
        $job_id = $requested_job_id;
    } else {
        $job_id = sprintf('preview-%d-%04d', int(time()), ++$serial);
    }
    my $dir = $job_root . '/' . $job_id;
    make_path($dir);
    return ($job_id, $dir, $dir . '/semantic-evidence.json');
}

sub _resolve_guidance_and_launch {
    my ($job_id, $built, $bundle, $candidate_inventory) = @_;
    my $job = $jobs{$job_id} || return;
    return unless ($job->{state} || '') eq 'running';
    $job->{stage} = 'Matching Last.fm guidance to candidate library'
        if ($job->{lastfm_state} || '') =~ /^(?:preparing|fresh|partial)$/
            && $built->{options}->{extension_mode} ne 'none';
    Plugins::BetterCallBliss::CandidateGuidance::resolve_async(
        $bundle, $candidate_inventory, {
            job_id => $job_id,
            should_continue => sub {
                my $current = $jobs{$job_id};
                return $current && ($current->{state} || '') eq 'running';
            },
        },
        sub {
            my ($resolved_bundle, $guidance_stats, $error) = @_;
            my $current = $jobs{$job_id} || return;
            return unless ($current->{state} || '') eq 'running';
            if ($error || !$resolved_bundle) {
                _fail_deferred_route_job(
                    $job_id,
                    $error || 'Could not match guidance to the candidate library',
                    'CANDIDATE_GUIDANCE_FAILED',
                );
                return;
            }
            $current->{candidate_guidance} = $guidance_stats;
            my $is_current = sub {
                return $jobs{$job_id} && $jobs{$job_id} == $current && ($current->{state} || '') eq 'running';
            };
            _history_busy_begin($current);
            my $finished;
            my $finish = sub {
                my $preparation_error = shift;
                return if $finished++;
                _history_busy_end($current);
                return unless $is_current->();
                my $launch_ok = eval {
                    die $preparation_error if $preparation_error;
                    Plugins::BetterCallBliss::ScanJobBinding::validate_scan_state(
                        $current, eval { Slim::Music::Import->stillScanning() } || 0,
                        eval { Slim::Music::Import->lastScanTime() });
                    _launch_optimizer($current, $built, $resolved_bundle);
                    1;
                };
                unless ($launch_ok) {
                    my $error = $@ || 'Could not prepare optimizer request';
                    _fail_deferred_route_job($job_id, $error,
                        $error =~ /^LIBRARY_SCAN_STARTED:/ ? 'LIBRARY_SCAN_STARTED' : 'OPTIMIZER_LAUNCH_FAILED');
                }
            };
            eval { _acquire_guidance_plan($built, $is_current, $finish); 1 }
                or $finish->($@ || 'Could not prepare guidance');
        },
    );
}

sub _active_lastfm_provider {
    my $built = shift || {};
    return unless ($built->{options}->{extension_mode} || '') ne 'none';
    my $policies = $built->{options}->{guidance_provider_policies};
    $policies = {} unless ref($policies) eq 'HASH';
    for my $provider (@{ref($built->{capability}->{discovered_guidance_providers}) eq 'ARRAY'
        ? $built->{capability}->{discovered_guidance_providers} : []}) {
        next unless ref($provider) eq 'HASH' && $provider->{available};
        next unless ($provider->{provider_id} || '') eq 'lastfm';
        my $policy = $policies->{lastfm};
        next unless ref($policy) eq 'HASH' && $policy->{valid} && $policy->{enabled}
            && ref($policy->{effective}) eq 'HASH';
        my $effective = $policy->{effective};
        next unless ($effective->{lastfm_track_influence} || 0)
            || ($effective->{lastfm_artist_level} || 0);
        return ($provider, $effective);
    }
    return;
}

sub _empty_semantic_bundle {
    my ($state, $error_code) = @_;
    return {
        schema_version => 1,
        frozen_at => '1970-01-01T00:00:00Z',
        providers => [{
            provider => 'last.fm',
            dataset_or_algorithm => 'Bliss Guidance: Last.fm',
            state => $state || 'disabled',
            request_count => 0,
            failure_count => $state && $state eq 'failed' ? 1 : 0,
            error_codes => $error_code ? [$error_code] : [],
        }],
        edges => [],
    };
}

sub _read_provider_semantic_bundle {
    my $artifact = shift || {};
    return unless ref($artifact) eq 'HASH'
        && ($artifact->{kind} || '') eq 'semantic-evidence-v1'
        && $artifact->{path};
    my $bytes = eval { read_file($artifact->{path}, binmode => ':raw') };
    return unless defined $bytes;
    my $bundle = eval { _json()->decode($bytes) };
    return ref($bundle) eq 'HASH' ? $bundle : undef;
}

sub _start_scan_snapshot_phase {
    my ($job_id, $dir, $semantic_path, $built, $fields, $lyrion_path) = @_;
    my $job = $jobs{$job_id} || return;
    return unless ($job->{state} || '') eq 'running';
    my $process = eval {
        my $bundle = Plugins::BetterCallBliss::CandidateInventory::_register_shared_bundle();
        local @INC = (File::Spec->catdir($bundle, 'lib'), @INC);
        require Plugins::BetterCallBliss::ScanSnapshotProcess;
        Plugins::BetterCallBliss::ScanSnapshotProcess->start(
            parent_dir => $dir, lyrion_path => $lyrion_path,
            bliss_path => $built->{capability}->{database},
        );
    };
    unless ($process) {
        _fail_deferred_route_job($job_id, $@ || 'Could not start database snapshots', 'SNAPSHOT_PREPARATION_FAILED');
        return;
    }
    $job->{stage} = 'Capturing library database snapshots';
    $job->{_scan_snapshot_process} = $process;
    my $snapshot_pid = $process->can('pid') ? $process->pid : undef;
    $job->{_history_optimizer_pid} = $snapshot_pid
        if defined($snapshot_pid) && "$snapshot_pid" =~ /\A[1-9]\d*\z/;
    _history_busy_begin($job);
    my $check;
    $check = sub {
        my $status = $process->poll;
        if (($status->{state} || '') eq 'running') {
            Slim::Utils::Timers::setTimer(undef, time() + 0.25, $check);
            return;
        }
        my $current = $jobs{$job_id};
        if (!$current || ($current->{state} || '') ne 'running' || ($status->{state} || '') ne 'completed') {
            eval { $process->cleanup; 1 } or $log->warn('Could not clean up job database snapshots: ' . ($@ || 'unknown error'));
            delete $job->{_scan_snapshot_process};
            _history_busy_end($job);
            _fail_deferred_route_job($job_id, $status->{error} || 'Database snapshot preparation failed', 'SNAPSHOT_PREPARATION_FAILED')
                if $current && ($current->{state} || '') eq 'running';
            $check = undef;
            return;
        }
        _history_busy_end($job);
        my %next_fields = (%{$fields || {}}, scan_snapshot => $status, scan_snapshot_process => $process);
        my $ok = eval { _start_preview_from_built($job_id, $dir, $semantic_path, $built, \%next_fields); 1 };
        _fail_deferred_route_job($job_id, $@ || 'Could not prepare snapshot preview', 'SNAPSHOT_PREPARATION_FAILED') unless $ok;
        $check = undef;
    };
    Slim::Utils::Timers::setTimer(undef, time() + 0.25, $check);
    return $job;
}

sub _start_preview_from_built {
    my ($job_id, $dir, $semantic_path, $built, $fields) = @_;
    $fields ||= {};
    my $needs_scan_snapshot = ($fields->{prepare_scan_snapshot} || Slim::Music::Import->stillScanning())
        && ref($fields->{scan_snapshot}) ne 'HASH';
    if ($needs_scan_snapshot) {
        my %snapshot_fields = %$fields;
        delete $snapshot_fields{prepared_candidate_inventory};
        $snapshot_fields{prepare_scan_snapshot} = 1;
        $fields = \%snapshot_fields;
    }
    if (ref($fields->{scan_snapshot}) eq 'HASH' && !$built->{live_database_path}) {
        $built = Plugins::BetterCallBliss::ScanJobBinding::bind($built, $fields->{scan_snapshot});
    }
    my $existing_job = $jobs{$job_id};
    return $existing_job
        if $existing_job && ($existing_job->{state} || '') ne 'running';
    my $started_at = $existing_job && $existing_job->{started_at}
        ? $existing_job->{started_at} : time();
    my $native_command = $built->{options}->{extension_mode} ne 'none'
        ? 'bridge' : 'route';
    my $database_identity = _file_identity($built->{capability}->{database});
    die "Could not stat bliss.db" unless $database_identity;
    $built->{request}->{artifacts}->{database}->{cache_identity}
        = $database_identity;
    my $candidate_inventory = $fields->{prepared_candidate_inventory};
    my $request_path = $dir . '/request.json';
    my $result_path = $dir . '/result.json';
    my $stderr_path = $dir . '/stderr.log';
    my $progress_path = $dir . '/progress.json';
    my ($lastfm_provider, $lastfm_policy) = _active_lastfm_provider($built);
    my $lastfm_applies = $lastfm_provider ? 1 : 0;
    my $lastfm_source_tracks = [
        @{$built->{request}->{history_tracks} || []},
        @{$built->{request}->{source_tracks}},
    ];
    if (ref($fields->{lastfm_source_track_ids}) eq 'ARRAY') {
        my %track_for = map { $_->{id} => $_ } @$lastfm_source_tracks;
        $lastfm_source_tracks = [
            map { $track_for{$_} }
            grep { exists $track_for{$_} } @{$fields->{lastfm_source_track_ids}}
        ];
    } else {
        my $lastfm_source_count = 0 + ($fields->{lastfm_source_track_count} || 0);
        if ($lastfm_source_count > 0
            && $lastfm_source_count < @{$lastfm_source_tracks}) {
            my $first = @{$lastfm_source_tracks} - $lastfm_source_count;
            $lastfm_source_tracks = [
                @{$lastfm_source_tracks}[$first .. $#{$lastfm_source_tracks}]
            ];
        }
    }

    my $playlist_title = defined $fields->{playlist_title}
        ? $fields->{playlist_title}
        : _playlist_title($built->{playlist});
    $jobs{$job_id} = {
        id => $job_id,
        state => 'running',
        stage => $native_command eq 'bridge'
            ? 'Preparing candidate library' : 'Preparing request',
        started_at => $started_at,
        playlist_id => 0 + ($fields->{playlist_id} || 0),
        playlist_title => $playlist_title,
        track_count => scalar @{$built->{request}->{source_tracks}},
        source_track_ids => [
            map { $_->{id} } @{$built->{request}->{source_tracks}}
        ],
        history_track_ids => $built->{history_track_ids} || [],
        labels => $built->{labels},
        original_positions => $built->{original_positions},
        track_urls => $built->{track_urls},
        capability => $built->{capability},
        options => $built->{options},
        lastfm_state => $lastfm_applies ? 'preparing'
            : ($built->{options}->{lastfm_enabled} ? 'not_applicable' : 'disabled'),
        lastfm_native_provider_id => $lastfm_applies
            && ref($lastfm_provider->{descriptor}) eq 'HASH'
            && ref($lastfm_provider->{descriptor}->{native_spi}) eq 'HASH'
            ? ($lastfm_provider->{descriptor}->{native_spi}->{provider_id} || '')
            : '',
        restart_count => $built->{request}->{route}->{search}->{restart_count},
        native_command => $native_command,
        scan_generation => scalar(eval { Slim::Music::Import->lastScanTime() }),
        database_identity => $database_identity,
        defined($built->{live_database_path}) ? (live_database_path => $built->{live_database_path}) : (),
        candidate_inventory => $candidate_inventory
            ? $candidate_inventory->{status} : undef,
        semantic_path => $semantic_path,
        request_path => $request_path,
        result_path => $result_path,
        stderr_path => $stderr_path,
        progress_path => $progress_path,
    };
    $jobs{$job_id}->{_scan_snapshot_process} = $fields->{scan_snapshot_process}
        if $fields->{scan_snapshot_process};
    for my $key (qw(
        route_to_track quick_route auto_apply route_output_skip_source_count
        route_output_skip_suffix_count route_player_id
        route_source route_target_track_id route_start_track_id
        route_target_track_ids route_target_album_id route_target_album_track_count
        route_target_label route_start_label route_start_url
        route_rejoin_track_id route_rejoin_label route_rejoin_url
        route_source_context_count
        source_mode source_player_id source_player_name source_queue_scope
        source_queue_count source_queue_current_index source_queue_active
        source_queue_start_index source_queue_track_urls source_queue_current_url
    )) {
        $jobs{$job_id}->{$key} = $fields->{$key} if exists $fields->{$key};
    }
    _remember_running($jobs{$job_id});
    if (delete $pre_start_cancels{$job_id}) {
        _mark_cancelled($jobs{$job_id});
        $log->info("job=$job_id stage=Cancelled pre_start=1");
        return $jobs{$job_id};
    }

    my $effective = $built->{options};
    if (($effective->{ordering_policy} || '') eq 'preserve_order'
        && ($effective->{extension_mode} || '') eq 'automatic') {
        my $conflict =
            Plugins::BetterCallBliss::RepeatConflicts::first_preserved_order_conflict(
                $built->{request}->{source_tracks},
                $effective->{artist_window},
                $effective->{album_window},
                $effective->{artist_repeat_mode},
            );
        if ($conflict) {
            _fail_deferred_route_job(
                $job_id,
                Plugins::BetterCallBliss::RepeatConflicts::preserved_order_conflict_message(
                    $conflict,
                ),
                'PRESERVED_ANCHOR_REPEAT_CONFLICT',
            );
            return $jobs{$job_id};
        }
    }

    if (($effective->{extension_mode} || '') eq 'destination_route') {
        my $request = $built->{request};
        my $windows = $request->{repeat_windows} || {};
        my $route = $request->{route} || {};
        my $tracks = $request->{source_tracks} || [];
        my ($start_index) = grep { ($tracks->[$_]->{id} || '') eq ($route->{start_track_id} || '') } 0 .. $#$tracks;
        my $minimum = 0;
        if (defined $start_index && $start_index < $#$tracks) {
            my @history = (@{$request->{history_tracks} || []}, @$tracks[0 .. $start_index - 1]);
            my @anchors = @$tracks[$start_index .. $#$tracks];
            $minimum = Plugins::BetterCallBliss::RepeatConflicts::destination_minimum_intermediates(
                \@history, \@anchors, $route->{rejoin_track_id} ? 1 : 0,
                $windows->{artist} || 0, $windows->{album} || 0, $windows->{track} || 0,
                $windows->{artist_identity_mode},
            );
        }
        my $extension = $request->{extension} || {};
        my $budget = ($extension->{destination_mode} || '') eq 'exact'
            ? ($extension->{additional_track_count} || 0)
            : ($extension->{max_added_tracks} || 0);
        if ($minimum > $budget) {
            _fail_deferred_route_job($job_id,
                Slim::Utils::Strings::string(
                    'PLUGIN_BETTERCALLBLISS_DESTINATION_REPEAT_BUDGET',
                    $minimum, $budget,
                ),
                'DESTINATION_ROUTE_BUDGET_UNSATISFIABLE');
            return $jobs{$job_id};
        }
    }

    my $repeat_extension = $effective->{extension_mode} || '';
    if (($repeat_extension eq 'fixed_gap_count' || $repeat_extension eq 'exact_count'
            || $repeat_extension eq 'target_count' || $repeat_extension eq 'double_count')
        && ($effective->{ordering_policy} || '') eq 'preserve_order') {
        my $request = $built->{request};
        my $windows = $request->{repeat_windows} || {};
        my $conflict = Plugins::BetterCallBliss::RepeatConflicts::fixed_gap_repeat_conflict(
            $request->{source_tracks}, $repeat_extension eq 'fixed_gap_count'
                ? $request->{extension}->{tracks_per_gap}
                : ($request->{extension}->{max_tracks_per_gap} || 1),
            $windows->{artist} || 0, $windows->{album} || 0, $windows->{track} || 0,
            $windows->{artist_identity_mode},
        );
        if ($conflict) {
            _fail_deferred_route_job($job_id, Slim::Utils::Strings::string(
                $repeat_extension eq 'fixed_gap_count'
                    ? 'PLUGIN_BETTERCALLBLISS_FIXED_GAP_REPEAT_CONFLICT'
                    : 'PLUGIN_BETTERCALLBLISS_EXACT_GAP_REPEAT_CONFLICT',
                $conflict->{left}, $conflict->{right},
                Slim::Utils::Strings::string('PLUGIN_BETTERCALLBLISS_REPEAT_KIND_' . uc($conflict->{kind})),
                $conflict->{distance}, $conflict->{window},
            ), $repeat_extension eq 'fixed_gap_count'
                ? 'FIXED_GAP_SOURCE_REPEAT_CONFLICT'
                : 'EXACT_COUNT_SOURCE_REPEAT_CONFLICT');
            return $jobs{$job_id};
        }
    }

    if ($needs_scan_snapshot) {
        my $lyrion_path = Plugins::BetterCallBliss::CandidateInventory::_lms_database_path();
        return _start_scan_snapshot_phase($job_id, $dir, $semantic_path, $built, $fields, $lyrion_path);
    }

    if ($native_command eq 'bridge') {
        $jobs{$job_id}->{stage} = 'Capturing candidate library';
        if (!$candidate_inventory) {
            my %continued_fields = %$fields;
            my $preparing_job = $jobs{$job_id};
            _history_busy_begin($preparing_job);
            my $preparation_finished = 0;
            my $finish_preparation = sub {
                return if $preparation_finished++;
                delete $preparing_job->{_scan_inventory_task};
                _history_busy_end($preparing_job);
            };
            my $prepare_ok = eval {
                my $prepare = ref($fields->{scan_snapshot}) eq 'HASH'
                    ? \&Plugins::BetterCallBliss::CandidateInventory::prepare_snapshots_async
                    : \&Plugins::BetterCallBliss::CandidateInventory::prepare_async;
                my @snapshot_args = ref($fields->{scan_snapshot}) eq 'HASH'
                    ? ($fields->{scan_snapshot}->{snapshots}->{lyrion}, $fields->{scan_snapshot}->{directory}) : ();
                my $handle = $prepare->(
                    $built->{capability}, $database_identity,
                    $built->{candidate_library}, @snapshot_args,
                    sub {
                        my $prepared = shift;
                        $finish_preparation->();
                        my $job = $jobs{$job_id};
                        return unless $job
                            && ($job->{state} || '') eq 'running';
                        $continued_fields{prepared_candidate_inventory}
                            = $prepared;
                        _start_preview_from_built(
                            $job_id, $dir, $semantic_path, $built,
                            \%continued_fields,
                        );
                    },
                    sub {
                        my $message = shift
                            || 'Could not capture candidate library';
                        $finish_preparation->();
                        _fail_deferred_route_job(
                            $job_id, $message,
                            'CANDIDATE_LIBRARY_FAILED',
                        );
                    },
                    sub {
                        my $message = shift || return;
                        my $job = $jobs{$job_id};
                        $job->{stage} = $message
                            if $job && ($job->{state} || '') eq 'running';
                    },
                    (ref($fields->{scan_snapshot}) eq 'HASH' ? (sub {
                        my $pid = shift;
                        my $job = $jobs{$job_id} || return;
                        return unless ($job->{state} || '') eq 'running';
                        $job->{_history_optimizer_pid} = $pid;
                        _remember_running($job);
                    }) : ()),
                );
                $preparing_job->{_scan_inventory_task} = $handle
                    if ref($fields->{scan_snapshot}) eq 'HASH' && !$preparation_finished && $handle;
                1;
            };
            $finish_preparation->() unless $prepare_ok;
            _fail_deferred_route_job(
                $job_id, $@ || 'Could not start candidate-library worker',
                'CANDIDATE_LIBRARY_FAILED',
            ) unless $prepare_ok;
            return $jobs{$job_id};
        }
        my $candidate_ok = eval {
            $built->{request}->{artifacts}->{local_candidate_inventory}
                = $candidate_inventory->{artifact};
            $built->{request}->{artifacts}->{candidate_identities}
                = $candidate_inventory->{identity_artifact};
            $built->{request}->{artifacts}->{track_identities}
                = $candidate_inventory->{track_identity_artifact};
            $jobs{$job_id}->{candidate_inventory}
                = $candidate_inventory->{status};
            1;
        };
        unless ($candidate_ok) {
            my $message = $@ || 'Could not capture candidate library';
            $message =~ s/\s+/ /g;
            my $job = $jobs{$job_id};
            $job->{state} = 'failed';
            $job->{stage} = 'Failed';
            $job->{finished_at} = time();
            $job->{error_code} = 'CANDIDATE_LIBRARY_FAILED';
            $job->{error} = substr($message, 0, 400);
            $job->{native_message} = $job->{error};
            $log->error(
                "job=$job_id stage=Failed code=CANDIDATE_LIBRARY_FAILED"
                . " message=$job->{error}"
            );
            Plugins::BetterCallBliss::UserNotification::route_failure(
                $job, $job->{error},
            );
            _remember_terminal($job);
            return $job;
        }
        return $jobs{$job_id}
            unless ($jobs{$job_id}->{state} || '') eq 'running';
    }
    $jobs{$job_id}->{stage} = $lastfm_applies
        ? 'Preparing Last.fm track and artist evidence' : 'Preparing request';
    my $initial_stage = $jobs{$job_id}->{stage};
    my $source_log = $fields->{source_log} || ('playlist_id=' . ($fields->{playlist_id} || 0));
    if (main::INFOLOG) {
        $log->info("job=$job_id $_")
            for @{Plugins::BetterCallBliss::LogDiagnostics::start_info_lines(
                $jobs{$job_id},
            )};
    }
    $log->info(
        "job=$job_id stage=$initial_stage $source_log"
        . " ordering=$effective->{ordering_policy}"
        . " extension=$effective->{extension_mode}"
        . " algorithm=$effective->{algorithm}"
        . " seed_limit=$effective->{seed_limit}"
        . " learned_percent=$effective->{learned_percent}"
        . " matrix_provider=" . ($built->{capability}->{matrix_provider} || 'none')
        . " repeat_artist=$effective->{artist_window}"
        . " repeat_album=$effective->{album_window}"
        . " repeat_track=$effective->{track_window}"
        . " restarts=$effective->{restart_count}"
        . " variation=$effective->{variation_percent}"
        . ' playcount_influence=' . ($effective->{extension_mode} ne 'none'
            ? $effective->{playcount_influence} : 0)
        . ' last_played_influence=' . ($effective->{extension_mode} ne 'none'
            ? $effective->{last_played_influence} : 0)
        . ' last_played_horizon_days=' . ($effective->{extension_mode} ne 'none'
            ? $effective->{last_played_horizon_days} : 0)
        . ' library_age_influence=' . ($effective->{extension_mode} ne 'none'
            ? $effective->{library_age_influence} : 0)
        . ' library_age_horizon_days=' . ($effective->{extension_mode} ne 'none'
            ? $effective->{library_age_horizon_days} : 0)
        . ' guidance_as_of_unix_seconds=' . ($effective->{extension_mode} ne 'none'
            ? $effective->{guidance_as_of_unix_seconds} : 0)
        . " generation_seed=$effective->{generation_seed}"
        . ($effective->{extension_mode} eq 'destination_route'
            ? " search_effort=$effective->{route_search_effort}"
                . " route_length_policy=$effective->{route_length_policy}"
                . " route_direct_caution=$effective->{route_direct_caution}"
                . " history_tracks=" . scalar(@{$built->{request}->{history_tracks} || []})
                . " route_min_intermediates=$effective->{route_min_intermediates}"
                . " route_max_intermediates=$effective->{route_max_intermediates}"
                . " route_exact_intermediates=$effective->{route_exact_intermediates}"
            : '')
        . " lastfm=" . ($effective->{lastfm_enabled} ? 'enabled' : 'disabled')
        . " lastfm_track_guidance=$effective->{lastfm_track_guidance_percent}"
        . " lastfm_artist_guidance=$effective->{lastfm_artist_guidance_percent}"
        . " lastfm_artist_mode=$effective->{lastfm_artist_mode}"
        . ' filter_genres=' . ($built->{capability}->{filter_genres} ? 1 : 0)
        . ' filter_xmas=' . ($built->{capability}->{filter_xmas} ? 1 : 0)
        . ' exclude_christmas=' . ($built->{capability}->{exclude_christmas} ? 1 : 0)
        . ' genre_groups=' . scalar(@{$built->{capability}->{genre_groups} || []})
        . ' match_all_genres=' . ($built->{capability}->{match_all_genres} ? 1 : 0)
        . ' use_track_genre=' . ($built->{capability}->{use_track_genre} ? 1 : 0)
        . ($effective->{extension_mode} ne 'none'
            ? ' shortlist_limit='
                . $built->{request}->{extension}->{shortlist_limit}
                . ' local_candidates='
                . $candidate_inventory->{status}->{allowed_row_count}
                . ' non_lms_bliss_rows='
                . $candidate_inventory->{status}->{unmatched_row_count}
                . ' inventory_cache='
                . $candidate_inventory->{status}->{cache_state}
                . ' candidate_library_id='
                . (length($candidate_inventory->{status}->{candidate_library_id} || '')
                    ? $candidate_inventory->{status}->{candidate_library_id} : 'all')
                . ' candidate_library_name="'
                . ($candidate_inventory->{status}->{candidate_library_name} || 'All tracks')
                . '" virtual_library_excluded_bliss='
                . ($candidate_inventory->{status}
                    ->{virtual_library_excluded_bliss_row_count} || 0)
            : '')
        . ($effective->{extension_mode} eq 'automatic'
            ? " max_added=$effective->{max_added_tracks}"
                . " trigger_percent=$effective->{trigger_percent}"
                . " gap_context=$effective->{gap_context_mode}"
            : '')
        . (($effective->{extension_mode} eq 'fixed_source_extension'
                || $effective->{extension_mode} eq 'target_count'
                || $effective->{extension_mode} eq 'double_count')
                && ($effective->{addition_amount_mode} || '') ne 'target_duration'
            ? " target_tracks=$effective->{target_track_count}"
            : '')
        . (($effective->{addition_amount_mode} || '') eq 'target_duration'
            ? ' duration_target_minutes=' . $effective->{target_duration_minutes}
                . ' duration_tolerance_below_percent=' . $effective->{duration_tolerance_below_percent}
                . ' duration_tolerance_above_percent=' . $effective->{duration_tolerance_above_percent}
            : '')
        . ($effective->{extension_mode} eq 'fixed_gap_count'
            ? " tracks_per_gap=$effective->{tracks_per_gap}"
                . " derived_additions=$effective->{additional_track_count}"
                . " gap_context=$effective->{gap_context_mode}"
            : '')
        . ($effective->{extension_mode} eq 'repeat_window_repair'
            ? " repeat_window_repair_max_added=$effective->{max_added_tracks}"
                . " gap_context=$effective->{gap_context_mode}"
            : '')
        . " output_mode=$effective->{output_mode}"
        . ($effective->{output_mode} eq 'player_queue'
            ? " queue_player=$effective->{queue_player_id}"
                . " queue_action=$effective->{queue_action}"
                . " queue_start=$effective->{queue_start_playback}"
            : '')
    );
    $log->info(
        'job=' . $job_id
        . ' exact_count_requested=' . $effective->{additional_track_count}
        . ' max_tracks_per_gap=1 endpoints='
        . ($built->{request}->{extension}->{allow_opening_track}
            || $built->{request}->{extension}->{allow_closing_track}
            ? 'enabled' : 'disabled')
    ) if $effective->{extension_mode} eq 'exact_count'
        || $effective->{extension_mode} eq 'target_count'
        || $effective->{extension_mode} eq 'double_count';
    if (main::DEBUGLOG && $log->is_debug) {
        my $capability = $built->{capability};
        $log->debug(
            "job=$job_id request tracks=" . scalar(@{$built->{request}->{source_tracks}})
            . " history_tracks=" . scalar(@{$built->{request}->{history_tracks} || []})
            . " command=$native_command"
            . " ordering=$effective->{ordering_policy}"
            . " extension=$effective->{extension_mode}"
            . " algorithm=$effective->{algorithm}"
            . " seed_limit=$effective->{seed_limit}"
            . " learned_percent=$effective->{learned_percent}"
            . " matrix=" . ($capability->{matrix_available} ? 'present' : 'absent')
            . " matrix_provider=" . ($capability->{matrix_provider} || 'none')
            . " repeat_artist=$effective->{artist_window}"
            . " repeat_album=$effective->{album_window}"
            . " repeat_track=$effective->{track_window}"
            . ' playcount_influence=' . ($effective->{extension_mode} ne 'none'
                ? $effective->{playcount_influence} : 0)
            . ' last_played_influence=' . ($effective->{extension_mode} ne 'none'
                ? $effective->{last_played_influence} : 0)
            . ' last_played_horizon_days=' . ($effective->{extension_mode} ne 'none'
                ? $effective->{last_played_horizon_days} : 0)
            . ' library_age_influence=' . ($effective->{extension_mode} ne 'none'
                ? $effective->{library_age_influence} : 0)
            . ' library_age_horizon_days=' . ($effective->{extension_mode} ne 'none'
                ? $effective->{library_age_horizon_days} : 0)
            . ' guidance_as_of_unix_seconds=' . ($effective->{extension_mode} ne 'none'
                ? $effective->{guidance_as_of_unix_seconds} : 0)
            . " lastfm_artist_mode=$effective->{lastfm_artist_mode}"
            . " output_mode=$effective->{output_mode}"
        );
    }
    my $acquiring_job = $jobs{$job_id};
    _history_busy_begin($acquiring_job);
    my $acquisition_finished = 0;
    my $on_prepared = sub {
        my $acquisition = shift || {};
        return if $acquisition_finished++;
        _history_busy_end($acquiring_job);
        my $job = $jobs{$job_id} || return;
        return unless ($job->{state} || '') eq 'running';
        my $source = $lastfm_applies ? ($lastfm_policy->{source} || '') : '';
        my $bundle = _empty_semantic_bundle(
            $lastfm_applies
                ? ($acquisition->{available} ? 'direct' : 'failed')
                : 'disabled',
            $lastfm_applies && !$acquisition->{available}
                ? 'EVIDENCE_PREPARATION_FAILED' : undef,
        );
        if ($acquisition->{available} && $source eq 'lastmix') {
            my ($artifact) = grep {
                ref($_) eq 'HASH' && ($_->{kind} || '') eq 'semantic-evidence-v1'
            } @{$acquisition->{artifacts} || []};
            $bundle = _read_provider_semantic_bundle($artifact)
                || _empty_semantic_bundle('failed', 'EVIDENCE_ARTIFACT_INVALID');
        } elsif ($acquisition->{available} && $lastfm_applies) {
            $bundle =
                Plugins::BetterCallBliss::CandidateGuidance::native_provider_semantic_bundle();
        }
        if (!$acquisition->{available} || $source eq 'lastmix') {
            my $provider_state = ref($bundle->{providers}) eq 'ARRAY'
                ? $bundle->{providers}->[0] : undef;
            $job->{lastfm_state} = ref($provider_state) eq 'HASH'
                ? ($provider_state->{state} || 'failed') : 'failed';
        }
        if (!$acquisition->{available}) {
            $log->warn(
                "job=$job_id Last.fm provider acquisition failed; falling back to Bliss: "
                . substr($acquisition->{diagnostic} || 'unknown provider failure', 0, 400)
            );
        }
        my $launch_ok = eval {
            _resolve_guidance_and_launch(
                $job_id, $built, $bundle, $candidate_inventory,
            );
            1;
        };
        _fail_deferred_route_job(
            $job_id, $@ || 'Could not prepare optimizer request',
            'OPTIMIZER_LAUNCH_FAILED',
        ) unless $launch_ok;
    };
    my $prepare_ok = eval {
        if ($lastfm_applies) {
            $built->{prepared_semantic_provider} = $lastfm_provider->{provider_id};
            Plugins::BetterCallBliss::GuidanceProviderDiscovery::acquire_artifacts(
                $lastfm_provider, $lastfm_policy, {
                    source_tracks => $lastfm_source_tracks,
                    artifact_path => $dir . '/lastfm-raw-evidence.json',
                },
                $on_prepared,
            );
        } else {
            $on_prepared->({ available => 1, artifacts => [], diagnostic => '' });
        }
        1;
    };
    unless ($prepare_ok) {
        my $message = $@ || 'Could not start Last.fm provider acquisition';
        $message =~ s/\s+/ /g;
        $on_prepared->({ available => 0, artifacts => [], diagnostic => $message });
    }
    return $jobs{$job_id};
}

sub _fail_deferred_route_job {
    my ($job_id, $message, $code) = @_;
    my $job = $jobs{$job_id} || return;
    return unless ($job->{state} || '') eq 'running';
    $message ||= 'Could not start Bliss me there';
    $message =~ s/\s+at\s+\S+\s+line\s+\d+\.?\s*$//;
    $message =~ s/\s+/ /g;
    $job->{state} = 'failed';
    $job->{stage} = 'Failed';
    $job->{finished_at} = time();
    $job->{error_code} = $code || 'ROUTE_START_FAILED';
    $job->{error} = substr($message, 0, 400);
    $job->{native_message} = $job->{error};
    _cleanup_scan_snapshot($job) unless $job->{_history_busy};
    $log->error(
        "job=$job_id stage=Failed code=$job->{error_code}"
        . " message=$job->{error}"
    );
    Plugins::BetterCallBliss::UserNotification::route_failure(
        $job, $job->{error},
    );
    _remember_terminal($job);
}

sub _create_deferred_sequence_job {
    my ($job_id, $title, $track_count, $options, $fields) = @_;
    $options ||= {};
    $options->{guidance_as_of_unix_seconds} = int(time())
        unless defined $options->{guidance_as_of_unix_seconds};
    $fields ||= {};
    my %display_options = %$options;
    $display_options{ordering_policy} ||= 'optimize_order';
    $display_options{extension_mode} ||= 'none';
    $display_options{addition_purpose} ||= $display_options{extension_mode};
    $jobs{$job_id} = {
        id => $job_id,
        state => 'running',
        stage => 'Preparing source and candidate library',
        started_at => time(),
        playlist_id => 0 + ($fields->{playlist_id} || 0),
        playlist_title => $title,
        track_count => 0 + ($track_count || 0),
        source_track_ids => [],
        history_track_ids => [],
        labels => {},
        original_positions => {},
        track_urls => {},
        capability => {},
        options => \%display_options,
        lastfm_state => $display_options{lastfm_enabled}
            ? 'preparing' : 'disabled',
        native_command => $display_options{extension_mode} ne 'none'
            ? 'bridge' : 'route',
        %$fields,
    };
    _remember_running($jobs{$job_id});
    return $jobs{$job_id};
}

sub start_reorder_preview {
    my ($playlist_id, $options) = @_;
    $options ||= {};
    die "Optimizer binary is unavailable"
        unless $optimizer_binary && -x $optimizer_binary;

    my $playlist = Slim::Schema->find('Playlist', $playlist_id);
    die "Saved playlist not found" unless $playlist && $playlist->can('tracks');
    my $track_count = eval { $playlist->tracks->count } || 0;
    die "At least two local tracks are required" unless $track_count >= 2;
    my ($job_id, $dir, $semantic_path) =
        _new_job_context($options->{preview_job_id});
    my $job = _create_deferred_sequence_job(
        $job_id, _playlist_title($playlist), $track_count, $options,
        {playlist_id => 0 + $playlist_id, source_mode => 'saved_playlist'},
    );
    _defer_web_preparation(
        sub {
            my $current = $jobs{$job_id};
            return unless $current && ($current->{state} || '') eq 'running';
            my $ok = eval {
                my $built =
                    Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
                        $playlist_id, $job_id, $semantic_path, $options,
                    );
                _start_preview_from_built(
                    $job_id, $dir, $semantic_path, $built,
                    {playlist_id => 0 + $playlist_id},
                );
                1;
            };
            _fail_deferred_route_job($job_id, $@, 'PREVIEW_START_FAILED')
                unless $ok;
        },
    );
    return $job;
}

sub start_queue_preview {
    my ($player_id, $scope, $options) = @_;
    $options ||= {};
    die "Optimizer binary is unavailable"
        unless $optimizer_binary && -x $optimizer_binary;

    my $client = Slim::Player::Client::getClient($player_id);
    die "The selected player is no longer connected" unless blessed($client);
    $client = $client->master if $client->can('master');
    my $track_count = eval { Slim::Player::Playlist::count($client) } || 0;
    my $player_name = eval { $client->name } || $player_id;
    my ($job_id, $dir, $semantic_path) =
        _new_job_context($options->{preview_job_id});
    my $job = _create_deferred_sequence_job(
        $job_id,
        'Queue snapshot: ' . $player_name . ' (' . ($scope || 'full') . ')',
        $track_count,
        $options,
        {
            playlist_id => 0,
            source_mode => 'player_queue',
            source_player_id => $player_id,
            source_player_name => $player_name,
            source_queue_scope => $scope || 'full',
        },
    );
    _defer_web_preparation(
        sub {
            my $current = $jobs{$job_id};
            return unless $current && ($current->{state} || '') eq 'running';
            my $ok = eval {
                my $built =
                    Plugins::BetterCallBliss::RequestBuilder::build_queue_request(
                        $player_id, $scope, $job_id, $semantic_path, $options,
                    );
                my $snapshot = $built->{queue_snapshot} || {};
                _start_preview_from_built(
                    $job_id, $dir, $semantic_path, $built,
                    {
                        playlist_id => 0,
                        playlist_title => $built->{playlist_title},
                        source_log => 'player_queue player=' . ($snapshot->{player_id} || $player_id)
                            . ' scope=' . ($snapshot->{scope} || $scope || 'full')
                            . ' captured_tracks=' . scalar(@{$built->{request}->{source_tracks} || []})
                            . ' queue_count=' . (0 + ($snapshot->{queue_count} || 0))
                            . ' current_index=' . (0 + ($snapshot->{current_index} || 0))
                            . ' active=' . (($snapshot->{active} || 0) ? 1 : 0),
                        source_mode => 'player_queue',
                        source_player_id => $snapshot->{player_id} || $player_id,
                        source_player_name => $snapshot->{player_name} || $player_id,
                        source_queue_scope => $snapshot->{scope} || $scope || 'full',
                        source_queue_count => 0 + ($snapshot->{queue_count} || 0),
                        source_queue_current_index => 0 + ($snapshot->{current_index} || 0),
                        source_queue_start_index => 0 + ($snapshot->{start_index} || 0),
                        source_queue_active => ($snapshot->{active} || 0) ? 1 : 0,
                        source_queue_track_urls => $snapshot->{track_urls} || [],
                        source_queue_current_url => $snapshot->{current_url},
                    },
                );
                1;
            };
            _fail_deferred_route_job($job_id, $@, 'PREVIEW_START_FAILED')
                unless $ok;
        },
    );
    return $job;
}

sub _create_deferred_route_job {
    my ($job_id, $route_source, $target_track_id, $options) = @_;
    my $option_ref = $options || {};
    $option_ref->{guidance_as_of_unix_seconds} = int(time())
        unless defined $option_ref->{guidance_as_of_unix_seconds};
    my $title = Plugins::BetterCallBliss::RouteMode::action_name($route_source)
        . ': preparing route';
    $jobs{$job_id} = {
        id => $job_id,
        state => 'running',
        stage => 'Preparing route request',
        started_at => time(),
        playlist_id => 0,
        playlist_title => $title,
        track_count => 0,
        source_track_ids => [],
        history_track_ids => [],
        labels => {},
        original_positions => {},
        track_urls => {},
        capability => {},
        options => {
            extension_mode => 'destination_route',
            ordering_policy => 'preserve_order',
            artist_window => 0,
            album_window => 0,
            track_window => 0,
            lastfm_enabled => 0,
            route_min_intermediates =>
                0 + ($option_ref->{route_min_intermediates} || 0),
            route_max_intermediates =>
                0 + ($option_ref->{route_max_intermediates} || 0),
            route_exact_intermediates =>
                0 + ($option_ref->{route_exact_intermediates} || 0),
            route_length_policy =>
                ($option_ref->{route_length_policy} || 'automatic'),
        },
        native_command => 'bridge',
        route_to_track => 1,
        quick_route => ($option_ref->{quick_route} ? 1 : 0),
        auto_apply => ($option_ref->{auto_apply} ? 1 : 0),
        route_source => $route_source,
        route_target_track_id => 0 + ($target_track_id || 0),
        (defined $option_ref->{target_album_id}
                && "$option_ref->{target_album_id}" =~ /^\d+$/ ? (
            route_target_album_id => 0 + $option_ref->{target_album_id},
        ) : ()),
    };
    _remember_running($jobs{$job_id});
    return $jobs{$job_id};
}

sub start_route_to_track_preview_deferred {
    my ($player_id, $target_track_id, $options) = @_;
    die "Optimizer binary is unavailable"
        unless $optimizer_binary && -x $optimizer_binary;
    die "An LMS library scan is in progress; try Bliss me there again after it finishes"
        if $^O eq 'MSWin32' && Slim::Music::Import->stillScanning();

    my %route_options = (%{$options || {}});
    my $route_source = Plugins::BetterCallBliss::RouteMode::normalize_source(
        $route_options{route_source},
    );
    die "Unknown Bliss me there route source"
        unless defined $route_source;

    my ($job_id, $dir, $semantic_path) =
        _new_job_context($route_options{preview_job_id});
    my $job = _create_deferred_route_job(
        $job_id, $route_source, $target_track_id, \%route_options,
    );
    Slim::Utils::Timers::setTimer(
        undef, time() + 0.01, sub {
            my $current = $jobs{$job_id};
            return unless $current && ($current->{state} || '') eq 'running';
            if ($^O eq 'MSWin32' && Slim::Music::Import->stillScanning()) {
                _fail_deferred_route_job(
                    $job_id,
                    'An LMS library scan started before the route could be prepared; try again after it finishes',
                    'LIBRARY_SCAN_IN_PROGRESS',
                );
                return;
            }
            my $ok = eval {
                _start_route_to_track_preview_in_context(
                    $job_id, $dir, $semantic_path,
                    $player_id, $target_track_id, \%route_options,
                );
                1;
            };
            _fail_deferred_route_job($job_id, $@, 'ROUTE_START_FAILED')
                unless $ok;
        },
    );
    return $job;
}

sub start_route_to_track_preview {
    my ($player_id, $target_track_id, $options) = @_;
    $options ||= {};
    my ($job_id, $dir, $semantic_path) =
        _new_job_context($options->{preview_job_id});
    return _start_route_to_track_preview_in_context(
        $job_id, $dir, $semantic_path, $player_id, $target_track_id, $options,
    );
}

sub _start_route_to_track_preview_in_context {
    my ($job_id, $dir, $semantic_path, $player_id, $target_track_id, $options)
        = @_;
    die "Optimizer binary is unavailable"
        unless $optimizer_binary && -x $optimizer_binary;
    $player_id = '' unless defined $player_id;
    $player_id =~ s/^\s+|\s+$//g;
    die "Choose the player whose queue should be used as the route start"
        unless length $player_id;

    my $client = Slim::Player::Client::getClient($player_id);
    die "The selected player is no longer connected" unless blessed($client);
    $client = $client->master if $client->can('master');
    my $count = eval { Slim::Player::Playlist::count($client) } || 0;
    die "The selected player queue is empty; play or queue a source track first"
        unless $count > 0;

    my %route_options = (%{$options || {}});
    my $route_source = Plugins::BetterCallBliss::RouteMode::normalize_source(
        $route_options{route_source},
    );
    die "Unknown Bliss me there route source"
        unless defined $route_source;
    my $source_index = $count - 1;
    if ($route_source eq 'now_playing' || $route_source eq 'round_trip') {
        my $playmode = eval { Slim::Player::Source::playmode($client) } || '';
        die "The selected player is not currently playing or paused"
            unless $playmode eq 'play' || $playmode eq 'pause';
        $source_index = eval { Slim::Player::Source::playingSongIndex($client) };
        die "Could not determine the currently playing queue position"
            unless defined $source_index && "$source_index" =~ /^\d+$/
                && $source_index >= 0 && $source_index < $count;
    }
    my $start = Slim::Player::Playlist::track($client, $source_index, 1, 0);
    my $source_description = $route_source eq 'now_playing'
            || $route_source eq 'round_trip'
        ? 'currently playing song' : 'current queue end';
    die "Could not resolve the $source_description to a local LMS track"
        unless $start && !$start->remote && $start->can('id');

    my ($target_album, @target_tracks);
    if (defined $route_options{target_album_id}
            && "$route_options{target_album_id}" =~ /^\d+$/) {
        ($target_album, @target_tracks) =
            Plugins::BetterCallBliss::AlbumDestination::ordered_local_tracks(
            $route_options{target_album_id},
        );
    } else {
        die "Choose a destination track"
            unless defined $target_track_id && "$target_track_id" =~ /^\d+$/;
        my $target = Slim::Schema->find('Track', int($target_track_id));
        die "Destination track was not found in the LMS library"
            unless $target && !$target->remote && $target->can('id');
        @target_tracks = ($target);
    }
    my $target = $target_tracks[0];
    my $target_exit = $target_tracks[-1];
    my %target_track_ids = map { $_->id => 1 } @target_tracks;
    die "The selected destination already contains the $source_description"
        if $target_track_ids{$start->id};

    my $rejoin;
    if ($route_source eq 'round_trip') {
        die "Bliss me there and back again requires an upcoming queue track"
            unless $source_index + 1 < $count;
        $rejoin = Slim::Player::Playlist::track(
            $client, $source_index + 1, 1, 0,
        );
        die "Could not resolve the first upcoming queue track to a local LMS track"
            unless $rejoin && !$rejoin->remote && $rejoin->can('id');
        die "The selected destination already contains the first upcoming queue track"
            if $target_track_ids{$rejoin->id};
    }

    $route_options{ordering_policy} = 'preserve_order';
    $route_options{extension_mode} = 'destination_route';
    delete $route_options{addition_purpose};
    $route_options{output_mode} = 'player_queue';
    $route_options{queue_player_id} = $player_id;
    my $queue_action = Plugins::BetterCallBliss::RouteMode::queue_action(
        $route_source,
    );
    $route_options{queue_action} = $queue_action;
    $route_options{queue_start_playback} = 0;

    my $capability = Plugins::BetterCallBliss::BlissCompatibility::snapshot();
    my $normalized = Plugins::BetterCallBliss::JobOptions::normalize(
        $capability, \%route_options,
    );
    my $context_limit = $normalized->{seed_limit};
    $context_limit = $normalized->{artist_window}
        if $normalized->{artist_window} > $context_limit;
    $context_limit = $normalized->{album_window}
        if $normalized->{album_window} > $context_limit;
    $context_limit = $normalized->{track_window}
        if $normalized->{track_window} > $context_limit;
    $context_limit = 1 if $context_limit < 1;

    my @context;
    my $first = $source_index + 1 > $context_limit
        ? $source_index + 1 - $context_limit : 0;
    for my $index ($first .. $source_index) {
        my $item = Slim::Player::Playlist::track($client, $index, 1, 0);
        if (!$item || $item->remote || !$item->can('id')) {
            @context = ();
            next;
        }
        if ($target_track_ids{$item->id}) {
            @context = ();
            next;
        }
        push @context, $item;
    }
    die "Could not capture an analyzed local route start for destination routing"
        unless @context && $context[-1]->id == $start->id;

    my $start_label = _track_label($start);
    my $target_label = $target_album
        ? Plugins::BetterCallBliss::AlbumDestination::label($target_album)
        : _track_label($target);
    my $rejoin_label = _track_label($rejoin);
    my $title = Plugins::BetterCallBliss::RouteMode::action_name($route_source)
        . ": $start_label -> $target_label"
        . ($rejoin ? " -> $rejoin_label" : '');
    my @history = @context > 1 ? @context[0 .. $#context - 1] : ();
    my @route_tracks = ($start, @target_tracks);
    push @route_tracks, $rejoin if $rejoin;
    my $built = Plugins::BetterCallBliss::RequestBuilder::build_sequence_request(
        $title, \@route_tracks, $job_id, $semantic_path, $normalized,
        \@history, $rejoin ? 1 : 0, scalar @target_tracks,
    );
    my @lastfm_history_ids =
        map { $_->{id} } @{$built->{request}->{history_tracks} || []};
    if (@lastfm_history_ids > $normalized->{seed_limit}) {
        @lastfm_history_ids = @lastfm_history_ids[
            @lastfm_history_ids - $normalized->{seed_limit} .. $#lastfm_history_ids
        ];
    }
    my @lastfm_source_ids = (
        @lastfm_history_ids,
        'lms-track-' . $start->id,
        'lms-track-' . $target->id,
        ($target_exit->id != $target->id
            ? ('lms-track-' . $target_exit->id) : ()),
        ($rejoin ? ('lms-track-' . $rejoin->id) : ()),
    );
    my %lastfm_seen;
    @lastfm_source_ids = grep { !$lastfm_seen{$_}++ } @lastfm_source_ids;
    return _start_preview_from_built(
        $job_id, $dir, $semantic_path, $built,
        {
            playlist_id => 0,
            playlist_title => $title,
            source_log => 'route_to_' . ($target_album ? 'album' : 'track')
                . ' player=' . ($client->id || $player_id)
                . " route_source=$route_source start_track=" . $start->id
                . ($target_album
                    ? ' target_album=' . $target_album->id
                        . ' album_tracks=' . scalar(@target_tracks)
                    : ' target_track=' . $target->id)
                . ($rejoin ? ' rejoin_track=' . $rejoin->id : ''),
            route_to_track => 1,
            quick_route => $route_options{quick_route} ? 1 : 0,
            auto_apply => $route_options{auto_apply} ? 1 : 0,
            route_output_skip_source_count => 1,
            route_output_skip_suffix_count => $rejoin ? 1 : 0,
            route_player_id => $client->id || $player_id,
            route_source => $route_source,
            route_start_track_id => 0 + $start->id,
            route_target_track_id => 0 + $target->id,
            route_target_track_ids => [map { 0 + $_->id } @target_tracks],
            ($target_album ? (
                route_target_album_id => 0 + $target_album->id,
                route_target_album_track_count => scalar @target_tracks,
            ) : ()),
            route_start_url => $start->url,
            ($rejoin ? (
                route_rejoin_track_id => 0 + $rejoin->id,
                route_rejoin_url => $rejoin->url,
                route_rejoin_label => $rejoin_label,
            ) : ()),
            route_source_context_count => scalar @context,
            lastfm_source_track_ids => \@lastfm_source_ids,
            route_start_label => $start_label,
            route_target_label => $target_label,
        },
    );
}
sub _poll {
    my $job_id = shift;
    my $job = $jobs{$job_id} || return;
    return unless $job->{state} eq 'running';
    return unless $job->{process};

    if ($job->{process}->alive) {
        _read_progress($job);
        _schedule_poll($job, 0.5);
        return;
    }

    _read_progress($job);
    my $exit = $job->{process}->exit_code;
    $job->{finished_at} = time();
    $job->{poll_scheduled} = 0;
    delete $job->{process};
    my $payload = eval { read_file($job->{result_path}, binmode => ':raw') } || '';
    my $decode_error;
    if (length $payload) {
        eval { $job->{artifact} = _json()->decode($payload) };
        $decode_error = $@;
    }
    if (!_settle_guidance_leases($job, $exit) && defined($exit) && !ref($exit) && "$exit" eq '0') {
        _schedule_guidance_settlement_retry($job, $exit, 10);
    }
    if ($job->{artifact}) {
        Plugins::BetterCallBliss::GuidanceProviderDiscovery::dispatch_native_diagnostics(
            $job->{capability}->{discovered_guidance_providers},
            $job->{artifact}->{guidance_addon_diagnostics},
            { host => 'better-call-bliss', job_id => $job_id },
        );
        my $native_lastfm_state =
            Plugins::BetterCallBliss::CandidateGuidance::native_provider_state(
                $job->{artifact}, $job->{lastfm_native_provider_id},
            );
        $job->{lastfm_state} = $native_lastfm_state
            if defined $native_lastfm_state;
        my $performance = $job->{artifact}->{performance};
        if (ref($performance) eq 'HASH') {
            $job->{native_performance} = $performance;
            if (main::DEBUGLOG && $log->is_debug) {
                my $stages = join(',', map {
                    ($_->{stage} || 'unknown') . ':' . (0 + ($_->{elapsed_ms} || 0))
                } @{$performance->{stages} || []});
                $log->debug(
                    "job=$job_id native_timing"
                    . " total_ms=" . (0 + ($performance->{total_ms} || 0))
                    . " database_cache=" . ($performance->{database_cache} || 'unknown')
                    . " stages=$stages"
                );
            }
        }
        my $normalized;
        my $normalize_ok = eval {
            Plugins::BetterCallBliss::ScanJobBinding::validate_scan_state(
                $job, eval { Slim::Music::Import->stillScanning() } || 0,
                eval { Slim::Music::Import->lastScanTime() });
            if ($job->{options}->{extension_mode} ne 'none') {
                die "DATABASE_CHANGED: bliss.db changed while the preview was running\n"
                    unless (_file_identity($job->{capability}->{database}) || '')
                        eq $job->{database_identity};
                $normalized =
                    Plugins::BetterCallBliss::BridgeResolver::resolve_bridge_preview($job);
                for my $key (keys %$normalized) {
                    $job->{$key} = $normalized->{$key};
                }
            } else {
                die "RESULT_KIND_INVALID: Expected an adaptive route artifact\n"
                    unless ($job->{artifact}->{artifact_kind} || '')
                        eq 'adaptive-route-v1';
                $job->{final_track_ids} = [
                    @{$job->{artifact}->{selected_track_ids} || []}
                ];
                $job->{final_track_count} = scalar @{$job->{final_track_ids}};
                $job->{bridge_track_ids} = [];
                $job->{added_track_count} = 0;
                $job->{additions} = [];
            }
            1;
        };
        if ($normalize_ok) {
            $job->{state} = 'completed';
            $job->{stage} = 'Completed';
        } else {
            my $message = $@ || 'RESULT_NORMALIZATION_FAILED: Invalid optimizer result';
            $message =~ s/\s+/ /g;
            $message = substr($message, 0, 400);
            my ($code, $detail) = $message =~ /^([A-Z_]+):\s*(.*)$/;
            $job->{state} = 'failed';
            $job->{stage} = 'Failed';
            $job->{error_code} = $code || 'RESULT_NORMALIZATION_FAILED';
            $job->{error} = $detail || $message;
            $job->{native_message} = $job->{error};
        }
    } else {
        my $stderr = eval { read_file($job->{stderr_path}, binmode => ':raw') } || '';
        my $native = eval { _json()->decode($stderr) };
        $stderr =~ s/\s+/ /g;
        $stderr = substr($stderr, 0, 400);
        my $code = ref($native) eq 'HASH' && $native->{code}
            ? $native->{code}
            : (length $payload ? 'INVALID_RESULT' : 'OPTIMIZER_FAILED');
        my $message = ref($native) eq 'HASH' && $native->{message}
            ? $native->{message}
            : ($stderr || $decode_error || 'Optimizer produced no result');
        $message =~ s/\s+/ /g;
        $message = substr($message, 0, 400);
        my $ui_message = $message;
        if ($message =~ /source track '([^']+)'/) {
            my $label = $job->{labels}->{$1};
            $ui_message .= sprintf(
                ' (%s - %s)',
                $label->{artist} || 'Unknown Artist',
                $label->{title} || $1,
            ) if $label;
        }
        if ($code eq 'ROUTE_SEARCH_FAILED') {
            my $hint = _repeat_capacity_hint($job);
            $ui_message .= " $hint" if $hint;
        }
        if (($job->{options}->{addition_amount_mode} || '') eq 'target_duration'
            && $code =~ /^(?:DURATION_TARGET_NOT_FOUND|FIXED_SOURCE_EXTENSION_INFEASIBLE|FIXED_SOURCE_EXTENSION_ROUTE_FAILED|FIXED_SOURCE_EXTENSION_PRESERVE_ORDER_INFEASIBLE)$/) {
            $ui_message = Plugins::BetterCallBliss::DurationTarget::failure_message(
                $job->{options}->{duration_target},
            );
        }
        $job->{state} = 'failed';
        $job->{stage} = 'Failed';
        $job->{error_code} = $code;
        $job->{error} = $ui_message;
        $job->{native_message} = $message;
    }
    if ($job->{state} eq 'failed') {
        my $code = $job->{error_code} || 'UNKNOWN_FAILURE';
        my $message = $job->{native_message} || $job->{error};
        my $elapsed_ms = int(1000 * ($job->{finished_at} - $job->{started_at}));
        $log->error(
            "job=$job_id stage=Failed code=$code exit="
            . (defined $exit ? $exit : 'unknown')
            . " elapsed_ms=$elapsed_ms"
            . " message=$message"
        );
        main::DEBUGLOG && $log->is_debug && $log->debug(
            "job=$job_id diagnostics source_count=$job->{track_count}"
        );
        Plugins::BetterCallBliss::UserNotification::route_failure(
            $job, $job->{error} || $message,
        );
    } else {
        my $elapsed_ms = int(1000 * ($job->{finished_at} - $job->{started_at}));
        my $selected = $job->{artifact}->{selected_strategy} || 'adaptive';
        my $native = $job->{native_performance};
        my $native_summary = ref($native) eq 'HASH'
            ? " native_ms=" . (0 + ($native->{total_ms} || 0))
                . " database_cache=" . ($native->{database_cache} || 'unknown')
            : '';
        if ($job->{options}->{extension_mode} ne 'none') {
            my $fixed_source_extension_summary = '';
            my $destination_model_summary = '';
            if ($job->{options}->{extension_mode} eq 'destination_route') {
                my $model_selection =
                    (($job->{artifact}->{selection_preview} || {})
                        ->{route_quality} || {})->{model_selection} || {};
                my %direct_models = map {
                    (($_->{matrix_role} || '') => $_)
                } @{$model_selection->{direct_edge_models} || []};
                if (%direct_models) {
                    $destination_model_summary = ' destination_model='
                        . ($model_selection->{selected_matrix_role} || 'unknown');
                    for my $role ('adaptive-context', 'static-weights',
                        'learned-matrix') {
                        next unless $direct_models{$role};
                        (my $label = $role) =~ s/-/_/g;
                        $destination_model_summary .= sprintf(
                            ' %s_direct_percentile=%.1f',
                            $label,
                            100 * ($direct_models{$role}
                                ->{source_relative_percentile} || 0),
                        );
                    }
                }
            }
            if ($job->{options}->{extension_mode} eq 'fixed_source_extension') {
                my $preview = $job->{artifact}->{selection_preview} || {};
                my $relevance = $preview->{relevance_summary} || {};
                my $route = $preview->{route_summary} || {};
                $fixed_source_extension_summary = sprintf(
                    ' relevance_min=%.4f relevance_mean=%.4f relevance_max=%.4f'
                        . ' route_worst=%.3f route_objective=%.3f proofs=passed',
                    0 + ($relevance->{minimum_distance} || 0),
                    0 + ($relevance->{mean_distance} || 0),
                    0 + ($relevance->{maximum_distance} || 0),
                    0 + ($route->{worst_transition} || 0),
                    0 + ($route->{objective} || 0),
                );
            }
            if ($job->{options}->{extension_mode} eq 'repeat_window_repair') {
                my $preview = $job->{artifact}->{selection_preview} || {};
                $fixed_source_extension_summary = ' repeat_window_proofs=passed'
                    . ' minimum_total=' . (0 + ($preview->{added_track_count} || 0))
                    . ' budget=' . (0 + ($preview->{max_added_tracks} || 0));
            }
            $log->info(
                "job=$job_id stage=Completed elapsed_ms=$elapsed_ms"
                . $native_summary
                . " source_tracks=$job->{track_count}"
                . " final_tracks=$job->{final_track_count}"
                . " added=$job->{added_track_count}"
                . " strategy=$selected"
                . " semantic_mode=$job->{artifact}->{semantic_mode}"
                . " lastfm_state=$job->{lastfm_state}"
                . $destination_model_summary
                . sprintf(
                    ' base_route_objective=%.3f',
                    $job->{artifact}->{selected_route_objective},
                )
                . $fixed_source_extension_summary
            );
        } else {
            my $candidate = $selected eq 'adaptive-arc'
                ? $job->{artifact}->{arc}
                : $job->{artifact}->{primary};
            $log->info(
                "job=$job_id stage=Completed elapsed_ms=$elapsed_ms"
                . $native_summary
                . " tracks=$job->{track_count} strategy=$selected"
                . " lastfm_state=$job->{lastfm_state}"
                . sprintf(
                    ' objective=%.3f worst_transition=%.3f',
                    $candidate->{objective},
                    $candidate->{worst_transition},
                )
            );
        }
        if ($job->{options}->{extension_mode} eq 'destination_route') {
            my $preview = $job->{artifact}->{selection_preview} || {};
            if ($preview->{best_effort}) {
                $log->warn(sprintf(
                    'job=%s stage=CompletedBestEffort reason=%s target_percentile=%.1f achieved_consensus_percentile=%.1f added=%d',
                    $job_id,
                    $preview->{best_effort_reason} || 'quality-target-not-reached',
                    100 * ($job->{artifact}->{trigger_percentile} || 0),
                    100 * ($preview->{achieved_max_leg_percentile} || 0),
                    0 + ($preview->{added_track_count} || 0),
                ));
            }
        }
        if (main::INFOLOG) {
            $log->info("job=$job_id $_")
                for @{Plugins::BetterCallBliss::LogDiagnostics::result_info_lines(
                    $job,
                )};
        }
        if (main::DEBUGLOG && $log->is_debug) {
            $log->debug("job=$job_id $_")
                for @{Plugins::BetterCallBliss::LogDiagnostics::result_debug_lines(
                    $job,
                )};
        }
    }

    if ($job->{state} eq 'completed' && $job->{auto_apply}) {
        my $sent = eval { send_to_queue($job_id, {}); };
        if ($sent) {
            $job->{stage} = 'Completed and sent to player queue';
        } else {
            my $error = $@ || 'QUEUE_SEND_FAILED: Unknown automatic queue output failure';
            $error =~ s/\s+/ /g;
            $job->{stage} = 'Completed; queue send failed';
            $log->error(
                "job=$job_id stage=AutomaticQueueSendFailed message="
                . substr($error, 0, 500)
            );
            Plugins::BetterCallBliss::UserNotification::route_failure(
                $job, $error,
            );
        }
    }
    _cleanup_scan_snapshot($job) unless $job->{_history_busy};
    _remember_terminal($job);
}

sub get {
    my $job_id = shift;
    return $jobs{$job_id} || $retention_notices{$job_id};
}

sub all {
    return sort { $b->{started_at} <=> $a->{started_at} || $b->{id} cmp $a->{id} } values %jobs;
}

sub _mark_cancelled {
    my $job = shift;
    return $job unless $job;
    delete $job->{process};
    $job->{state} = 'cancelled';
    $job->{stage} = 'Cancelled';
    $job->{finished_at} = time();
    $job->{error_code} = 'CANCELLED';
    $job->{error} = 'Preview cancelled by user. No playlist or player queue was changed.';
    my $snapshot_task = delete $job->{_scan_inventory_task};
    Plugins::BetterCallBliss::CandidateInventory::cancel_snapshot_preparation($snapshot_task)
        if $snapshot_task;
    $job->{_scan_snapshot_process}->cancel
        if $job->{_scan_snapshot_process} && $job->{_history_busy} && !$snapshot_task;
    _remember_terminal($job);
    return $job;
}

sub cancel {
    my $job_id = shift;
    my $job = $jobs{$job_id};
    if (!$job) {
        if (_valid_preview_job_id($job_id)) {
            $pre_start_cancels{$job_id} = time();
            return {
                id => $job_id,
                state => 'cancelled',
                stage => 'Cancelled',
                started_at => time(),
                finished_at => time(),
                error_code => 'CANCELLED',
                error => 'Preview cancelled before the server-side job became available.',
            };
        }
        die "JOB_NOT_FOUND: Preview job is no longer available\n";
    }
    return $job unless ($job->{state} || '') eq 'running';

    my $cancelled_process = $job->{process};
    if ($cancelled_process) {
        $job->{_history_waiting_optimizer} = 1;
        _history_busy_begin($job);
    }
    if ($job->{process}) {
        if ($job->{process}->alive) {
            eval { $job->{process}->die; };
            eval { $job->{process}->terminate; } if $@;
        } else {
            delete $job->{_history_waiting_optimizer};
            _history_busy_end($job);
            _poll($job_id);
            return $jobs{$job_id};
        }
    }

    _mark_cancelled($job);
    if ($cancelled_process) {
        my $check;
        $check = sub {
            my $alive = eval { $cancelled_process->alive };
            if ($@) {
                $log->warn('Could not confirm cancelled preview process has exited: ' . $@);
                return;
            }
            if ($alive) {
                Slim::Utils::Timers::setTimer(undef, time() + 0.5, $check);
                return;
            }
            delete $job->{_history_waiting_optimizer};
            _history_busy_end($job);
            $check = undef;
        };
        $check->();
    }
    $log->info("job=$job_id stage=Cancelled");
    return $job;
}

sub _clean_output_name {
    my $name = shift;
    $name = '' unless defined $name;
    $name =~ s/[\x00-\x1f]+/ /g;
    $name =~ s/^\s+|\s+$//g;
    die "INVALID_OUTPUT_NAME: Output playlist name is too long\n"
        if length($name) > 255;
    return $name;
}

sub _apply_output_options {
    my ($job, $mode, $params) = @_;
    $params ||= {};
    die "INVALID_OUTPUT_MODE: Unknown output target\n"
        unless $mode eq 'create_copy'
            || $mode eq 'overwrite_source'
            || $mode eq 'player_queue';

    my $options = $job->{options} ||= {};
    $options->{output_mode} = $mode;

    if ($mode eq 'create_copy') {
        my $name = exists $params->{output_name}
            ? $params->{output_name} : $options->{output_name};
        $options->{output_name} = _clean_output_name($name);
        $options->{output_name_generated} =
            length($options->{output_name} || '') ? 0 : 1;
    } elsif ($mode eq 'player_queue') {
        my $player_id = $job->{route_to_track}
            ? $job->{route_player_id}
            : (exists $params->{queue_player_id}
                ? $params->{queue_player_id} : $options->{queue_player_id});
        $player_id = '' unless defined $player_id;
        $player_id =~ s/^\s+|\s+$//g;
        die "PLAYER_REQUIRED: Choose a player for queue output\n"
            unless length $player_id;
        $options->{queue_player_id} = $player_id;

        my $action = $job->{route_to_track}
            ? Plugins::BetterCallBliss::RouteMode::queue_action(
                $job->{route_source},
            )
            : (exists $params->{queue_action}
                ? $params->{queue_action} : ($options->{queue_action} || 'replace'));
        die "INVALID_QUEUE_ACTION: Queue action must be Replace queue, Replace upcoming tracks, Append to queue, or Play next\n"
            unless $action eq 'replace'
                || $action eq 'replace_upcoming'
                || $action eq 'append'
                || $action eq 'play_next';
        $options->{queue_action} = $action;
        $options->{queue_start_playback} = $job->{route_to_track}
            ? 0
            : (exists $params->{queue_start_playback_present}
                ? (exists $params->{queue_start_playback} ? 1 : 0)
                : exists $params->{queue_start_playback}
                    ? ($params->{queue_start_playback} ? 1 : 0)
                    : ($options->{queue_start_playback} ? 1 : 0));
    }
}
sub create_copy {
    my ($job_id, $params) = @_;
    my $job = get($job_id);
    die "JOB_NOT_FOUND: Preview job is no longer available\n" unless $job;
    die "PREVIEW_NOT_COMPLETE: Wait for the preview to complete\n"
        unless $job->{state} eq 'completed' && $job->{artifact};
    _apply_output_options($job, 'create_copy', $params);
    return $job->{persistence} if $job->{write_state}
        && $job->{write_state} eq 'completed' && $job->{persistence};
    die "CREATE_IN_PROGRESS: Playlist creation is already running\n"
        if $job->{write_state} && $job->{write_state} eq 'running';

    delete @$job{qw(write_error_code write_error)};
    $job->{write_state} = 'running';
    $job->{write_stage} = 'Creating';
    $log->info(
        "job=$job_id stage=Creating output_mode=create_copy"
    );
    my $result;
    eval {
        $result = Plugins::BetterCallBliss::PlaylistWriter::create_copy(
            $job, $job->{options}->{output_name},
            $job->{options}->{output_name_generated},
        );
    };
    if ($@ || !$result) {
        my $error = $@ || 'CREATE_FAILED: Unknown playlist creation failure';
        $error =~ s/\s+/ /g;
        $error = substr($error, 0, 500);
        my ($code, $message) = $error =~ /^([A-Z_]+):\s*(.*)$/;
        $job->{write_state} = 'failed';
        $job->{write_stage} = 'Create failed';
        $job->{write_error_code} = $code || 'CREATE_FAILED';
        $job->{write_error} = $message || $error;
        if ($job->{write_error_code} eq 'OUTPUT_EXISTS'
            || $job->{write_error_code} eq 'INVALID_OUTPUT_NAME') {
            $log->warn(
                "job=$job_id stage=CreateRejected"
                . " code=$job->{write_error_code}"
            );
        } else {
            $log->error(
                "job=$job_id stage=CreateFailed code=$job->{write_error_code}"
                . " message=$job->{write_error}"
            );
        }
        _remember_terminal($job);
        die "$job->{write_error_code}: $job->{write_error}\n";
    }

    $job->{write_state} = 'completed';
    $job->{write_stage} = 'Created and verified';
    $job->{persistence} = $result;
    $job->{options}->{output_name} = $result->{title};
    $log->info(
        "job=$job_id stage=CreatedAndVerified"
        . " playlist_id=$result->{playlist_id}"
        . " tracks=$result->{track_count}"
    );
    $log->info(
        "job=$job_id Output playlist created: \"$result->{title}\"; "
        . "$result->{track_count} tracks; LMS playlist id $result->{playlist_id}."
    ) if main::INFOLOG;
    main::DEBUGLOG && $log->is_debug && $log->debug(
        "job=$job_id Output playlist path: $result->{path}"
    );
    _remember_terminal($job);
    return $result;
}

sub overwrite_source {
    my ($job_id, $confirmed, $params) = @_;
    my $job = get($job_id);
    die "JOB_NOT_FOUND: Preview job is no longer available\n" unless $job;
    die "PREVIEW_NOT_COMPLETE: Wait for the preview to complete\n"
        unless $job->{state} eq 'completed' && $job->{artifact};
    _apply_output_options($job, 'overwrite_source', $params);
    die "OVERWRITE_NOT_CONFIRMED: Confirm that the source playlist should be overwritten\n"
        unless $confirmed;
    return $job->{persistence} if $job->{write_state}
        && $job->{write_state} eq 'completed' && $job->{persistence};
    die "OVERWRITE_IN_PROGRESS: Playlist overwrite is already running\n"
        if $job->{write_state} && $job->{write_state} eq 'running';

    delete @$job{qw(write_error_code write_error)};
    $job->{write_state} = 'running';
    $job->{write_stage} = 'Overwriting';
    $log->info(
        "job=$job_id stage=Overwriting output_mode=overwrite_source"
    );
    my $result;
    eval {
        $result = Plugins::BetterCallBliss::PlaylistWriter::overwrite_source($job);
    };
    if ($@ || !$result) {
        my $error = $@ || 'OVERWRITE_FAILED: Unknown playlist overwrite failure';
        $error =~ s/\s+/ /g;
        $error = substr($error, 0, 500);
        my ($code, $message) = $error =~ /^([A-Z_]+):\s*(.*)$/;
        $job->{write_state} = 'failed';
        $job->{write_stage} = 'Overwrite failed';
        $job->{write_error_code} = $code || 'OVERWRITE_FAILED';
        $job->{write_error} = $message || $error;
        $log->error(
            "job=$job_id stage=OverwriteFailed code=$job->{write_error_code}"
            . " message=$job->{write_error}"
        );
        _remember_terminal($job);
        die "$job->{write_error_code}: $job->{write_error}\n";
    }

    $job->{write_state} = 'completed';
    $job->{write_stage} = 'Overwritten and verified';
    $job->{persistence} = $result;
    $log->info(
        "job=$job_id stage=OverwrittenAndVerified"
        . " playlist_id=$result->{playlist_id}"
        . " tracks=$result->{track_count}"
    );
    $log->info(
        "job=$job_id Source playlist overwritten and verified: \"$result->{title}\"; "
        . "$result->{track_count} tracks; LMS playlist id $result->{playlist_id}."
    ) if main::INFOLOG;
    main::DEBUGLOG && $log->is_debug && $log->debug(
        "job=$job_id Overwritten playlist path: $result->{path}"
    );
    _remember_terminal($job);
    return $result;
}

sub send_to_queue {
    my ($job_id, $params) = @_;
    my $job = get($job_id);
    die "JOB_NOT_FOUND: Preview job is no longer available\n" unless $job;
    die "PREVIEW_NOT_COMPLETE: Wait for the preview to complete\n"
        unless $job->{state} eq 'completed' && $job->{artifact};
    _apply_output_options($job, 'player_queue', $params);
    return $job->{persistence} if $job->{write_state}
        && $job->{write_state} eq 'completed' && $job->{persistence};
    die "QUEUE_SEND_IN_PROGRESS: Queue output is already running\n"
        if $job->{write_state} && $job->{write_state} eq 'running';

    delete @$job{qw(write_error_code write_error)};
    $job->{write_state} = 'running';
    $job->{write_stage} = 'Sending to player queue';
    $log->info(
        "job=$job_id stage=SendingToPlayerQueue"
        . " player=$job->{options}->{queue_player_id}"
        . " action=$job->{options}->{queue_action}"
        . " start=$job->{options}->{queue_start_playback}"
    );
    my $result;
    eval {
        $result = Plugins::BetterCallBliss::QueueWriter::send_to_player($job);
    };
    if ($@ || !$result) {
        my $error = $@ || 'QUEUE_SEND_FAILED: Unknown queue output failure';
        $error =~ s/\s+/ /g;
        $error = substr($error, 0, 500);
        my ($code, $message) = $error =~ /^([A-Z_]+):\s*(.*)$/;
        $job->{write_state} = 'failed';
        $job->{write_stage} = 'Queue send failed';
        $job->{write_error_code} = $code || 'QUEUE_SEND_FAILED';
        $job->{write_error} = $message || $error;
        $log->error(
            "job=$job_id stage=QueueSendFailed code=$job->{write_error_code}"
            . " message=$job->{write_error}"
        );
        _remember_terminal($job);
        die "$job->{write_error_code}: $job->{write_error}\n";
    }

    $job->{write_state} = 'completed';
    $job->{write_stage} = 'Sent to player queue';
    $job->{persistence} = $result;
    $log->info(
        "job=$job_id stage=SentToPlayerQueue"
        . " player=$result->{player_id}"
        . " action=$result->{queue_action}"
        . " tracks=$result->{track_count}"
        . " start=$result->{started_playback}"
    );
    $log->info(sprintf(
        'job=%s Queue output completed: %s %d tracks on player %s; playback %s.',
        $job_id, $result->{queue_action}, $result->{track_count},
        $result->{player_id}, $result->{started_playback} ? 'started' : 'unchanged',
    )) if main::INFOLOG;
    _remember_terminal($job);
    return $result;
}

sub shutdown {
    my @shutdown_jobs = values %jobs;
    for my $job (@shutdown_jobs) {
        next unless ($job->{state} || '') eq 'running';
        eval { $job->{_scan_snapshot_process}->cancel } if $job->{_scan_snapshot_process};
        my $process = $job->{process};
        if ($process) {
            my $stopped = eval {
                $process->terminate if $process->alive;
                !$process->alive;
            };
            next unless $stopped;
            delete $job->{process};
        }
        next if $job->{_history_busy};
        $job->{state} = 'failed';
        $job->{stage} = 'Interrupted';
        $job->{finished_at} = time();
        $job->{error_code} = 'PREVIEW_INTERRUPTED';
        $job->{error} = 'Lyrion stopped before the preview finished. Adjust the settings and run the preview again.';
        _remember_terminal($job);
    }
    %jobs = ();
    %retention_notices = ();
    $job_history = undef;
    $history_recheck_scheduled = 0;
    $history_expiry_generation++;
    %pre_start_cancels = ();
    Plugins::BetterCallBliss::CandidateInventory::shutdown();
}

1;
