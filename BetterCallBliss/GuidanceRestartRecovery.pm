package Plugins::BetterCallBliss::GuidanceRestartRecovery;

use strict;
use warnings;
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_EXCL :flock);
use Digest::SHA qw(sha256_hex);
use File::Spec ();
use IO::Handle ();
use JSON::PP ();

sub _marker_path {
    my $journal = shift;
    return unless defined $journal->_path('probe');
    return File::Spec->catfile($journal->{root}, 'recovery-complete');
}

sub _read_marker {
    my ($path) = @_;
    return if !defined($path) || -l $path || !-f $path;
    my @before = lstat($path);
    return unless @before && $before[7] <= 4096 && sysopen(my $fh, $path, O_RDONLY);
    my @opened = stat($fh);
    return unless @opened && $before[0] == $opened[0] && $before[1] == $opened[1];
    binmode $fh, ':raw';
    local $/; my $bytes = <$fh>; close $fh;
    return unless defined($bytes) && length($bytes) <= 4096;
    my $marker = eval { JSON::PP->new->utf8->decode($bytes) };
    return ref($marker) eq 'HASH' ? $marker : undef;
}

sub _write_marker {
    my ($journal, $marker) = @_;
    my $path = _marker_path($journal);
    return 0 unless defined($path) && !-l $path;
    my $bytes = eval { JSON::PP->new->canonical->utf8->encode($marker) };
    return 0 unless defined($bytes) && length($bytes) <= 4096;
    return 0 unless sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL, 0600);
    binmode $fh, ':raw';
    my $ok = print {$fh} $bytes;
    $ok = $ok && eval { $fh->sync };
    my $closed = close $fh;
    return 0 unless $ok && $closed;
    return $journal->_sync_root ? 1 : 0;
}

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
    my ($decoded_request, $request_hash) = Plugins::BetterCallBliss::GuidanceLeaseCoordinator::_read_request($request);
    return 0 unless $decoded_request && ($decoded_request->{job_id} || '') eq $job_id;
    my $ids = $journal->ids;
    return 0 unless ref($ids) eq 'ARRAY';
    my $marker_path = _marker_path($journal);
    return 0 unless defined $marker_path;
    if (-e $marker_path || -l $marker_path) {
        my $marker = _read_marker($marker_path);
        return 0 unless $marker && ($marker->{version} || '') eq '1'
            && ($marker->{job_id} || '') eq $job_id
            && ($marker->{request_sha256} || '') eq $request_hash
            && ($marker->{result_sha256} || '') eq sha256_hex($bytes)
            && defined($marker->{lease_id}) && !ref($marker->{lease_id})
            && ($marker->{record_sha256} || '') =~ /\A[0-9a-f]{64}\z/;
        return 0 if @$ids > 1 || (@$ids && $ids->[0] ne $marker->{lease_id});
        if (@$ids) {
            my $record = $journal->read($ids->[0]) or return 0;
            my $record_bytes = eval { JSON::PP->new->canonical->utf8->encode($record) };
            return 0 unless defined($record_bytes) && sha256_hex($record_bytes) eq $marker->{record_sha256};
            return 0 unless $journal->remove($ids->[0]);
        }
        return 1;
    }
    return 0 unless @$ids;
    for my $id (@$ids) {
        my $record = $journal->read($id);
        return 0 unless $record && ($record->{binding}{job_id} || '') eq $job_id;
    }
    for my $index (0 .. $#$ids) {
        my $id = $ids->[$index];
        my $before_remove = $index == $#$ids ? sub {
            my ($lease_id, $record) = @_;
            my $record_bytes = eval { JSON::PP->new->canonical->utf8->encode($record) };
            return 0 unless defined $record_bytes;
            return _write_marker($journal, {version=>1,job_id=>$job_id,request_sha256=>$request_hash,
                result_sha256=>sha256_hex($bytes),lease_id=>$lease_id,record_sha256=>sha256_hex($record_bytes)});
        } : undef;
        return 0 unless $coordinator->recover($id, $request, $artifact, $resolve, $before_remove);
    }
    return 1;
}

1;
