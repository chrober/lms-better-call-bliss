package Plugins::BetterCallBliss::GuidanceLeaseCoordinator;

use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use JSON::PP ();

sub supports_optimizer {
    my $bytes = shift;
    return 0 unless defined($bytes) && !ref($bytes);
    my $metadata = eval { JSON::PP->new->decode($bytes) };
    return 0 unless ref($metadata) eq 'HASH'
        && defined($metadata->{program}) && !ref($metadata->{program})
        && $metadata->{program} eq 'bliss-playlist-optimizer';
    my $flag = $metadata->{guidance_v3_reader_lifecycle_v1};
    return JSON::PP::is_bool($flag) && $flag ? 1 : 0;
}

sub new {
    my ($class, $registry) = @_;
    return bless {registry=>$registry, bindings=>[]}, $class;
}

sub _read_request {
    my $path = shift;
    return unless defined($path) && !ref($path);
    open my $fh, '<:raw', $path or return;
    local $/;
    my $bytes = <$fh>;
    close $fh or return;
    return unless defined $bytes;
    my $request = eval { JSON::PP->new->utf8->decode($bytes) };
    return unless ref($request) eq 'HASH';
    return ($request, sha256_hex($bytes));
}

sub bind {
    my ($self, $job_id, $path, $records) = @_;
    return 0 if @{$self->{bindings}};
    return 0 unless defined($job_id) && !ref($job_id) && length($job_id)
        && ref($records) eq 'ARRAY' && @$records;
    my ($request, $hash) = _read_request($path);
    return 0 unless $request && defined($request->{job_id}) && !ref($request->{job_id})
        && $request->{job_id} eq $job_id && ref($request->{guidance_addons}) eq 'ARRAY';
    my (%ids, %leases, @pending);
    for my $record (@$records) {
        return 0 unless ref($record) eq 'HASH' && defined($record->{provider_id})
            && !ref($record->{provider_id}) && length($record->{provider_id})
            && defined($record->{lease_id}) && !ref($record->{lease_id}) && length($record->{lease_id})
            && !$ids{$record->{provider_id}}++ && !$leases{$record->{lease_id}}++;
        my @configs = grep { ref($_) eq 'HASH' && defined($_->{id}) && !ref($_->{id})
            && $_->{id} eq $record->{provider_id} } @{$request->{guidance_addons}};
        return 0 unless @configs == 1 && ref($configs[0]{resources_v3}) eq 'ARRAY'
            && ref($configs[0]{artifacts}) eq 'ARRAY'
            && $self->{registry}->matches($record->{lease_id}, $configs[0]{resources_v3}, $configs[0]{artifacts});
        push @pending, {lease_id=>$record->{lease_id}, binding=>{
            job_id=>$job_id, provider_id=>$record->{provider_id}, request_sha256=>$hash}};
    }
    for my $entry (@pending) {
        return 0 unless $self->{registry}->bind_optimizer($entry->{lease_id}, $entry->{binding});
    }
    $self->{bindings} = \@pending;
    return 1;
}

sub settle {
    my ($self, $path, $artifact) = @_;
    return 0 unless @{$self->{bindings}} && ref($artifact) eq 'HASH';
    my ($request, $hash) = _read_request($path);
    return 0 unless $request;
    my @remaining;
    for my $entry (@{$self->{bindings}}) {
        my $binding = $entry->{binding};
        my $ok = $hash eq $binding->{request_sha256}
            && defined($request->{job_id}) && !ref($request->{job_id})
            && $request->{job_id} eq $binding->{job_id}
            && $self->{registry}->settle_from_optimizer($entry->{lease_id}, $binding, $artifact);
        push @remaining, $entry unless $ok;
    }
    $self->{bindings} = \@remaining;
    return @remaining ? 0 : 1;
}

1;
