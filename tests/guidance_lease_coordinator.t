use strict;
use warnings;
use Test::More;
use File::Temp qw(tempfile tempdir);
use Digest::SHA qw(sha256_hex);
use JSON::PP ();

require './BetterCallBliss/Plugins/BlissGuidance/ResourceLease.pm';
require './BetterCallBliss/Plugins/BlissGuidance/LeaseJournal.pm';
my $loaded = eval { require './BetterCallBliss/GuidanceLeaseCoordinator.pm'; 1 };
ok($loaded, 'lease coordinator is available');
unless ($loaded) { done_testing(); exit 0 }
my $probe = sub { return 0 unless Plugins::BetterCallBliss::GuidanceLeaseCoordinator->can('supports_optimizer');
    return Plugins::BetterCallBliss::GuidanceLeaseCoordinator::supports_optimizer(@_) };
ok(!$probe->('{"program":"bliss-playlist-optimizer"}'), 'older optimizer is not accepted');
ok(!$probe->('{"program":"bliss-playlist-optimizer","guidance_v3_reader_lifecycle_v1":1}'), 'numeric value cannot impersonate a JSON capability flag');
ok($probe->('{"program":"bliss-playlist-optimizer","guidance_v3_reader_lifecycle_v1":true}'), 'explicit v3 lifecycle capability is accepted');
my ($fh, $path) = tempfile(UNLINK=>1);
binmode $fh, ':raw';
my $resource = {kind=>'features',path=>'/trusted/snapshot',access=>'read_only',
    consistency=>{kind=>'snapshot',generation=>'sha256:example'}};
my $request = {job_id=>'preview-123-test',guidance_addons=>[{id=>'native',resources_v3=>[$resource],artifacts=>[]}]};
my $json = JSON::PP->new->utf8->canonical->encode($request);
print {$fh} $json; close $fh;
my $hash = sha256_hex($json);
my $released = 0;
my $registry = Plugins::BlissGuidance::ResourceLease->new;
ok($registry->hold('lease-1',{durable=>1,guard=>{},resources=>[$resource],artifacts=>[],release=>sub {$released++}},[$resource],[]),
    'fixture lease is held');
my $journal = Plugins::BlissGuidance::LeaseJournal->new(tempdir(CLEANUP=>1));
my $coordinator = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new($registry, $journal);
ok(!$coordinator->bind('wrong-job',$path,[{lease_id=>'lease-1',provider_id=>'native'}]), 'wrong job cannot bind');
ok($coordinator->bind('preview-123-test',$path,[{lease_id=>'lease-1',provider_id=>'native',plugin_provider_id=>'fixture-provider'}]), 'exact request and descriptors bind');
my $saved = $journal->read('lease-1');
ok($saved && $saved->{binding}{request_sha256} eq $hash && $saved->{provider_id} eq 'fixture-provider',
    'the exact provider and request binding are durable before launch');
my $result = {schema_version=>1,artifact_kind=>'contextual-bridge-analysis-v1',job_id=>'preview-123-test',request_sha256=>$hash,
    guidance_reader_lifecycle=>[{provider_id=>'native',state=>'reaped'}]};
ok(!$coordinator->settle($path,{%$result,request_sha256=>'b' x 64}), 'wrong request hash does not release');
ok(!$coordinator->settle($path,{%$result,guidance_reader_lifecycle=>[{provider_id=>'native',state=>'unconfirmed'}]}), 'unconfirmed reader does not release');
is($released,0,'unsafe evidence retained the resource');
open my $changed, '>>:raw', $path or die $!; print {$changed} ' '; close $changed;
ok(!$coordinator->settle($path,$result), 'changed request bytes do not release');
open my $restore, '>:raw', $path or die $!; print {$restore} $json; close $restore;
ok($coordinator->settle($path,$result), 'matching result and request release the lease');
is($released,1,'lease is released exactly once');
ok(!$journal->read('lease-1'), 'the journal entry is removed only after confirmed release');

my $registry2 = Plugins::BlissGuidance::ResourceLease->new;
ok($registry2->hold('lease-2',{durable=>1,guard=>{},resources=>[$resource],artifacts=>[],release=>sub {$released++}},[$resource],[]),
    'second fixture lease is held');
my $coordinator2 = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new($registry2);
my $records = [{lease_id=>'lease-2',provider_id=>'native'}];
$request->{guidance_addons}[0]{resources_v3}[0] = {%$resource,path=>'/wrong'};
open my $wrong, '>:raw', $path or die $!; print {$wrong} JSON::PP->new->utf8->canonical->encode($request); close $wrong;
ok(!$coordinator2->bind('preview-123-test',$path,$records), 'substituted snapshot cannot bind');
$request->{guidance_addons}[0]{resources_v3}[0] = $resource;
push @{$request->{guidance_addons}}, $request->{guidance_addons}[0];
open my $duplicate, '>:raw', $path or die $!; print {$duplicate} JSON::PP->new->utf8->canonical->encode($request); close $duplicate;
ok(!$coordinator2->bind('preview-123-test',$path,$records), 'duplicate native identities cannot bind');
is($released,1,'rejected bindings do not release or misattribute the resource');

# A successful result may prove only one of several provider readers exited.
# Releasing all leases, or forgetting the unresolved lease, risks deleting an
# immutable snapshot while its reader is still running.
{
    my ($multi_fh, $multi_path) = tempfile(UNLINK=>1);
    binmode $multi_fh, ':raw';
    my $resource_a = {%$resource, path=>'/trusted/provider-a'};
    my $resource_b = {%$resource, path=>'/trusted/provider-b'};
    my $multi_request = {job_id=>'preview-multi', guidance_addons=>[
        {id=>'provider-a',resources_v3=>[$resource_a],artifacts=>[]},
        {id=>'provider-b',resources_v3=>[$resource_b],artifacts=>[]},
    ]};
    my $multi_json = JSON::PP->new->utf8->canonical->encode($multi_request);
    print {$multi_fh} $multi_json; close $multi_fh;
    my $multi_registry = Plugins::BlissGuidance::ResourceLease->new;
    my ($released_a, $released_b) = (0, 0);
    ok($multi_registry->hold('lease-a',{durable=>1,guard=>{},resources=>[$resource_a],artifacts=>[],release=>sub {$released_a++}},[$resource_a],[]),
        'first independent provider lease is held');
    ok($multi_registry->hold('lease-b',{durable=>1,guard=>{},resources=>[$resource_b],artifacts=>[],release=>sub {$released_b++}},[$resource_b],[]),
        'second independent provider lease is held');
    my $multi = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new($multi_registry);
    ok($multi->bind('preview-multi',$multi_path,[
        {lease_id=>'lease-a',provider_id=>'provider-a'},
        {lease_id=>'lease-b',provider_id=>'provider-b'},
    ]), 'both leases bind to the same frozen job request');
    my $multi_result = {schema_version=>1,artifact_kind=>'contextual-bridge-analysis-v1',
        job_id=>'preview-multi',request_sha256=>sha256_hex($multi_json),
        guidance_reader_lifecycle=>[
            {provider_id=>'provider-a',state=>'not_started'},
            {provider_id=>'provider-b',state=>'unconfirmed'},
        ]};
    ok(!$multi->settle($multi_path,$multi_result), 'partial proof does not settle the whole job');
    is($released_a,1,'confirmed absence of a reader releases only its own resource');
    is($released_b,0,'unconfirmed reader retains its resource');
    $multi_result->{guidance_reader_lifecycle}[1]{state} = 'reaped';
    ok($multi->settle($multi_path,$multi_result), 'later proof settles the remaining lease');
    is($released_a,1,'already released lease is not released twice');
    is($released_b,1,'remaining lease releases exactly once');
}

# Two simultaneous jobs may use the same provider ID. Reader proof for one
# job must never release the other job's lease.
{
    my $shared_registry = Plugins::BlissGuidance::ResourceLease->new;
    my (%coordinators, %paths, %results, %counts);
    for my $job (qw(preview-job-one preview-job-two)) {
        my ($job_fh, $job_path) = tempfile(UNLINK=>1);
        binmode $job_fh, ':raw';
        my $job_request = {job_id=>$job, guidance_addons=>[
            {id=>'shared-provider', resources_v3=>[$resource], artifacts=>[]},
        ]};
        my $job_json = JSON::PP->new->utf8->canonical->encode($job_request);
        print {$job_fh} $job_json; close $job_fh;
        my $lease_id = 'lease-' . $job;
        ok($shared_registry->hold($lease_id,{durable=>1,guard=>{},resources=>[$resource],artifacts=>[],
            release=>sub {$counts{$job}++}},[$resource],[]), "$job has its own lease");
        my $coordinator = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new($shared_registry);
        ok($coordinator->bind($job,$job_path,[{lease_id=>$lease_id,provider_id=>'shared-provider'}]),
            "$job binds its own request");
        $coordinators{$job} = $coordinator;
        $paths{$job} = $job_path;
        $results{$job} = {schema_version=>1,artifact_kind=>'contextual-bridge-analysis-v1',
            job_id=>$job,request_sha256=>sha256_hex($job_json),
            guidance_reader_lifecycle=>[{provider_id=>'shared-provider',state=>'reaped'}]};
    }
    ok(!$coordinators{'preview-job-two'}->settle($paths{'preview-job-two'},$results{'preview-job-one'}),
        'one job cannot settle another job with the same provider ID');
    is($counts{'preview-job-two'} || 0,0,'other job resource remains held');
    ok($coordinators{'preview-job-one'}->settle($paths{'preview-job-one'},$results{'preview-job-one'}),
        'first job settles using its own proof');
    is($counts{'preview-job-one'},1,'first job releases its lease exactly once');
    is($counts{'preview-job-two'} || 0,0,'first job release does not release the second');
    ok($coordinators{'preview-job-two'}->settle($paths{'preview-job-two'},$results{'preview-job-two'}),
        'second job subsequently settles using its own proof');
    is($counts{'preview-job-two'},1,'second job releases its own lease exactly once');
}
{
    my $journal2 = Plugins::BlissGuidance::LeaseJournal->new(tempdir(CLEANUP=>1));
    my ($input, $input_path) = tempfile(UNLINK=>1);
    binmode $input, ':raw';
    my $artifact = {kind=>'fixture',path=>'/private/evidence',sha256=>'a' x 64};
    my $encoded = JSON::PP->new->canonical->utf8->encode({job_id=>'preview-recover',guidance_addons=>[
        {id=>'fixture-native',resources_v3=>[],artifacts=>[$artifact]}]});
    print {$input} $encoded; close $input;
    my $binding = {job_id=>'preview-recover',provider_id=>'fixture-native',request_sha256=>sha256_hex($encoded)};
    ok($journal2->create('recover-one',{provider_id=>'fixture-provider',native_provider_id=>'fixture-native',
        resources=>[],artifacts=>[$artifact],binding=>$binding}), 'restart fixture is durable');
    my ($released_recovery,$called)=(0,0);
    my $recover = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new(Plugins::BlissGuidance::ResourceLease->new,$journal2);
    my $resolver = sub { $called++; return {durable=>1,guard=>{},resources=>[],artifacts=>[$artifact],release=>sub {$released_recovery++}} };
    my $proof = {schema_version=>1,artifact_kind=>'adaptive-route-v1',job_id=>'preview-recover',
        request_sha256=>sha256_hex($encoded),guidance_reader_lifecycle=>[{provider_id=>'fixture-native',state=>'unconfirmed'}]};
    my $method = $recover->can('recover');
    open my $tamper, '>>:raw', $input_path or die $!; print {$tamper} ' '; close $tamper;
    ok(!$method || !$method->($recover,'recover-one',$input_path,$proof,$resolver), 'changed request bytes cannot drive recovery');
    is($called,0,'a changed request is rejected before resolving the provider');
    open my $restore_input, '>:raw', $input_path or die $!; print {$restore_input} $encoded; close $restore_input;
    ok(!$method || !$method->($recover,'recover-one',$input_path,$proof,$resolver), 'restart does not release an unconfirmed reader');
    is($released_recovery,0,'unconfirmed restart preserves the provider artifact');
    ok($journal2->read('recover-one'), 'unconfirmed recovery preserves the journal');
    $proof->{guidance_reader_lifecycle}[0]{state}='reaped';
    ok($method && $method->($recover,'recover-one',$input_path,$proof,$resolver), 'restart accepts matching reader proof');
    is($released_recovery,1,'provider artifact is released once after proof');
    ok(!$journal2->read('recover-one'), 'successful recovery removes the journal record');
}
{
    my $journal3 = Plugins::BlissGuidance::LeaseJournal->new(tempdir(CLEANUP=>1));
    my $coordinator3 = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new(
        Plugins::BlissGuidance::ResourceLease->new,$journal3);
    my $entry = {provider_id=>'fixture-provider',native_provider_id=>'fixture-native',resources=>[],artifacts=>[],
        binding=>{job_id=>'preview-one',provider_id=>'fixture-native',request_sha256=>'a' x 64}};
    ok($journal3->create('one',$entry), 'unstarted cleanup fixture recorded');
    ok($journal3->create('other',{%$entry,binding=>{%{$entry->{binding}},job_id=>'preview-other'}}),
        'different job fixture recorded');
    my $clear = $coordinator3->can('clear_unstarted_journal');
    ok($clear && !$clear->($coordinator3,'preview-one'), 'different job prevents journal cleanup');
    ok($journal3->read('one') && $journal3->read('other'), 'mismatch preserves every journal record');
    ok($journal3->remove('other'), 'different job fixture removed separately');
    ok($clear && $clear->($coordinator3,'preview-one'), 'matching unstarted journal is cleared');
    ok(!$journal3->read('one'), 'confirmed unstarted journal record is removed');
}
{
    open my $restore_journal_request, '>:raw', $path or die $!;
    print {$restore_journal_request} $json; close $restore_journal_request;
    my $registry4 = Plugins::BlissGuidance::ResourceLease->new;
    my $count = 0;
    ok($registry4->hold('lease-journal',{durable=>1,guard=>{},resources=>[$resource],artifacts=>[],release=>sub {$count++}},[$resource],[]),
        'journal cleanup retry fixture holds a lease');
    my $journal4 = Plugins::BlissGuidance::LeaseJournal->new(tempdir(CLEANUP=>1));
    my $coord4 = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new($registry4,$journal4);
    ok($coord4->bind('preview-123-test',$path,[{lease_id=>'lease-journal',provider_id=>'native',plugin_provider_id=>'fixture-provider'}]),
        'journal cleanup retry fixture binds');
    my $real_remove = Plugins::BlissGuidance::LeaseJournal->can('remove');
    my $remove_attempts = 0;
    no warnings 'redefine';
    local *Plugins::BlissGuidance::LeaseJournal::remove = sub {
        return 0 if ++$remove_attempts == 1;
        return $real_remove->(@_);
    };
    ok(!$coord4->settle($path,$result),'journal removal failure keeps settlement pending');
    is($count,1,'provider is released once before journal removal');
    ok($coord4->retryable($path,$result),'confirmed result allows a journal retry');
    ok(!$coord4->retryable($path,{%$result,guidance_reader_lifecycle=>[{provider_id=>'native',state=>'unconfirmed'}]}),
        'unconfirmed reader does not trigger a retry timer');
    ok(!$coord4->retryable($path,{%$result,request_sha256=>'b' x 64}),
        'mismatched request cannot trigger a retry timer');
    ok($coord4->settle($path,$result),'journal removal can be retried after provider release');
    is($count,1,'journal retry does not release the provider twice');
}
done_testing();
