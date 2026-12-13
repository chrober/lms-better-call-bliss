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
done_testing();
