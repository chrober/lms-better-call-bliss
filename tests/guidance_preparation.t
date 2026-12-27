use strict;
use warnings;
use Test::More;

require './BetterCallBliss/GuidancePreparation.pm';
my (@timers, %callbacks, @warnings, @calls, $completed, $released, $cancelled);
sub start {
    my $plan = [map {+{provider=>{provider_id=>$_,descriptor=>{native_spi=>{host_budget_ms=>2000}}},effective=>{level=>80}}} @_];
    Plugins::BetterCallBliss::GuidancePreparation::acquire(
        $plan,
        context=>sub { +{job_id=>'preview-1'} },
        acquire=>sub {
            my ($provider,$effective,$context,$callback) = @_;
            my $id = $provider->{provider_id};
            push @calls, $id;
            is($context->{job_id},'preview-1',"$id has its trusted job context");
            $callbacks{$id} = $callback;
            die "private failure" if $id eq 'broken';
            $callback->({available=>1, artifacts=>[]}) if $id eq 'inline';
        },
        timer=>sub { push @timers, [@_] },
        current=>sub { !$cancelled },
        warn=>sub { push @warnings, shift },
        finish=>sub { $completed++ },
    );
    return $plan;
}
sub acquired {
    return {available=>1,artifacts=>[{kind=>'opaque',path=>'/private/data',sha256=>'a' x 64}],
        artifact_lease_v1=>{durable=>1,guard=>{},release=>sub {$released++}}};
}
my $plan = start(qw(inline broken third-party hung));
is_deeply(\@calls,[qw(inline broken third-party hung)],'all acquisitions run despite one provider exception');
ok(!$completed,'synchronous callbacks cannot launch ahead of pending acquisition');
$callbacks{'third-party'}->(acquired());
$callbacks{'third-party'}->(acquired());
ok(!$released,'duplicate delivery cannot release an accepted artifact');
ok(!$completed,'one outstanding provider remains');
$_->[1]->() for @timers;
is($completed,1,'deadline launches once with healthy providers');
ok($plan->[1]{unavailable} && $plan->[3]{unavailable},'exception and timeout disable only those providers');
is($plan->[2]{acquired}{provider_artifacts}[0]{kind},'opaque','artifact is routed to its own factory');
ok($plan->[2]{acquired}{provider_artifact_lease_v1},'its lease follows it');
ok(!$released,'acquired resources are held through preparation');
unlike(join(' ',@warnings),qr/private failure/,'opaque provider errors are not logged verbatim');
$callbacks{hung}->(acquired());
is($released,1,'late artifact released before any reader can start');
is($completed,1,'late completion cannot relaunch the optimizer');
my $cancel = start(qw(ready waiting));
$callbacks{ready}->(acquired());
$cancelled=1;
$callbacks{waiting}->(acquired());
is($released,3,'cancellation releases pending and newly acquired artifacts');
is($completed,2,'caller receives cancellation for busy-state cleanup');
done_testing;
