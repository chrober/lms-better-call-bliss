use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use Time::HiRes ();
use lib '.';
my $loaded = eval { require './BetterCallBliss/UnmatchedAudit.pm'; 1 };
ok($loaded, 'bounded unmatched-file audit is available');
unless ($loaded) { done_testing(); exit }

my $dir = tempdir(CLEANUP => 1);
open my $fh, '>', File::Spec->catfile($dir, 'exists.flac') or die $!;
print {$fh} 'test'; close $fh;
my @files = ('exists.flac', 'missing.flac', 'exists.flac.CUE_TRACK.1', '');
my $resolver = sub {
    my ($name) = @_;
    return 'missing_bliss_file_identity' unless length $name;
    my $cue = $name =~ s/\.CUE_TRACK\.\d+$//;
    return -e File::Spec->catfile($dir, $name)
        ? ($cue ? 'cue_track_not_indexed_in_lms' : 'file_not_indexed_in_lms')
        : 'file_missing_from_configured_music_folders';
};
my $serial = Plugins::BetterCallBliss::UnmatchedAudit::classify(\@files, $resolver, 1);
is_deeply($serial, ['file_not_indexed_in_lms', 'file_missing_from_configured_music_folders',
    'cue_track_not_indexed_in_lms', 'missing_bliss_file_identity'], 'serial classification preserves exact audit reasons');
SKIP: {
    skip 'fork unavailable on Windows', 3 if $^O eq 'MSWin32';
    my $parallel = Plugins::BetterCallBliss::UnmatchedAudit::classify(\@files, $resolver, 4);
    is_deeply($parallel, $serial, 'parallel classification preserves ordered serial results');
    my $parent = $$;
    my $fallback = Plugins::BetterCallBliss::UnmatchedAudit::classify(\@files, sub {
        die 'simulated child failure' if $$ != $parent;
        return $resolver->($_[0]);
    }, 4);
    is_deeply($fallback, $serial, 'a failed worker falls back to correct serial classification');
    my $child = fork();
    die 'fork failed' unless defined $child;
    if (!$child) {
        Plugins::BetterCallBliss::UnmatchedAudit::classify(\@files, sub { sleep 10; return 'file_not_indexed_in_lms' }, 4);
        exit 0;
    }
    select undef, undef, undef, 0.5;
    kill 'TERM', $child;
    my $end = time + 4;
    my $done;
    while (time < $end) {
        if (waitpid($child, 1) == $child) { $done = 1; last }
        select undef, undef, undef, 0.05;
    }
    unless ($done) { kill 'KILL', $child; waitpid($child, 0) }
    ok($done, 'cancelling the parent stops and reaps audit workers promptly');
}
SKIP: {
    skip 'fork unavailable on Windows', 11 if $^O eq 'MSWin32';
    my $start = Time::HiRes::time();
    my $job = Plugins::BetterCallBliss::UnmatchedAudit::start_background(
        \@files, sub { select undef, undef, undef, 0.3; return $resolver->($_[0]) }, 2,
    );
    ok(Time::HiRes::time() - $start < 0.5, 'starting an audit does not wait for filesystem checks');
    my ($state) = Plugins::BetterCallBliss::UnmatchedAudit::poll_background($job);
    is($state, 'running', 'slow background audit initially reports running');
    my ($result, $error);
    my $deadline = Time::HiRes::time() + 10;
    while (Time::HiRes::time() < $deadline) {
        ($state, $result, $error) = Plugins::BetterCallBliss::UnmatchedAudit::poll_background($job);
        last if $state ne 'running';
        select undef, undef, undef, 0.05;
    }
    is($state, 'completed', 'background audit completes successfully');
    is_deeply($result, $serial, 'background audit returns the same ordered classifications');
    my $cancel = Plugins::BetterCallBliss::UnmatchedAudit::start_background(\@files,
        sub { sleep 10; return $resolver->($_[0]) }, 2);
    Plugins::BetterCallBliss::UnmatchedAudit::cancel_background($cancel);
    ($state) = Plugins::BetterCallBliss::UnmatchedAudit::poll_background($cancel);
    is($state, 'cancelled', 'cancelled audit is not reported as successful');
    is(waitpid($cancel->{pid}, 1), -1, 'cancelled audit process was reaped');
    my $failed = Plugins::BetterCallBliss::UnmatchedAudit::start_background(
        \@files, sub { die 'filesystem resolver failed' }, 1);
    $deadline = Time::HiRes::time() + 10;
    while (Time::HiRes::time() < $deadline) {
        ($state, $result, $error) = Plugins::BetterCallBliss::UnmatchedAudit::poll_background($failed);
        last if $state ne 'running';
        select undef, undef, undef, 0.05;
    }
    is($state, 'failed', 'resolver errors do not appear as a completed audit');
    ok(defined($error) && !defined($result), 'a failed audit returns an error and no classifications');
    like($error || '', qr/filesystem resolver failed/, 'background errors retain the actual cause');
    my $reaped_job = Plugins::BetterCallBliss::UnmatchedAudit::start_background(\@files, $resolver, 1);
    waitpid($reaped_job->{pid}, 0);
    ($state, $result, $error) = Plugins::BetterCallBliss::UnmatchedAudit::poll_background($reaped_job);
    is($state, 'completed', 'a valid published result survives an external SIGCHLD reaper');
    is_deeply($result, $serial, 'the externally reaped process still returns its complete results');
}
done_testing();
