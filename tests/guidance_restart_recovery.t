use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use Fcntl qw(:flock);
use Digest::SHA qw(sha256_hex);
use JSON::PP ();

require './BetterCallBliss/Plugins/BlissGuidance/ResourceLease.pm';
require './BetterCallBliss/Plugins/BlissGuidance/LeaseJournal.pm';
require './BetterCallBliss/GuidanceLeaseCoordinator.pm';
require './BetterCallBliss/GuidanceRestartRecovery.pm';

my $dir = tempdir(CLEANUP => 1);
my $journal = Plugins::BlissGuidance::LeaseJournal->new($dir);
my $request_path = File::Spec->catfile($dir, 'request');
my $result_path = File::Spec->catfile($dir, 'result');
my $artifact = {kind=>'fixture',path=>'/private/evidence',sha256=>'a' x 64};
my $json = JSON::PP->new->canonical->utf8;
my $request = $json->encode({job_id=>'preview-restart',guidance_addons=>[
    {id=>'native',resources_v3=>[],artifacts=>[$artifact]}]});
open my $request_fh, '>:raw', $request_path or die $!;
print {$request_fh} $request; close $request_fh;
my $hash = sha256_hex($request);
ok($journal->create('lease', {provider_id=>'public',native_provider_id=>'native',resources=>[],
    artifacts=>[$artifact],binding=>{job_id=>'preview-restart',provider_id=>'native',request_sha256=>$hash}}), 'journal saved');
my $proof = {schema_version=>1,artifact_kind=>'adaptive-route-v1',job_id=>'preview-restart',request_sha256=>$hash,
    guidance_reader_lifecycle=>[{provider_id=>'native',state=>'reaped'}]};
my $released = 0;
my $resolve = sub { return {durable=>1,guard=>{},resources=>[],artifacts=>[$artifact],release=>sub {$released++}} };
my $coordinator = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new(Plugins::BlissGuidance::ResourceLease->new,$journal);
my $run = sub { Plugins::BetterCallBliss::GuidanceRestartRecovery::recover(
    $coordinator,$journal,'preview-restart',$request_path,$result_path,$resolve) };
ok(!$run->(), 'missing result is not proof');
open my $out, '>:raw', $result_path or die $!; print {$out} '{'; close $out;
ok(!$run->(), 'partial result is not proof');
open $out, '>:raw', $result_path or die $!; print {$out} $json->encode($proof); close $out;
if ($^O eq 'MSWin32') {
    ok(!$run->(), 'Windows recovery fails closed without inherited lock guarantee');
} else {
    open my $lock, '+<:raw', $result_path or die $!;
    flock($lock, LOCK_EX|LOCK_NB) or die $!;
    ok(!$run->(), 'active writer prevents recovery');
    close $lock;
    my $bad = {%$proof,job_id=>'wrong'};
    open $out, '>:raw', $result_path or die $!; print {$out} $json->encode($bad); close $out;
    ok(!$run->(), 'result for another job is rejected');
    is($released,0,'no release without exact proof');
    open $out, '>:raw', $result_path or die $!; print {$out} $json->encode($proof); close $out;
    my $corrupt_path = File::Spec->catfile($dir, 'partial.json');
    open my $corrupt, '>:raw', $corrupt_path or die $!; print {$corrupt} '{'; close $corrupt;
    ok(!$run->(), 'an incomplete second journal record prevents any release');
    is($released,0,'the valid lease is retained while the journal is incomplete');
    unlink $corrupt_path or die $!;
    SKIP: {
        skip 'fork unavailable', 2 if $^O eq 'MSWin32';
        pipe(my $parent, my $child) or die $!;
        my $pid = fork();
        skip 'fork unavailable', 2 unless defined $pid;
        if (!$pid) {
            close $parent;
            open my $writer, '+<:raw', $result_path or die $!;
            flock($writer, LOCK_EX) or die $!;
            print {$child} "ready\n"; close $child;
            sleep 30;
            exit 0;
        }
        close $child;
        my $ready = <$parent>; close $parent;
        ok(defined($ready) && !$run->(), 'a separate live process retaining the result lock prevents recovery');
        kill 'KILL', $pid;
        waitpid($pid, 0);
        ok($? != 0, 'writer termination is observed by the test harness');
    }
    ok($run->(), 'matching completed result settles the journal after restart');
    is($released,1,'provider controls release');
    ok(!$journal->read('lease'),'settled record removed');
    my $after_restart = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new(
        Plugins::BlissGuidance::ResourceLease->new,$journal);
    ok(Plugins::BetterCallBliss::GuidanceRestartRecovery::recover(
        $after_restart,$journal,'preview-restart',$request_path,$result_path,$resolve),
        'durable completed recovery can be reconciled again after a history save failure');
    is($released,1,'reconciling completed recovery does not invoke provider release twice');
    open $out, '>:raw', $result_path or die $!;
    print {$out} $json->encode({%$proof,request_sha256=>'b' x 64}); close $out;
    ok(!Plugins::BetterCallBliss::GuidanceRestartRecovery::recover(
        $after_restart,$journal,'preview-restart',$request_path,$result_path,$resolve),
        'durable completion is not accepted for a modified result');
}
SKIP: {
    skip 'restart recovery requires inherited Unix file locks', 9 if $^O eq 'MSWin32';
    my $root = tempdir(CLEANUP=>1);
    my $j = Plugins::BlissGuidance::LeaseJournal->new($root);
    ok(!$j->ids->[0], 'empty crash fixture starts with no journal records');
    my $fresh = sub { Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new(
        Plugins::BlissGuidance::ResourceLease->new,$j) };
    ok(!Plugins::BetterCallBliss::GuidanceRestartRecovery::recover(
        $fresh->(),$j,'preview-restart',$request_path,$result_path,$resolve),
        'an empty journal alone never proves recovery');
    open my $restore, '>:raw', $result_path or die $!;
    print {$restore} $json->encode($proof); close $restore;
    ok($j->create('last-lease', {provider_id=>'public',native_provider_id=>'native',resources=>[],
        artifacts=>[$artifact],binding=>{job_id=>'preview-restart',provider_id=>'native',request_sha256=>$hash}}),
        'last lease is recorded for crash-boundary fixture');
    my $real_remove = Plugins::BlissGuidance::LeaseJournal->can('remove');
    my $fail = 1;
    no warnings 'redefine';
    local *Plugins::BlissGuidance::LeaseJournal::remove = sub {
        return 0 if $fail;
        return $real_remove->(@_);
    };
    my $before = $released;
    ok(!Plugins::BetterCallBliss::GuidanceRestartRecovery::recover(
        $fresh->(),$j,'preview-restart',$request_path,$result_path,$resolve),
        'removal failure retains the final journal record');
    is($released,$before+1,'provider releases once before the removal failure');
    ok($j->read('last-lease'), 'the durable completion marker precedes removal of the final journal record');
    $fail = 0;
    ok(Plugins::BetterCallBliss::GuidanceRestartRecovery::recover(
        $fresh->(),$j,'preview-restart',$request_path,$result_path,$resolve),
        'a fresh host finishes interrupted journal cleanup using the durable marker');
    is($released,$before+1,'restarting after the marker does not release the provider twice');
    ok(!$j->read('last-lease'),'the final journal record is removed after recovery');
}
SKIP: {
    skip 'restart recovery requires inherited Unix file locks', 4 if $^O eq 'MSWin32';
    my $root = tempdir(CLEANUP=>1);
    my $j = Plugins::BlissGuidance::LeaseJournal->new($root);
    ok($j->create('lease', {provider_id=>'public',native_provider_id=>'native',resources=>[],
        artifacts=>[$artifact],binding=>{job_id=>'preview-restart',provider_id=>'native',request_sha256=>$hash}}),
        'marker failure fixture holds a journal record');
    no warnings 'redefine';
    local *Plugins::BetterCallBliss::GuidanceRestartRecovery::_write_marker = sub {return 0};
    my $coordinator = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new(
        Plugins::BlissGuidance::ResourceLease->new,$j);
    my $before = $released;
    ok(!Plugins::BetterCallBliss::GuidanceRestartRecovery::recover(
        $coordinator,$j,'preview-restart',$request_path,$result_path,$resolve),
        'marker persistence failure leaves recovery incomplete');
    is($released,$before+1,'provider had confirmed release before marker persistence');
    ok($j->read('lease'),'marker persistence failure retains the journal record');
}
done_testing();
