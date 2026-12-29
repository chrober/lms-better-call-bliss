package Plugins::BetterCallBliss::GuidanceLeaseCoordinator;

use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use Fcntl qw(O_RDONLY);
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
    my ($class, $registry, $journal) = @_;
    return bless {registry=>$registry, journal=>$journal, bindings=>[]}, $class;
}

sub _read_request {
    my $path = shift;
    return unless defined($path) && !ref($path);
    return if -l $path || !-f $path;
    my @before = lstat($path);
    return unless @before && $before[7] <= 256 * 1024 * 1024;
    sysopen my $fh, $path, O_RDONLY or return;
    binmode $fh, ':raw';
    my @opened = stat($fh);
    return unless @opened && $before[0] == $opened[0] && $before[1] == $opened[1];
    local $/;
    my $bytes = <$fh>;
    close $fh or return;
    return unless defined($bytes) && length($bytes) <= 256 * 1024 * 1024;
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
        my $binding = {job_id=>$job_id, provider_id=>$record->{provider_id}, request_sha256=>$hash};
        my $entry = {lease_id=>$record->{lease_id}, binding=>$binding};
        if ($self->{journal}) {
            return 0 unless defined($record->{plugin_provider_id}) && !ref($record->{plugin_provider_id});
            $entry->{journal_record} = {provider_id=>$record->{plugin_provider_id}, native_provider_id=>$record->{provider_id},
                resources=>$configs[0]{resources_v3}, artifacts=>$configs[0]{artifacts}, binding=>$binding};
        }
        push @pending, $entry;
    }
    for my $entry (@pending) {
        return 0 if $self->{journal} && !$self->{journal}->create($entry->{lease_id}, $entry->{journal_record});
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
            && ($entry->{released} || $self->{registry}->settle_from_optimizer($entry->{lease_id}, $binding, $artifact));
        $entry->{released} = 1 if $ok;
        $ok = 0 if $ok && $self->{journal} && !$self->{journal}->remove($entry->{lease_id});
        push @remaining, $entry unless $ok;
    }
    $self->{bindings} = \@remaining;
    return @remaining ? 0 : 1;
}

# Only schedule release retries when a bound successful result actually
# contains an unambiguous completion state for a still-pending provider.
sub retryable {
    my ($self, $path, $artifact) = @_;
    return 0 unless ref($artifact) eq 'HASH' && defined($artifact->{schema_version})
        && !ref($artifact->{schema_version}) && "$artifact->{schema_version}" eq '1'
        && defined($artifact->{artifact_kind}) && !ref($artifact->{artifact_kind})
        && $artifact->{artifact_kind} =~ /\A(?:adaptive-route-v1|contextual-bridge-analysis-v1)\z/
        && ref($artifact->{guidance_reader_lifecycle}) eq 'ARRAY';
    my ($request,$hash) = _read_request($path);
    return 0 unless $request;
    for my $entry (@{$self->{bindings}}) {
        my $binding = $entry->{binding};
        next unless $hash eq $binding->{request_sha256}
            && defined($request->{job_id}) && !ref($request->{job_id}) && $request->{job_id} eq $binding->{job_id}
            && defined($artifact->{job_id}) && !ref($artifact->{job_id}) && $artifact->{job_id} eq $binding->{job_id}
            && defined($artifact->{request_sha256}) && !ref($artifact->{request_sha256})
            && $artifact->{request_sha256} eq $hash;
        my @evidence = grep { ref($_) eq 'HASH' && defined($_->{provider_id}) && !ref($_->{provider_id})
            && $_->{provider_id} eq $binding->{provider_id} } @{$artifact->{guidance_reader_lifecycle}};
        return 1 if @evidence == 1 && defined($evidence[0]{state}) && !ref($evidence[0]{state})
            && $evidence[0]{state} =~ /\A(?:reaped|not_started)\z/;
    }
    return 0;
}

# Only valid before the host has attempted to launch the optimizer.
sub clear_unstarted_journal {
    my ($self, $job_id) = @_;
    return 1 unless $self->{journal};
    my $ids = $self->{journal}->ids;
    return 0 unless ref($ids) eq 'ARRAY';
    for my $id (@$ids) {
        my $record = $self->{journal}->read($id) or return 0;
        return 0 unless ($record->{binding}{job_id} || '') eq $job_id;
    }
    for my $id (@$ids) {
        return 0 unless $self->{journal}->remove($id);
    }
    $self->{bindings} = [];
    return 1;
}

# Called only with a host-owned journal, request and result. Provider lookup is
# supplied by the host; journal contents never select an executable or path.
sub recover {
    my ($self, $id, $path, $artifact, $resolve, $before_remove) = @_;
    return 0 unless $self->{journal} && ref($resolve) eq 'CODE' && ref($artifact) eq 'HASH';
    my $record = $self->{journal}->read($id) or return 0;
    my ($request, $hash) = _read_request($path);
    my $binding = $record->{binding};
    return 0 unless $request && ref($binding) eq 'HASH' && defined($request->{job_id})
        && !ref($request->{job_id}) && $request->{job_id} eq $binding->{job_id}
        && $hash eq $binding->{request_sha256} && ref($request->{guidance_addons}) eq 'ARRAY';
    my @configs = grep { ref($_) eq 'HASH' && ($_->{id} || '') eq $record->{native_provider_id} }
        @{$request->{guidance_addons}};
    return 0 unless @configs == 1 && ref($configs[0]{resources_v3}) eq 'ARRAY'
        && ref($configs[0]{artifacts}) eq 'ARRAY';
    my $json = JSON::PP->new->canonical;
    return 0 unless eval { $json->encode($configs[0]{resources_v3}) eq $json->encode($record->{resources})
        && $json->encode($configs[0]{artifacts}) eq $json->encode($record->{artifacts}) };
    my $lease = eval { $resolve->($record->{provider_id}, $record->{native_provider_id},
        $record->{resources}, $record->{artifacts}) };
    return 0 unless ref($lease) eq 'HASH';
    return 0 unless $self->{registry}->recover_optimizer($id, $lease, $record->{resources},
        $record->{artifacts}, $binding, $artifact);
    return 0 if defined($before_remove) && (ref($before_remove) ne 'CODE' || !$before_remove->($id, $record));
    return $self->{journal}->remove($id) ? 1 : 0;
}

1;
