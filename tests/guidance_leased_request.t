use strict;
use warnings;
use Test::More;
use JSON::PP ();

BEGIN {
    package main;
    sub DEBUGLOG () { 0 }
    package JSON::XS;
    sub true () { JSON::PP::true() }
    sub false () { JSON::PP::false() }
    $INC{'JSON/XS.pm'} = __FILE__;
    package TestLeaseLog;
    sub warn {}
    package Slim::Utils::Log;
    sub logger { bless {}, 'TestLeaseLog' }
    $INC{'Slim/Utils/Log.pm'} = __FILE__;
    for my $module (qw(Slim/Schema Slim/Player/Client Slim/Player/Playlist Slim/Player/Source
        Plugins/BetterCallBliss/BlissCompatibility Plugins/BetterCallBliss/CandidateInventory
        Plugins/BetterCallBliss/CandidateLibrary Plugins/BetterCallBliss/DurationTarget
        Plugins/BetterCallBliss/GuidanceProviderDiscovery Plugins/BetterCallBliss/JobOptions
        Plugins/BetterCallBliss/ExtrasDefaults Plugins/BetterCallBliss/RepeatIdentity)) {
        $INC{"$module.pm"} = __FILE__;
    }
}
require './BetterCallBliss/Plugins/BlissGuidance/ResourceLease.pm';
require './BetterCallBliss/RequestBuilder.pm';

my $resource = {kind=>'features', path=>'/trusted/snapshot', access=>'read_only',
    consistency=>{kind=>'snapshot',generation=>'sha256:example'}};
my $registered;
my $factory_context;
my $release_count = 0;
my $mismatch = 0;
my $duplicate = 0;
my $artifact_only = 0;
my $artifact = {kind=>'fixture-evidence-v1', path=>'/trusted/evidence', sha256=>'a' x 64};
{
    no warnings 'redefine';
    no warnings 'once';
    *Plugins::BetterCallBliss::GuidanceProviderDiscovery::native_spi_config = sub {
        my ($provider, $effective, $context) = @_;
        $factory_context = $context;
        $registered = $context->{register_resource_lease_v1};
        my $resources = $artifact_only ? [] : [$mismatch ? {%$resource, path=>'/other'} : $resource];
        my $artifacts = $artifact_only ? [$artifact] : [];
        $registered->({durable=>1, guard=>{}, release=>sub {$release_count++},
            resources=>$resources, artifacts=>$artifacts}) if $registered;
        $registered->({}) if $registered && $duplicate;
        return {id=>'third-party-native', spi_version=>3, program=>'/trusted/provider',
            options=>{}, artifacts=>$artifacts, resources=>[], ($artifact_only ? () : (resources_v3=>[$resource]))};
    };
}
my $capability = {discovered_guidance_providers=>[{provider_id=>'third-party',available=>1,
    descriptor=>{native_spi=>{provider_id=>'third-party-native'},
        controls=>[{key=>'strength',guidance_channel=>'rating'}]}}]};
sub artifacts {
    return {candidate_identities=>{path=>'/private/candidates',sha256=>'b' x 64},
        provider_policies=>{'third-party'=>{valid=>1,enabled=>1,effective=>{strength=>50}}}};
}
sub request { return {job_id=>'preview-test',selection=>{guidance_as_of_unix_seconds=>100}} }

my $unleased = request();
Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons($unleased, $capability, artifacts());
is_deeply($unleased->{guidance_addons}, [], 'without a lease registry immutable providers remain disabled');

my $registry = Plugins::BlissGuidance::ResourceLease->new;
my $inputs = artifacts();
$inputs->{guidance_lease_registry} = $registry;
my $leased = request();
$leased->{source_tracks} = [{id=>'song',artist_mbids=>['artist'],title=>'Track'}];
$leased->{history_tracks} = [{id=>'previous',artist_mbids=>[]}];
Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons($leased, $capability, $inputs);
is($factory_context->{job_id}, 'preview-test', 'factory receives the exact optimizer job ID');
is_deeply([map {$_->{anchor_id}} @{$factory_context->{anchors} || []}], ['song','previous'],
    'factory receives the optimizer anchor IDs in source then history order');
is_deeply($factory_context->{selected_channels},[{channel=>'rating', policy=>'bounded_influence',weight=>0.5}],
    'factory receives only the selected native channel and normalized policy');
$factory_context->{anchors}[0]{artist_mbids}[0] = 'changed';
$factory_context->{candidate_identity_artifact}{path} = '/other';
$factory_context->{selected_channels}[0]{weight} = 1;
is($leased->{source_tracks}[0]{artist_mbids}[0],'artist','factory does not share mutable anchor metadata');
is($inputs->{candidate_identities}{path},'/private/candidates','factory cannot change the approved candidate snapshot');
is($leased->{guidance_policy}[0]{weight},0.5,'factory cannot change the selected weight');
is(scalar @{$leased->{guidance_addons}}, 1, 'a matching durable lease admits the immutable provider');
is(scalar @{$inputs->{guidance_lease_records} || []}, 1, 'lease is retained for the job lifecycle');
my $record = $inputs->{guidance_lease_records}[0] || {};
is($record->{provider_id}, 'third-party-native', 'lease is bound to the native provider identity');
is($record->{plugin_provider_id}, 'third-party', 'lease remembers the discoverable provider for restart recovery');
ok($registry->matches($record->{lease_id}, [$resource], []), 'lease covers the exact native launch descriptors');
is($release_count, 0, 'request construction does not release the reader lease');

$artifact_only = 1;
my $artifact_registry = Plugins::BlissGuidance::ResourceLease->new;
my $artifact_inputs = artifacts();
$artifact_inputs->{guidance_lease_registry} = $artifact_registry;
my $artifact_request = request();
Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons($artifact_request, $capability, $artifact_inputs);
is(scalar @{$artifact_inputs->{guidance_lease_records} || []}, 1, 'an artifact-only lease is retained for the optimizer lifecycle');
my $artifact_record = $artifact_inputs->{guidance_lease_records}[0] || {};
is_deeply($artifact_request->{guidance_addons}[0]{resources_v3},[],
    'artifact-only v3 factory can omit the empty resource list and still bind the lease');
ok($artifact_registry->matches($artifact_record->{lease_id}, [], [$artifact]), 'artifact-only lease binds the exact artifact');
$artifact_only = 0;

$mismatch = 1;
my $bad = request();
my $bad_inputs = artifacts();
$bad_inputs->{guidance_lease_registry} = Plugins::BlissGuidance::ResourceLease->new;
Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons($bad, $capability, $bad_inputs);
is_deeply($bad->{guidance_addons}, [], 'mismatched resource lease fails closed');
$mismatch = 0;
$duplicate = 1;
my $double = request();
my $double_inputs = artifacts();
$double_inputs->{guidance_lease_registry} = Plugins::BlissGuidance::ResourceLease->new;
Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons($double, $capability, $double_inputs);
is_deeply($double->{guidance_addons}, [], 'duplicate lease registration fails closed');
done_testing();
