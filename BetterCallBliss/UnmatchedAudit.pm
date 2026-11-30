package Plugins::BetterCallBliss::UnmatchedAudit;
use strict;
use warnings;
use File::Temp qw(tempfile);
use POSIX ();
use Errno qw(EINTR);

sub start_background {
    my ($files, $resolver, $workers) = @_;
    die 'Audit files and resolver are required' unless ref($files) eq 'ARRAY' && ref($resolver) eq 'CODE';
    die 'Background audits are unavailable on Windows' if $^O eq 'MSWin32';
    my ($fh) = tempfile('bcb-audit-result-XXXXXXXX', TMPDIR => 1, UNLINK => 1);
    binmode $fh, ':raw';
    my $pid = fork();
    die "Could not fork background audit: $!" unless defined $pid;
    if (!$pid) {
        my $ok = eval {
            my $reasons = classify($files, $resolver, $workers);
            for my $reason (@$reasons) {
                die 'Invalid audit result' unless defined($reason) && $reason =~ /\A[a-z_]+\z/;
                print {$fh} "$reason\n" or die "Could not write audit result: $!";
            }
            close $fh or die "Could not close audit result: $!";
            1;
        };
        unless ($ok) {
            my $error = $@ || 'unknown error';
            $error =~ s/[\r\n]+/ /g;
            $error = substr($error, 0, 2048);
            eval { seek($fh, 0, 0); truncate($fh, 0); print {$fh} "ERROR\t$error\n"; close $fh; };
        }
        POSIX::_exit($ok ? 0 : 1);
    }
    return { pid => $pid, fh => $fh, count => scalar(@$files), state => 'running' };
}

sub poll_background {
    my ($job) = @_;
    die 'Invalid background audit' unless ref($job) eq 'HASH';
    return @{$job}{qw(state result error)} if $job->{state} ne 'running';
    my $waited = waitpid($job->{pid}, POSIX::WNOHANG());
    return ('running') if $waited == 0;
    my $exit = $?;
    my $externally_reaped = $waited < 0 && $!{ECHILD};
    if ((!$externally_reaped && ($waited != $job->{pid} || $exit != 0)) || !seek($job->{fh}, 0, 0)) {
        $job->{state} = 'failed';
        $job->{error} = 'Background audit exited without a valid result';
        if (seek($job->{fh}, 0, 0)) {
            my $line = readline($job->{fh});
            $job->{error} = $1 if defined($line) && $line =~ /\AERROR\t([^\r\n]+)\n\z/;
        }
    } else {
        my @reasons;
        while (my $line = readline($job->{fh})) {
            if ($line =~ /\AERROR\t([^\r\n]+)\n\z/) { $job->{error} = $1; last }
            elsif ($line =~ /\A([a-z_]+)\n\z/) { push @reasons, $1 }
            else { $job->{error} = 'Background audit produced an invalid result'; last }
        }
        $job->{error} ||= 'Background audit returned an incomplete result' if @reasons != $job->{count};
        $job->{state} = $job->{error} ? 'failed' : 'completed';
        $job->{result} = \@reasons unless $job->{error};
    }
    close delete $job->{fh};
    return @{$job}{qw(state result error)};
}

sub cancel_background {
    my ($job) = @_;
    return unless ref($job) eq 'HASH' && $job->{state} eq 'running';
    my $waited = waitpid($job->{pid}, POSIX::WNOHANG());
    if ($waited == 0) {
        kill 'TERM', $job->{pid};
        do { $waited = waitpid($job->{pid}, 0) } while $waited < 0 && $! == EINTR;
    }
    close delete $job->{fh};
    $job->{state} = 'cancelled';
    return 1;
}

sub _serial {
    my ($files, $resolver) = @_;
    return [map { $resolver->($_) } @$files];
}

sub classify {
    my ($files, $resolver, $workers) = @_;
    die 'Audit files and resolver are required' unless ref($files) eq 'ARRAY' && ref($resolver) eq 'CODE';
    $workers = 1 unless defined($workers) && $workers =~ /^\d+$/ && $workers > 0;
    $workers = 4 if $workers > 4;
    $workers = @$files if $workers > @$files;
    return _serial($files, $resolver) if $workers < 2 || $^O eq 'MSWin32';

    my (@children, @handles, @result, %live);
    my $cancelled;
    local $SIG{CHLD} = 'DEFAULT';
    local $SIG{TERM} = sub {
        $cancelled = 1;
        kill 'TERM', keys %live if %live;
        for my $pid (keys %live) { waitpid($pid, 0); delete $live{$pid} }
        die "Candidate audit cancelled\n";
    };
    my $started = eval {
        for my $worker (0 .. $workers - 1) {
            my ($fh) = tempfile('bcb-audit-XXXXXXXX', TMPDIR => 1, UNLINK => 1);
            binmode $fh, ':raw';
            my $parent = $$;
            my $pid = fork();
            die "Could not fork audit worker: $!" unless defined $pid;
            if (!$pid) {
                $SIG{TERM} = 'DEFAULT';
                my $ok = eval {
                    for (my $i = $worker; $i < @$files; $i += $workers) {
                        die 'Audit parent exited' unless getppid() == $parent;
                        my $reason = $resolver->($files->[$i]);
                        die 'Invalid audit result' unless defined($reason) && $reason =~ /\A[a-z_]+\z/;
                        my $line = "$i\t$reason\n";
                        die "Could not write audit result: $!" unless syswrite($fh, $line) == length($line);
                    }
                    1;
                };
                POSIX::_exit($ok ? 0 : 1);
            }
            push @children, $pid;
            $live{$pid} = 1;
            push @handles, $fh;
        }
        1;
    };
    unless ($started) {
        kill 'TERM', keys %live if %live;
        for my $pid (keys %live) { waitpid($pid, 0); delete $live{$pid} }
        die "Candidate audit cancelled\n" if $cancelled;
        return _serial($files, $resolver);
    }
    my $ok = 1;
    for my $i (0 .. $#children) {
        my $waited;
        do { $waited = waitpid($children[$i], 0) } while $waited < 0 && $! == EINTR;
        delete $live{$children[$i]};
        $ok = 0 if $waited != $children[$i] || $? != 0;
        next unless seek($handles[$i], 0, 0);
        while (my $line = readline($handles[$i])) {
            if ($line =~ /\A(\d+)\t([a-z_]+)\n\z/ && $1 < @$files && !defined $result[$1]) {
                $result[$1] = $2;
            } else { $ok = 0 }
        }
    }
    return _serial($files, $resolver) unless $ok && @result == @$files && !grep { !defined } @result;
    return \@result;
}
1;
