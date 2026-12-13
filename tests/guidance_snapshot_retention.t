use strict;
use warnings;
use Test::More;
use File::Temp qw(tempfile);
use Digest::SHA qw(sha256_hex);
use JSON::PP ();

BEGIN {
    package main;
    sub ISWINDOWS () { 0 }
    sub DEBUGLOG () { 0 }
    sub INFOLOG () { 0 }
    package JSON::XS;
    sub true () { JSON::PP::true() }
    sub false () { JSON::PP::false() }
    $INC{'JSON/XS.pm'} = __FILE__;
    package File::Slurp;
    sub import { no strict 'refs'; *{caller().'::read_file'} = sub {}; *{caller().'::write_file'} = sub {} }
    $INC{'File/Slurp.pm'} = __FILE__;
    package Slim::Utils::Prefs;
    sub import { no strict 'refs'; *{caller().'::preferences'} = sub { bless {}, 'TestPrefs' } }
    package Slim::Utils::Log;
    sub logger { bless {}, 'TestLog' }
    package TestLog;
    sub warn {}
    for my $module (qw(
        Proc/Background.pm Slim/Music/Import.pm Slim/Utils/Log.pm Slim/Utils/Misc.pm
        Slim/Utils/Prefs.pm Slim/Utils/Strings.pm Slim/Utils/Timers.pm Slim/Utils/Unicode.pm
        Slim/Player/Client.pm Slim/Player/Playlist.pm Slim/Player/Source.pm
        Plugins/BetterCallBliss/BlissCompatibility.pm Plugins/BetterCallBliss/BridgeResolver.pm
        Plugins/BetterCallBliss/CandidateInventory.pm Plugins/BetterCallBliss/ScanJobBinding.pm
        Plugins/BetterCallBliss/CandidateGuidance.pm Plugins/BetterCallBliss/DurationTarget.pm
        Plugins/BetterCallBliss/GuidanceProviderDiscovery.pm Plugins/BetterCallBliss/AlbumDestination.pm
        Plugins/BetterCallBliss/JobOptions.pm Plugins/BetterCallBliss/JobHistory.pm
        Plugins/BetterCallBliss/LogDiagnostics.pm Plugins/BetterCallBliss/RequestBuilder.pm
        Plugins/BetterCallBliss/PlaylistWriter.pm Plugins/BetterCallBliss/QueueWriter.pm
        Plugins/BetterCallBliss/RepeatConflicts.pm Plugins/BetterCallBliss/RouteMode.pm
        Plugins/BetterCallBliss/UserNotification.pm Slim/Schema.pm
        Plugins/BetterCallBliss/CandidateLibrary.pm Plugins/BetterCallBliss/ExtrasDefaults.pm
        Plugins/BetterCallBliss/RepeatIdentity.pm
    )) { $INC{$module} = __FILE__ }
}
require './BetterCallBliss/Jobs.pm';
require './BetterCallBliss/RequestBuilder.pm';
require './BetterCallBliss/Plugins/BlissGuidance/ResourceLease.pm';
$INC{'Plugins/BlissGuidance/ResourceLease.pm'} = __FILE__;
require './BetterCallBliss/GuidanceLeaseCoordinator.pm';
$INC{'Plugins/BetterCallBliss/GuidanceLeaseCoordinator.pm'} = __FILE__;
{
    package SnapshotFixture;
    sub cleanup { $_[0]->{cleaned}++ }
}
my $snapshot = bless {}, 'SnapshotFixture';
my $job = {_scan_snapshot_process=>$snapshot, _guidance_unconfirmed_readers=>1};
Plugins::BetterCallBliss::Jobs::_cleanup_scan_snapshot($job);
ok(!$snapshot->{cleaned}, 'a potentially live guidance reader protects the scan snapshot');
ok($job->{_scan_snapshot_process}, 'snapshot ownership stays attached while reader exit is unconfirmed');
delete $job->{_guidance_unconfirmed_readers};
Plugins::BetterCallBliss::Jobs::_cleanup_scan_snapshot($job);
is($snapshot->{cleaned}, 1, 'confirmed reader exit allows snapshot cleanup');
ok(!$job->{_scan_snapshot_process}, 'cleaned snapshot is detached');
{
    package LeaseCoordinatorFixture;
    sub settle { $_[0]->{calls}++; return $_[0]->{confirmed} }
}
my $coordinator = bless {confirmed=>0}, 'LeaseCoordinatorFixture';
my $reader_job = {_guidance_unconfirmed_readers=>1, _guidance_lease_coordinator=>$coordinator,
    request_path=>'/private/request', artifact=>{}};
my $settle = sub { return 0 unless defined &Plugins::BetterCallBliss::Jobs::_settle_guidance_leases;
    return Plugins::BetterCallBliss::Jobs::_settle_guidance_leases(@_) };
ok(!$settle->($reader_job, 1), 'failed optimizer process cannot release a lease');
is($coordinator->{calls} || 0, 0, 'failure does not invoke settlement');
ok(!$settle->($reader_job, 0), 'unconfirmed reader keeps job artifacts pinned');
ok($reader_job->{_guidance_unconfirmed_readers}, 'unconfirmed flag is retained');
$coordinator->{confirmed} = 1;
ok($settle->($reader_job, 0), 'successful optimizer with verified reader proof can settle');
ok(!$reader_job->{_guidance_unconfirmed_readers}, 'confirmed settlement clears cleanup protection');
my ($request_fh, $request_path) = tempfile(UNLINK=>1);
binmode $request_fh, ':raw';
my $resource = {kind=>'features',path=>'/trusted/snapshot',access=>'read_only',
    consistency=>{kind=>'snapshot',generation=>'sha256:example'}};
print {$request_fh} JSON::PP->new->utf8->encode({job_id=>'preview-test',
    guidance_addons=>[{id=>'native',resources_v3=>[$resource],artifacts=>[]}]});
close $request_fh;
my $registry = Plugins::BlissGuidance::ResourceLease->new;
ok($registry->hold('lease-1',{durable=>1,guard=>{},resources=>[$resource],artifacts=>[],release=>sub {}},[$resource],[]),
    'fixture lease is retained');
my $launch_job = {id=>'preview-test',state=>'running',request_path=>$request_path};
my $records = [{lease_id=>'lease-1',provider_id=>'native'}];
ok(!Plugins::BetterCallBliss::Jobs::_bind_guidance_leases($launch_job,$registry,{}),
    'malformed lease records cannot be treated as no leases');
my $persisted;
{
    no warnings 'redefine';
    local *Plugins::BetterCallBliss::Jobs::_remember_running = sub { $persisted = $_[0]{_guidance_unconfirmed_readers}; return 1 };
    my $bind = sub { return 0 unless defined &Plugins::BetterCallBliss::Jobs::_bind_guidance_leases;
        return Plugins::BetterCallBliss::Jobs::_bind_guidance_leases(@_) };
    ok($bind->($launch_job,$registry,$records), 'exact lease and request bind before launch');
}
ok($persisted, 'unconfirmed-reader protection is persisted before binding permits launch');
ok($launch_job->{_guidance_lease_coordinator}, 'job retains its coordinator');
my $registry2 = Plugins::BlissGuidance::ResourceLease->new;
ok($registry2->hold('lease-2',{durable=>1,guard=>{},resources=>[$resource],artifacts=>[],release=>sub {}},[$resource],[]),
    'second fixture lease is retained');
my $failed_job = {id=>'preview-test',state=>'running',request_path=>$request_path};
{
    no warnings 'redefine';
    local *Plugins::BetterCallBliss::Jobs::_remember_running = sub { return 0 };
    ok(!Plugins::BetterCallBliss::Jobs::_bind_guidance_leases($failed_job,$registry2,
        [{lease_id=>'lease-2',provider_id=>'native'}]), 'persistence failure prevents native launch');
}
ok($failed_job->{_guidance_unconfirmed_readers}, 'failed binding remains conservatively protected in memory');
my $registry_factory = sub { return undef unless defined &Plugins::BetterCallBliss::Jobs::_guidance_lease_registry;
    return Plugins::BetterCallBliss::Jobs::_guidance_lease_registry(@_) };
ok(!$registry_factory->(0), 'old optimizer cannot activate the snapshot lease path');
my $available_registry = $registry_factory->(1);
ok($available_registry && $available_registry->can('settle_from_optimizer'), 'capable optimizer may use the compatible registry');
my ($semantic_fh, $semantic_path) = tempfile(UNLINK=>1);
close $semantic_fh;
my ($prepared_fh, $prepared_path) = tempfile(UNLINK=>1);
close $prepared_fh;
my $prepared_job = {id=>'preview-test', state=>'running', request_path=>$prepared_path, semantic_path=>$semantic_path};
my $prepared_built = {request=>{job_id=>'preview-test',selection=>{guidance_as_of_unix_seconds=>100},
        artifacts=>{candidate_identities=>{path=>'/private/id',sha256=>'b' x 64}}},
    options=>{guidance_provider_policies=>{test=>{valid=>1,enabled=>1,effective=>{strength=>50}}}},
    capability=>{discovered_guidance_providers=>[{provider_id=>'test',available=>1,
        descriptor=>{native_spi=>{provider_id=>'native'},controls=>[{key=>'strength',guidance_channel=>'rating'}]}}]}};
my $prepared_registry = Plugins::BlissGuidance::ResourceLease->new;
my $saved_flag;
my $released = 0;
{
    no warnings 'redefine';
    no warnings 'once';
    local *Plugins::BetterCallBliss::Jobs::_write_json = sub {
        my ($path,$value)=@_; open my $out, '>:raw', $path or die $!;
        print {$out} JSON::PP->new->utf8->canonical->encode($value); close $out or die $!;
    };
    local *Plugins::BetterCallBliss::Jobs::_artifact_descriptor = sub { return {path=>$_[0],sha256=>'a' x 64} };
    local *Plugins::BetterCallBliss::Jobs::_remember_running = sub { $saved_flag=$_[0]{_guidance_unconfirmed_readers}; return 1 };
    local *Plugins::BetterCallBliss::GuidanceProviderDiscovery::native_spi_config = sub {
        my ($provider,$effective,$context)=@_;
        $context->{register_resource_lease_v1}->({durable=>1,guard=>{},resources=>[$resource],artifacts=>[],release=>sub {$released++}});
        return {id=>'native',spi_version=>3,program=>'/trusted/provider',options=>{},
            resources=>[],resources_v3=>[$resource],artifacts=>[]};
    };
    my $prepare = sub { return 0 unless defined &Plugins::BetterCallBliss::Jobs::_prepare_guidance_request;
        return Plugins::BetterCallBliss::Jobs::_prepare_guidance_request(@_) };
    ok($prepare->($prepared_job,$prepared_built,{},$prepared_registry), 'job preparation binds the provider lease to the serialized request');
}
ok($saved_flag, 'job preparation persists protection before native launch');
ok($prepared_job->{_guidance_lease_coordinator}, 'job preparation retains its bound coordinator');
open my $prepared_input, '<:raw', $prepared_path or die $!;
local $/;
my $prepared_bytes = <$prepared_input>;
close $prepared_input;
$prepared_job->{artifact} = {schema_version=>1,artifact_kind=>'contextual-bridge-analysis-v1',
    job_id=>'preview-test',request_sha256=>sha256_hex($prepared_bytes),
    guidance_reader_lifecycle=>[{provider_id=>'native',state=>'reaped'}]};
ok(Plugins::BetterCallBliss::Jobs::_settle_guidance_leases($prepared_job,0), 'matching optimizer result settles the bound job lease');
is($released,1, 'provider release runs exactly once after confirmed exit');
ok(!$prepared_job->{_guidance_unconfirmed_readers}, 'confirmed result permits eventual job cleanup');
done_testing();
