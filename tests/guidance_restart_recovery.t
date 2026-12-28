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
}
done_testing();
