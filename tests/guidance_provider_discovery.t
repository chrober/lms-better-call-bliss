use strict;
use warnings;
use Test::More;
use lib '.';

{
    package Slim::Utils::PluginManager;
    our @enabled;
    sub enabledPlugins { @enabled }
    $INC{'Slim/Utils/PluginManager.pm'} = __FILE__;

    package Plugins::GuidanceGood::Plugin;
    sub guidance_provider_descriptor_v1 {
        return {
            protocol_version => 1,
            provider_id => 'library-signals',
            display_name => 'Local library signals',
            capabilities => [qw(play_count last_played library_age)],
            scopes => ['global_candidate'],
            settings_schema_version => 1,
            controls => [{
                key => 'playcount_influence', type => 'integer',
                minimum => -100, maximum => 100, factory_default => 0,
                host_overridable => 1, render_as => 'number',
            }],
            native_spi => {
                provider_id => 'library-signals-guidance', spi_version => 2,
                protocol => 'bliss-guidance-jsonl-v2',
                channels => { play_count => 'playcount' },
                artifact_kinds => ['eligible-candidate-identities-v1'],
                resource_kinds => ['lms-persist-sqlite-v1'],
            },
        };
    }
    sub guidance_provider_defaults_v1 { return { playcount_influence => 0, settings_revision => 4 } }
    sub guidance_provider_status_v1 { return { available => 1 } }
    our @LOG_EVENTS;
    sub guidance_provider_log_events_v1 {
        my ($class, $events, $context) = @_;
        @LOG_EVENTS = (@$events, $context);
        return 1;
    }

    package Plugins::GuidanceMalformed::Plugin;
    sub guidance_provider_descriptor_v1 { return { provider_id => 'bad' } }

    package Plugins::GuidanceInvalidPresentation::Plugin;
    sub guidance_provider_descriptor_v1 {
        my $descriptor = Plugins::GuidanceGood::Plugin::guidance_provider_descriptor_v1();
        $descriptor->{provider_id} = 'invalid-presentation';
        $descriptor->{controls}->[0]->{render_as} = 'dial';
        return $descriptor;
    }

    package Plugins::GuidanceDuplicate::Plugin;
    sub guidance_provider_descriptor_v1 { return Plugins::GuidanceGood::Plugin::guidance_provider_descriptor_v1() }
    sub guidance_provider_defaults_v1 { return { playcount_influence => 0, settings_revision => 1 } }
    sub guidance_provider_status_v1 { return { available => 1 } }

    package Plugins::GuidanceEnvironment::Plugin;
    sub guidance_provider_descriptor_v1 {
        my $descriptor = Plugins::GuidanceGood::Plugin::guidance_provider_descriptor_v1();
        $descriptor->{provider_id} = 'lastfm';
        return $descriptor;
    }
    sub guidance_provider_defaults_v1 { return { playcount_influence => 0, settings_revision => 1 } }
    sub guidance_provider_status_v1 { return { available => 1 } }
    sub guidance_provider_process_environment_v1 {
        return { BLISS_GUIDANCE_LASTFM_API_KEY => 'test-secret' };
    }
    sub guidance_provider_acquire_artifacts_v1 {
        my ($class, $policy, $context, $callback) = @_;
        $callback->({
            available => 1,
            artifacts => [{ kind => 'semantic-evidence-v1', path => '/trusted/artifact.json' }],
            diagnostic => '',
        });
    }
}

require 'BetterCallBliss/GuidanceProviderDiscovery.pm';

{
    my $descriptor = Plugins::GuidanceGood::Plugin::guidance_provider_descriptor_v1();
    $descriptor->{native_spi}{realtime_score_deadline_ms} = 500;
    is(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), '', 'real-time score deadline hint is accepted');
    $descriptor->{native_spi}{realtime_score_deadline_ms} = 0;
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), qr/real.time.*deadline/i,
        'invalid real-time score deadline is rejected');
}
{
    my $descriptor = Plugins::GuidanceGood::Plugin::guidance_provider_descriptor_v1();
    $descriptor->{presentation} = {listening_history_logging=>{
        channels=>{playcount=>'playcount'}, controls=>{playcount_influence=>'playcount_influence'},
        families=>{custom_counts=>'listening_playcount'},
    }};
    is(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), '', 'generic listening-history roles are accepted');
    $descriptor->{presentation}{listening_history_logging}{channels}{playcount} = 'undeclared';
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), qr/history.*channel/i,
        'history presentation cannot reference an undeclared channel');
}
{
    my $descriptor = Plugins::GuidanceGood::Plugin::guidance_provider_descriptor_v1();
    $descriptor->{presentation} = {similarity_logging=>{source_label=>'Example', compact_label=>'example',
        channel_roles=>{playcount=>'artist'}}};
    is(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), '',
        'provider-neutral similarity presentation is accepted');
    $descriptor->{presentation}{similarity_logging}{channel_roles}{unknown} = 'track';
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), qr/similarity.*channel/i,
        'similarity presentation cannot claim an undeclared channel');
    delete $descriptor->{presentation}{similarity_logging}{channel_roles}{unknown};
    $descriptor->{presentation}{similarity_logging}{source_label} = "Unsafe\nlabel";
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), qr/similarity.*label/i,
        'similarity presentation cannot inject log lines');
}

{
    my $descriptor = Plugins::GuidanceGood::Plugin::guidance_provider_descriptor_v1();
    $descriptor->{native_spi}{host_budget_ms} = 12000;
    is(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), '',
        'provider budget hint is accepted by Better Call Bliss discovery');
    $descriptor->{native_spi}{host_budget_ms} = 'invalid';
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), qr/host.*budget/i,
        'invalid provider budget hint is rejected');
}

{
    my $descriptor = Plugins::GuidanceGood::Plugin::guidance_provider_descriptor_v1();
    $descriptor->{presentation} = {channel_labels=>{playcount=>'THIRD_PARTY_PLAYCOUNT'},
        explanations=>{'count.observed'=>'THIRD_PARTY_OBSERVED'}};
    is(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), '',
        'provider-owned presentation for a declared channel is accepted');
    $descriptor->{presentation}{channel_labels}{undeclared} = 'THIRD_PARTY_UNKNOWN';
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), qr/presentation channel/,
        'presentation cannot claim an undeclared channel');
    delete $descriptor->{presentation}{channel_labels}{undeclared};
    $descriptor->{presentation}{explanations}{'count.observed'} = '<script>';
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), qr/token/,
        'presentation cannot inject markup as a translation token');
}

{
    my $descriptor = Plugins::GuidanceGood::Plugin::guidance_provider_descriptor_v1();
    $descriptor->{native_spi}{spi_version} = 3;
    $descriptor->{native_spi}{protocol} = 'bliss-guidance-jsonl-v3';
    is(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), '', 'v3 provider descriptor is accepted');
    my $config = {id=>'library-signals-guidance', program=>'/trusted/provider', options=>{}, artifacts=>[], resources=>[], spi_version=>3};
    is(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_native_config($descriptor, $config), '', 'v3 configuration matches its descriptor');
    $config->{resources_v3} = [{kind=>'features', path=>'/trusted/features', access=>'read_only', consistency=>{kind=>'snapshot', generation=>'sha256:abc'}}];
    is(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_native_config($descriptor, $config), '', 'v3 snapshot config is accepted');
    delete $config->{resources_v3}[0]{consistency}{generation};
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_native_config($descriptor, $config), qr/generation/, 'missing snapshot generation is rejected');
    $config->{resources_v3}[0]{consistency}{generation} = 'sha256:abc';
    $config->{resources} = [{kind=>'history', path=>'/trusted/history', access=>'read_only'}];
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_native_config($descriptor, $config), qr/mix/, 'legacy and v3 resources cannot be mixed');
    delete $config->{resources_v3};
    $config->{resources} = [];
    $config->{selected_channels} = [];
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_native_config($descriptor, $config), qr/channel/, 'provider cannot impose host channel selections');
    $descriptor->{native_spi}{protocol} = 'bliss-guidance-jsonl-v2';
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), qr/protocol/, 'mismatched v3 protocol is rejected');
}

{
    my $descriptor = Plugins::GuidanceGood::Plugin::guidance_provider_descriptor_v1();
    $descriptor->{controls} = [{key => 'identity', type => 'enum', values => ['shared'],
        factory_default => 'shared', host_overridable => 1,
        unavailable_value_fallbacks => {follow => 'missing'},
        unavailable_value_fallback_tokens => {follow => 'EXAMPLE_FALLBACK'}}];
    like(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor),
        qr/fallback/, 'invalid fallback targets are rejected');
    $descriptor->{controls}[0]{unavailable_value_fallbacks}{follow} = 'shared';
    is(Plugins::BetterCallBliss::GuidanceProviderDiscovery::_validate_descriptor($descriptor), '',
        'valid provider-defined fallback metadata is accepted');
}

@Slim::Utils::PluginManager::enabled = (
    'Plugins::GuidanceMalformed::Plugin',
    'Plugins::GuidanceInvalidPresentation::Plugin',
    'Plugins::GuidanceGood::Plugin',
    'Plugins::Unrelated::Plugin',
);
my $first = Plugins::BetterCallBliss::GuidanceProviderDiscovery::discover();
is(scalar @{$first->{providers}}, 3,
    'discovery records malformed descriptor diagnostics without hiding valid providers');
my ($good) = grep { $_->{provider_id} eq 'library-signals' } @{$first->{providers}};
ok($good->{available}, 'valid enabled provider is available');
is($good->{module}, 'Plugins::GuidanceGood::Plugin',
    'provider module is preserved for later trusted factory invocation');
is($good->{defaults}->{settings_revision}, 4,
    'provider defaults and revision are discovered through its public method');
is($good->{descriptor}->{controls}->[0]->{render_as}, 'number',
    'valid provider descriptor preserves its requested plain-number rendering');
Plugins::BetterCallBliss::GuidanceProviderDiscovery::dispatch_native_diagnostics(
    $first->{providers},
    [{
        provider_id => 'library-signals-guidance',
        log_events_v1 => [{
            event_version => 'guidance_log_event_v1', level => 'info',
            phase => 'prepare', event => 'library_signals_prepared',
            provider_id => 'library-signals-guidance',
        }],
    }],
    { host => 'better-call-bliss', job_id => 'preview-1' },
);
is($Plugins::GuidanceGood::Plugin::LOG_EVENTS[0]->{event},
    'library_signals_prepared',
    'native optimizer diagnostics are routed back to the matching provider plugin');
is($Plugins::GuidanceGood::Plugin::LOG_EVENTS[1]->{job_id}, 'preview-1',
    'provider log hook receives bounded host context');
my ($bad) = grep { $_->{module} eq 'Plugins::GuidanceMalformed::Plugin' } @{$first->{providers}};
ok(!$bad->{available}, 'malformed descriptor is visible as unavailable');
like($bad->{diagnostic}, qr/protocol_version/, 'malformed descriptor reports validation failure');
my ($invalid_presentation) = grep {
    $_->{module} eq 'Plugins::GuidanceInvalidPresentation::Plugin'
} @{$first->{providers}};
ok(!$invalid_presentation->{available}, 'invalid presentation metadata disables the provider');
like($invalid_presentation->{diagnostic}, qr/render_as/, 'invalid presentation metadata reports its key');

@Slim::Utils::PluginManager::enabled = (
    'Plugins::GuidanceGood::Plugin',
    'Plugins::GuidanceDuplicate::Plugin',
);
my $duplicate = Plugins::BetterCallBliss::GuidanceProviderDiscovery::discover();
is(scalar @{$duplicate->{providers}}, 2, 'both duplicate declarations are reported');
ok(!$_->{available}, 'duplicate provider IDs are rejected deterministically')
    for @{$duplicate->{providers}};

@Slim::Utils::PluginManager::enabled = ('Plugins::GuidanceGood::Plugin','Plugins::GuidanceEnvironment::Plugin');
my $collision = Plugins::BetterCallBliss::GuidanceProviderDiscovery::discover();
is(scalar @{$collision->{providers}},2,'different plugin IDs can still collide in native transport');
ok(!$_->{available} && $_->{diagnostic} =~ /duplicate native provider ID/,
    'ambiguous native IDs cannot share private environments or log routing') for @{$collision->{providers}};

@Slim::Utils::PluginManager::enabled = ('Plugins::GuidanceEnvironment::Plugin');
my $with_environment = Plugins::BetterCallBliss::GuidanceProviderDiscovery::discover();
my $environment_provider = $with_environment->{providers}->[0];
my $environment = Plugins::BetterCallBliss::GuidanceProviderDiscovery::process_environment(
    $environment_provider, {}, {},
);
is_deeply(
    $environment,
    { BLISS_GUIDANCE_LASTFM_API_KEY => 'test-secret' },
    'provider environment hook returns a launch-only environment map',
);
ok(
    !grep { /test-secret/ } values %{$environment_provider->{descriptor}->{native_spi}},
    'provider descriptor remains independent from its process-only secret',
);
my $acquisition;
Plugins::BetterCallBliss::GuidanceProviderDiscovery::acquire_artifacts(
    $environment_provider, {}, { source_tracks => [] }, sub { $acquisition = shift },
);
is_deeply(
    $acquisition->{artifacts},
    [{ kind => 'semantic-evidence-v1', path => '/trusted/artifact.json' }],
    'provider acquisition hook returns its trusted artifact descriptor asynchronously',
);
{
    no warnings 'redefine';
    my $lease = {durable=>1, guard=>{}, release=>sub {}};
    local *Plugins::GuidanceEnvironment::Plugin::guidance_provider_acquire_artifacts_v1 = sub {
        $_[3]->({available=>1, artifacts=>[{kind=>'semantic-evidence-v1', path=>'/trusted/artifact.json'}],
            artifact_lease_v1=>$lease});
    };
    Plugins::BetterCallBliss::GuidanceProviderDiscovery::acquire_artifacts(
        $environment_provider, {}, {}, sub { $acquisition = shift });
    is($acquisition->{artifact_lease_v1}, $lease, 'acquisition retains a provider-owned durable artifact lease');
    $lease->{durable} = 0;
    Plugins::BetterCallBliss::GuidanceProviderDiscovery::acquire_artifacts(
        $environment_provider, {}, {}, sub { $acquisition = shift });
    ok(!$acquisition->{available}, 'an invalid artifact lease fails closed');
}

done_testing;
