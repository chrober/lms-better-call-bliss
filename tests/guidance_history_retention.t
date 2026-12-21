use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP ();

BEGIN {
    package JSON::XS;
    our @ISA = ('JSON::PP');
    sub is_bool { JSON::PP::is_bool($_[0]) }
    $INC{'JSON/XS.pm'} = __FILE__;
}
require './BetterCallBliss/JobHistory.pm';

my $root = tempdir(CLEANUP=>1);
my $id = 'preview-1000-lease';
make_path("$root/$id");
open my $private, '>', "$root/$id/private-artifact" or die $!;
print {$private} 'held';
close $private or die $!;
my $history = Plugins::BetterCallBliss::JobHistory->new($root);
$history->save({id=>$id, state=>'cancelled', started_at=>1, options=>{}, capability=>{},
    _guidance_unconfirmed_readers=>1});
my @removed = $history->prune({}, {count=>0, days=>1, now=>200000});
is_deeply(\@removed, [], 'history pruning cannot delete a job with unconfirmed guidance readers');
ok(-f "$root/$id/private-artifact", 'the job and its private artifacts survive pruning');
my ($saved) = $history->load;
ok($saved && $saved->{_guidance_unconfirmed_readers}, 'unconfirmed-reader protection survives restart');
if ($saved) {
    $saved->{_guidance_unconfirmed_readers} = 0;
    $history->save($saved);
    @removed = $history->prune({}, {count=>0, days=>1, now=>200000});
    is_deeply(\@removed, [$id], 'confirmed cleanup permits ordinary retention policy');
} else {
    fail('confirmed cleanup permits ordinary retention policy');
}

# Reloading history after a server restart must preserve unconfirmed readers
# even under multiple retention limits, without retaining unrelated jobs.
{
    my $restart_root = tempdir(CLEANUP=>1);
    my @cases = (
        ['preview-2000-failed','failed',1],
        ['preview-2001-cancelled','cancelled',1],
        ['preview-2002-ordinary','failed',0],
    );
    my $before_restart = Plugins::BetterCallBliss::JobHistory->new($restart_root);
    for my $case (@cases) {
        my ($job_id,$state,$unconfirmed) = @$case;
        make_path("$restart_root/$job_id");
        open my $artifact, '>', "$restart_root/$job_id/private-artifact" or die $!;
        print {$artifact} 'retained data'; close $artifact or die $!;
        $before_restart->save({id=>$job_id,state=>$state,started_at=>1,options=>{},capability=>{},
            _guidance_unconfirmed_readers=>$unconfirmed});
    }
    my $after_restart = Plugins::BetterCallBliss::JobHistory->new($restart_root);
    my @removed = $after_restart->prune({}, {count=>0,days=>1,max_bytes=>1,now=>200000});
    is_deeply(\@removed,['preview-2002-ordinary'],
        'retention pressure removes only the unrelated unprotected job after reload');
    ok(-f "$restart_root/preview-2000-failed/private-artifact",'failed job retains unconfirmed reader artifacts');
    ok(-f "$restart_root/preview-2001-cancelled/private-artifact",'cancelled job retains unconfirmed reader artifacts');
    ok(!-d "$restart_root/preview-2002-ordinary",'ordinary old job remains eligible for deletion');
    my @remaining = $after_restart->load;
    is(scalar @remaining,2,'both protected jobs survive history reload and pruning');
    ok(!grep(!$_->{_guidance_unconfirmed_readers}, @remaining),'both retained records remain protected');
}
done_testing();
