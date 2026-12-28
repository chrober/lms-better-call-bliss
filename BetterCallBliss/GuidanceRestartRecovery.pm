package Plugins::BetterCallBliss::GuidanceRestartRecovery;

use strict;
use warnings;
use Fcntl qw(O_RDONLY :flock);
use JSON::PP ();

# The optimizer inherits the exclusive result-file lock and writes a complete
# result only after finish_readers. Keep the lock through reconciliation, so a
# still-running writer cannot turn a partial result into apparent proof.
# Windows launches do not currently provide that inherited-lock guarantee.
sub recover {
    my ($coordinator, $journal, $job_id, $request, $result, $resolve) = @_;
    return 0 if $^O eq 'MSWin32';
    return 0 unless ref($coordinator) && ref($journal) && ref($resolve) eq 'CODE'
        && defined($job_id) && !ref($job_id) && defined($result) && !ref($result)
        && !-l $result && -f $result;
    my @before = lstat($result);
    return 0 unless @before && $before[7] <= 64 * 1024 * 1024;
    return 0 unless sysopen(my $fh, $result, O_RDONLY);
    binmode $fh, ':raw';
    my @opened = stat($fh);
    return 0 unless @opened && $before[0] == $opened[0] && $before[1] == $opened[1]
        && flock($fh, LOCK_EX | LOCK_NB);
    local $/;
    my $bytes = <$fh>;
    return 0 unless defined($bytes) && length($bytes) <= 64 * 1024 * 1024;
    my $artifact = eval { JSON::PP->new->utf8->decode($bytes) };
    return 0 unless ref($artifact) eq 'HASH' && defined($artifact->{job_id})
        && !ref($artifact->{job_id}) && $artifact->{job_id} eq $job_id;
    my $ids = $journal->ids;
    return 0 unless ref($ids) eq 'ARRAY' && @$ids;
    for my $id (@$ids) {
        my $record = $journal->read($id);
        return 0 unless $record && ($record->{binding}{job_id} || '') eq $job_id;
    }
    for my $id (@$ids) {
        return 0 unless $coordinator->recover($id, $request, $artifact, $resolve);
    }
    return 1;
}

1;
