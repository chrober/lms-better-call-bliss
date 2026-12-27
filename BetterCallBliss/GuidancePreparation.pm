package Plugins::BetterCallBliss::GuidancePreparation;

use strict;
use warnings;

# This path owns acquired artifacts only until a factory registers its lease.
# No reader can have started for a late, cancelled or rejected acquisition.
sub release_unused {
    my ($lease, $warn) = @_;
    return unless ref($lease) eq 'HASH' && ref($lease->{release}) eq 'CODE';
    eval { $lease->{release}->(); 1 } or $warn->('Could not release unused guidance artifact');
}

sub acquire {
    my ($plan, %ops) = @_;
    my $remaining = scalar @$plan;
    return $ops{finish}->() unless $remaining;
    my $warn = $ops{warn};
    for my $item (@$plan) {
        my $provider = $item->{provider};
        my $budget = $provider->{descriptor}{native_spi}{host_budget_ms} || 2000;
        $budget = 15000 if $budget > 15000;
        my $complete = sub {
            my ($result) = @_;
            if ($result && $result->{available}) {
                $item->{acquired} = {
                    provider_artifacts => $result->{artifacts},
                    (defined $result->{artifact_lease_v1}
                        ? (provider_artifact_lease_v1 => $result->{artifact_lease_v1}) : ()),
                };
            } else {
                $item->{unavailable} = 1;
                my $reason = $result ? 'failed' : 'timed out';
                $warn->("Guidance provider $provider->{provider_id} preparation $reason");
            }
            return if --$remaining;
            unless ($ops{current}->()) {
                for my $entry (@$plan) {
                    my $unused = delete $entry->{acquired};
                    release_unused($unused->{provider_artifact_lease_v1}, $warn) if $unused;
                }
            }
            $ops{finish}->();
        };
        # Drop the closure over the job immediately on completion. Outstanding
        # timers then retain neither the candidate inventory nor the job.
        my $timed_out;
        my $deliver = sub {
            my $callback = $complete;
            undef $complete;
            return $callback->(@_) if $callback;
            release_unused($_[0]{artifact_lease_v1}, $warn) if $timed_out && $_[0];
            $timed_out = 0;
        };
        my $ok = eval {
            $ops{timer}->($budget, sub {
                return unless $complete;
                $timed_out = 1;
                $deliver->(undef);
            });
            $ops{acquire}->($provider, {%{$item->{effective}}}, $ops{context}->($item), $deliver);
            1;
        };
        $deliver->({available=>0}) if !$ok && $complete;
    }
}

1;
