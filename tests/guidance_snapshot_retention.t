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
    sub info {}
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
require './BetterCallBliss/GuidancePreparation.pm';
$INC{'Plugins/BetterCallBliss/GuidancePreparation.pm'} = __FILE__;
require './BetterCallBliss/Plugins/BlissGuidance/ResourceLease.pm';
$INC{'Plugins/BlissGuidance/ResourceLease.pm'} = __FILE__;
require './BetterCallBliss/Plugins/BlissGuidance/LeaseJournal.pm';
$INC{'Plugins/BlissGuidance/LeaseJournal.pm'} = __FILE__;
require './BetterCallBliss/GuidanceLeaseCoordinator.pm';
$INC{'Plugins/BetterCallBliss/GuidanceLeaseCoordinator.pm'} = __FILE__;
require './BetterCallBliss/GuidanceRestartRecovery.pm';
$INC{'Plugins/BetterCallBliss/GuidanceRestartRecovery.pm'} = __FILE__;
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
my $records = [{lease_id=>'lease-1',provider_id=>'native',plugin_provider_id=>'fixture-provider'}];
ok(!Plugins::BetterCallBliss::Jobs::_bind_guidance_leases($launch_job,$registry,{}),
    'malformed lease records cannot be treated as no leases');
my $persisted;
my $lease_journal = Plugins::BlissGuidance::LeaseJournal->new(File::Temp::tempdir(CLEANUP=>1));
{
    no warnings 'redefine';
    local *Plugins::BetterCallBliss::Jobs::_remember_running = sub { $persisted = $_[0]{_guidance_unconfirmed_readers}; return 1 };
    local *Plugins::BetterCallBliss::Jobs::_guidance_journal = sub { $lease_journal };
    my $bind = sub { return 0 unless defined &Plugins::BetterCallBliss::Jobs::_bind_guidance_leases;
        return Plugins::BetterCallBliss::Jobs::_bind_guidance_leases(@_) };
    ok($bind->($launch_job,$registry,$records), 'exact lease and request bind before launch');
}
ok($persisted, 'unconfirmed-reader protection is persisted before binding permits launch');
ok($lease_journal->read('lease-1'), 'the lease binding is journalled before optimizer launch');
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
{
    no warnings 'once';
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Plugins::BetterCallBliss::GuidanceProviderDiscovery::acquire_artifacts = sub {
        my ($provider,$effective,$context,$done) = @_;
        is($context->{job_id},'preview-test','preparation receives frozen optimizer job ID');
        is($context->{selected_channels}[0]{channel},'rating','only an active provider channel is acquired');
        $done->({available=>1, artifacts=>[{kind=>'opaque',path=>'/private/artifact',sha256=>'a' x 64}]});
    };
    my $called;
    Plugins::BetterCallBliss::Jobs::_acquire_guidance_plan($prepared_built, sub {1}, sub { $called++ });
    is($called,1,'generic acquisition resumes the job exactly once');
}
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
        is($context->{provider_artifacts}[0]{path},'/private/artifact','factory receives acquired artifacts from its own job');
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

# Exercise the real job/coordinator/registry boundary with partial proof from
# two providers. A snapshot must survive until the last reader is confirmed.
{
    my ($multi_fh, $multi_path) = tempfile(UNLINK=>1);
    binmode $multi_fh, ':raw';
    my $resource_a = {%$resource, path=>'/trusted/provider-a'};
    my $resource_b = {%$resource, path=>'/trusted/provider-b'};
    my $multi_request = {job_id=>'preview-partial',guidance_addons=>[
        {id=>'provider-a',resources_v3=>[$resource_a],artifacts=>[]},
        {id=>'provider-b',resources_v3=>[$resource_b],artifacts=>[]},
    ]};
    my $multi_bytes = JSON::PP->new->utf8->canonical->encode($multi_request);
    print {$multi_fh} $multi_bytes; close $multi_fh;
    my $multi_registry = Plugins::BlissGuidance::ResourceLease->new;
    my ($released_a,$released_b) = (0,0);
    ok($multi_registry->hold('lease-a',{durable=>1,guard=>{},resources=>[$resource_a],artifacts=>[],release=>sub {$released_a++}},[$resource_a],[]),
        'partial job holds first lease');
    ok($multi_registry->hold('lease-b',{durable=>1,guard=>{},resources=>[$resource_b],artifacts=>[],release=>sub {$released_b++}},[$resource_b],[]),
        'partial job holds second lease');
    my $multi_snapshot = bless {}, 'SnapshotFixture';
    my $multi_job = {id=>'preview-partial',state=>'running',request_path=>$multi_path,
        _scan_snapshot_process=>$multi_snapshot};
    {
        no warnings 'redefine';
        local *Plugins::BetterCallBliss::Jobs::_remember_running = sub { 1 };
        my $journal = Plugins::BlissGuidance::LeaseJournal->new(File::Temp::tempdir(CLEANUP=>1));
        local *Plugins::BetterCallBliss::Jobs::_guidance_journal = sub { $journal };
        ok(Plugins::BetterCallBliss::Jobs::_bind_guidance_leases($multi_job,$multi_registry,[
            {lease_id=>'lease-a',provider_id=>'provider-a',plugin_provider_id=>'fixture-a'},
            {lease_id=>'lease-b',provider_id=>'provider-b',plugin_provider_id=>'fixture-b'},
        ]), 'partial job binds both leases before launch');
    }
    $multi_job->{artifact} = {schema_version=>1,artifact_kind=>'contextual-bridge-analysis-v1',
        job_id=>'preview-partial',request_sha256=>sha256_hex($multi_bytes),
        guidance_reader_lifecycle=>[
            {provider_id=>'provider-a',state=>'reaped'},
            {provider_id=>'provider-b',state=>'unconfirmed'},
        ]};
    ok(!Plugins::BetterCallBliss::Jobs::_settle_guidance_leases($multi_job,0),
        'partial reader proof keeps the job unsettled');
    is($released_a,1,'confirmed provider releases its lease');
    is($released_b,0,'unconfirmed provider retains its lease');
    Plugins::BetterCallBliss::Jobs::_cleanup_scan_snapshot($multi_job);
    ok(!$multi_snapshot->{cleaned},'scan snapshot remains available to the unconfirmed reader');
    $multi_job->{artifact}{guidance_reader_lifecycle}[1]{state} = 'reaped';
    ok(Plugins::BetterCallBliss::Jobs::_settle_guidance_leases($multi_job,0),
        'job settles after every reader has proof');
    is($released_b,1,'last lease releases exactly once');
    Plugins::BetterCallBliss::Jobs::_cleanup_scan_snapshot($multi_job);
    is($multi_snapshot->{cleaned},1,'scan snapshot can be removed after all readers exit');
}
SKIP: {
    my $root = $ENV{BLISS_BCB_TEST_NATIVE_ROOT};
    my $optimizer = $ENV{BLISS_BCB_TEST_OPTIMIZER};
    skip 'requires native optimizer integration fixture', 1 unless $root && $optimizer;
    subtest 'real bridge with third-party acquisition and immutable reader' => sub {
        require Cwd;
        $INC{'Slim/Utils/PluginManager.pm'} = __FILE__;
        require './BetterCallBliss/GuidanceProviderDiscovery.pm';
        my $old = Cwd::getcwd();
        chdir $root or die $!;
        my $dir = File::Temp->newdir('bcb-guidance-XXXXXX',DIR=>'.');
        my $json = JSON::PP->new->canonical->utf8;
        my $write = sub {
            my ($path,$data) = @_;
            my $bytes = $json->encode($data);
            open my $fh, '>:raw', $path or die $!;
            print {$fh} $bytes;
            close $fh or die $!;
            return {path=>$path,sha256=>sha256_hex($bytes),schema_identity=>$data->{schema_identity}};
        };
        open my $fh, '<:raw','fixtures/synthetic/fixed-gap-count-request.json' or die $!;
        my $request = $json->decode(do { local $/; <$fh> });
        close $fh;
        my $cache_id = 'synthetic-db';
        $request->{artifacts}{database}{cache_identity} = $cache_id;
        $request->{selection} = {variation_percent=>0,generation_seed=>20260721,guidance_as_of_unix_seconds=>100};
        $request->{artifacts}{local_candidate_inventory} = $write->("$dir/rows.json",{
            schema_identity=>'lms-local-candidate-inventory-v1',database_cache_identity=>$cache_id,allowed_row_ids=>[1..18]});
        $request->{artifacts}{candidate_identities} = $write->("$dir/candidates.json",{
            schema_identity=>'eligible-candidate-identities-v1',database_cache_identity=>$cache_id,
            candidates=>[map {+{row_id=>$_, candidate_id=>"bliss-row-$_", lms_urlmd5=>sprintf('%032x',$_)}} 1..18]});
        my $provider = {module=>'ExternalRatings',provider_id=>'external-ratings',available=>1,
            descriptor=>{native_spi=>{provider_id=>'opaque-native',spi_version=>3},
                controls=>[{key=>'strength',guidance_channel=>'track',guidance_policy=>'bounded_influence'}]}};
        my $built = {request=>$request,capability=>{discovered_guidance_providers=>[$provider]},
            options=>{guidance_provider_policies=>{'external-ratings'=>{valid=>1,enabled=>1,effective=>{strength=>50}}}}};
        my ($ready,$cleanup);
        no warnings 'once';
        local *Slim::Utils::Timers::setTimer = sub {};
        local *ExternalRatings::guidance_provider_acquire_artifacts_v1 = sub {
            my ($class,$policy,$context,$done) = @_;
            my $meta = $write->("$dir/ratings.json",{schema_identity=>'scores-v1',job_id=>$context->{job_id}});
            $done->({available=>1,artifacts=>[{kind=>'scores-v1',path=>$meta->{path},sha256=>$meta->{sha256}}],
                artifact_lease_v1=>{durable=>1,guard=>{},release=>sub { $cleanup++ }}});
        };
        local *ExternalRatings::guidance_provider_native_spi_config_v1 = sub {
            my ($class,$policy,$context) = @_;
            my $lease = $context->{provider_artifact_lease_v1};
            my $files = $context->{provider_artifacts};
            my $snapshot = {kind=>'scores',path=>$files->[0]{path},access=>'read_only',
                consistency=>{kind=>'snapshot',generation=>'sha256:'.$files->[0]{sha256}}};
            $context->{register_resource_lease_v1}->({%$lease,resources=>[$snapshot],artifacts=>$files});
            return {id=>'opaque-native',spi_version=>3,program=>'python',
                args=>['fixtures/synthetic/guidance-v3-target-provider.py','opaque-native'],
                timeout_ms=>5000,options=>{expected_resource=>$snapshot},resources=>[],resources_v3=>[$snapshot],artifacts=>$files};
        };
        Plugins::BetterCallBliss::Jobs::_acquire_guidance_plan($built, sub {1}, sub { $ready++ });
        is($ready,1,'provider acquisition completed once');
        my $job = {id=>$request->{job_id},semantic_path=>"$dir/semantic.json",request_path=>"$dir/request.json"};
        local *Plugins::BetterCallBliss::Jobs::_write_json = $write;
        local *Plugins::BetterCallBliss::Jobs::_artifact_descriptor = sub { return {path=>$_[0],sha256=>'a' x 64} };
        local *Plugins::BetterCallBliss::Jobs::_remember_running = sub { 1 };
        ok(Plugins::BetterCallBliss::Jobs::_prepare_guidance_request($job,$built,{},Plugins::BlissGuidance::ResourceLease->new),
            'factory output bound to request');
        ok($job->{_guidance_unconfirmed_readers} && !$cleanup,'private resource remains held before launch');
        open my $native, '-|', $optimizer,'bridge','--request',$job->{request_path},'--trusted-request' or die $!;
        my $bytes = do { local $/; <$native> };
        close $native;
        my $exit = $?;
        is($exit,0,'real bridge job succeeds');
        $job->{artifact} = $bytes ? $json->decode($bytes) : {};
        my $diag = $job->{artifact}{guidance_addon_diagnostics}[0] || {};
        ok($diag->{accepted_signals} && $diag->{score_batches},'unfamiliar provider contributes to native scoring');
        ok(!$cleanup,'process return alone does not release the artifact');
        ok(Plugins::BetterCallBliss::Jobs::_settle_guidance_leases($job,$exit),'verified native result settles lease');
        is($cleanup,1,'only confirmed reader completion releases the artifact');
        undef $dir;
        chdir $old or die $!;
    };
}
{
    my $root = File::Temp::tempdir(CLEANUP=>1);
    my $dir = "$root/preview-123-recover";
    File::Path::make_path("$dir/guidance-leases");
    my $artifact = {kind=>'fixture',path=>'/private/evidence',sha256=>'a' x 64};
    my $json = JSON::PP->new->canonical->utf8;
    my $request = $json->encode({job_id=>'preview-123-recover',guidance_addons=>[
        {id=>'fixture-native',resources_v3=>[],artifacts=>[$artifact]}]});
    open my $req, '>:raw', "$dir/request.json" or die $!; print {$req} $request; close $req;
    my $hash = sha256_hex($request);
    my $proof = {schema_version=>1,artifact_kind=>'adaptive-route-v1',job_id=>'preview-123-recover',
        request_sha256=>$hash,guidance_reader_lifecycle=>[{provider_id=>'fixture-native',state=>'reaped'}]};
    open my $out, '>:raw', "$dir/result.json" or die $!; print {$out} $json->encode($proof); close $out;
    my $journal = Plugins::BlissGuidance::LeaseJournal->new("$dir/guidance-leases");
    ok($journal->create('fixture',{provider_id=>'fixture-provider',native_provider_id=>'fixture-native',
        resources=>[],artifacts=>[$artifact],binding=>{job_id=>'preview-123-recover',
        provider_id=>'fixture-native',request_sha256=>$hash}}), 'startup recovery fixture is journalled');
    my $released = 0;
    no warnings 'redefine';
    local *Plugins::BetterCallBliss::GuidanceProviderDiscovery::discover = sub { return {providers=>[
        {available=>1,provider_id=>'fixture-provider',descriptor=>{native_spi=>{provider_id=>'fixture-native'}}}]} };
    local *Plugins::BetterCallBliss::GuidanceProviderDiscovery::recover_lease = sub {
        return {durable=>1,guard=>{},resources=>[],artifacts=>[$artifact],release=>sub {$released++}};
    };
    if ($^O eq 'MSWin32') {
        ok(!Plugins::BetterCallBliss::Jobs::_recover_guidance_job({id=>'preview-123-recover'},$root),
            'startup recovery is disabled without Windows lock proof');
    } else {
        ok(Plugins::BetterCallBliss::Jobs::_recover_guidance_job({id=>'preview-123-recover'},$root),
            'startup reconnects a matching provider and recovers the completed lease');
        is($released,1,'startup recovery invokes the provider-owned release');
    }
}
{
    no warnings 'redefine';
    my $registry = Plugins::BlissGuidance::ResourceLease->new;
    my $released = 0;
    local *Plugins::BetterCallBliss::Jobs::_guidance_lease_registry = sub {$registry};
    local *Plugins::BetterCallBliss::Jobs::_prepare_guidance_request = sub {
        $registry->hold('before-launch',{durable=>1,guard=>{},resources=>[],artifacts=>[],release=>sub {$released++}},[],[]);
        die 'pre-launch preparation failed';
    };
    my $ok = eval { Plugins::BetterCallBliss::Jobs::_launch_optimizer({}, {}, {}); 1 };
    ok(!$ok, 'optimizer preparation failure is propagated');
    is($released,1, 'a lease acquired before a proven pre-launch failure is released');
}
{
    no warnings 'redefine';
    my $dir = File::Temp::tempdir(CLEANUP=>1);
    my $registry = Plugins::BlissGuidance::ResourceLease->new;
    my $released = 0;
    local *Plugins::BetterCallBliss::Jobs::_guidance_lease_registry = sub {$registry};
    local *Plugins::BetterCallBliss::Jobs::_prepare_guidance_request = sub {
        $registry->hold('possibly-running',{durable=>1,guard=>{},resources=>[],artifacts=>[],release=>sub {$released++}},[],[]);
        return 1;
    };
    local *Plugins::BetterCallBliss::Jobs::_remember_running = sub {1};
    local *Plugins::BetterCallBliss::Jobs::_with_guidance_process_environment = sub {$_[2]->()};
    local *Proc::Background::new = sub {die 'ambiguous launcher failure'};
    my $ok = eval { Plugins::BetterCallBliss::Jobs::_launch_optimizer(
        {result_path=>"$dir/result",stderr_path=>"$dir/stderr",request_path=>"$dir/request",native_command=>'bridge'}, {}, {}); 1 };
    ok(!$ok, 'ambiguous optimizer launch failure is propagated');
    is($released,0, 'a possibly started optimizer never releases its lease without proof');
}
{
    no warnings 'redefine';
    my $registry = Plugins::BlissGuidance::ResourceLease->new;
    my ($released,$fail,@timers) = (0,1);
    local *Plugins::BetterCallBliss::Jobs::_guidance_lease_registry = sub {$registry};
    local *Plugins::BetterCallBliss::Jobs::_prepare_guidance_request = sub {
        $registry->hold('retry-unstarted',{durable=>1,guard=>{},resources=>[],artifacts=>[],
            release=>sub {die 'temporary' if $fail; $released++}},[],[]);
        die 'pre-launch failure';
    };
    local *Slim::Utils::Timers::setTimer = sub {push @timers, [@_]};
    my $job = {state=>'failed'};
    eval { Plugins::BetterCallBliss::Jobs::_launch_optimizer($job, {}, {}) };
    ok($job->{_guidance_unconfirmed_readers}, 'failed provider cleanup remains protected');
    is($released,0, 'failed provider release has not succeeded');
    ok(@timers, 'failed unstarted lease cleanup schedules a bounded retry');
    $fail = 0;
    my $retry = Plugins::BetterCallBliss::Jobs->can('_retry_unstarted_guidance');
    $retry->($job,10) if $retry;
    is($released,1, 'a later cleanup retry releases the known-unstarted lease');
    ok(!$job->{_guidance_unconfirmed_readers}, 'successful retry clears cleanup protection');
}
is(Plugins::BetterCallBliss::Jobs::_guidance_recovery_next_delay(10),20,
    'orphan lease recovery backs off after an unavailable proof');
is(Plugins::BetterCallBliss::Jobs::_guidance_recovery_next_delay(1800),3600,
    'orphan lease recovery caps retries at one hour');
is(Plugins::BetterCallBliss::Jobs::_guidance_recovery_next_delay(3600),3600,
    'orphan lease recovery remains bounded while awaiting late proof');
{
    package RecoverySaveHistoryFixture;
    sub save {
        my ($self,$job)=@_;
        $self->{attempts}++;
        die 'temporary history failure' if $self->{attempts} == 1;
        $self->{saved} = {%$job};
        return 1;
    }
}
{
    no warnings 'redefine';
    my $history = bless {}, 'RecoverySaveHistoryFixture';
    my $job = {id=>'preview-123-recover',_guidance_recovery_pending=>1,_guidance_unconfirmed_readers=>1};
    my $recoveries = 0;
    local *Plugins::BetterCallBliss::Jobs::_recover_guidance_job = sub {$recoveries++; return 1};
    my $prepare = Plugins::BetterCallBliss::Jobs->can('_prepare_recovered_guidance');
    my $save = Plugins::BetterCallBliss::Jobs->can('_save_recovered_guidance');
    ok($prepare && $save, 'history recovery provides a retryable persistence boundary');
    if ($prepare && $save) {
        ok($prepare->($job), 'first attempt recovers the provider lease');
        ok(!$save->($job,$history), 'failed history save retains recovery protection');
        ok($job->{_guidance_unconfirmed_readers} && $job->{_guidance_recovery_pending},
            'history failure keeps job and artifacts protected');
        ok($prepare->($job), 'the recovered state can be saved again');
        is($recoveries,1, 'saving again does not release the provider a second time');
        ok($save->($job,$history), 'later history save succeeds');
        ok(!$job->{_guidance_unconfirmed_readers} && !$job->{_guidance_recovery_pending},
            'successful persistence clears protection');
        ok(!$history->{saved}{_guidance_unconfirmed_readers}, 'persisted history records completed recovery');
    }
}
done_testing();
