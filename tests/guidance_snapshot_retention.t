use strict;
use warnings;
use Test::More;
use File::Temp qw(tempfile);
use JSON::PP ();

BEGIN {
    package main;
    sub ISWINDOWS () { 0 }
    sub DEBUGLOG () { 0 }
    sub INFOLOG () { 0 }
    package JSON::XS;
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
        Plugins/BetterCallBliss/UserNotification.pm
    )) { $INC{$module} = __FILE__ }
}
require './BetterCallBliss/Jobs.pm';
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
done_testing();
