use strict;
use warnings;
use Test::More;
use File::Temp qw(tempfile);
use Digest::SHA qw(sha256_hex);
use JSON::PP ();

require './BetterCallBliss/Plugins/BlissGuidance/ResourceLease.pm';
my $loaded = eval { require './BetterCallBliss/GuidanceLeaseCoordinator.pm'; 1 };
ok($loaded, 'lease coordinator is available');
unless ($loaded) { done_testing(); exit 0 }
my $probe = sub { return 0 unless Plugins::BetterCallBliss::GuidanceLeaseCoordinator->can('supports_optimizer');
    return Plugins::BetterCallBliss::GuidanceLeaseCoordinator::supports_optimizer(@_) };
ok(!$probe->('{"program":"bliss-playlist-optimizer"}'), 'older optimizer is not accepted');
ok(!$probe->('{"program":"bliss-playlist-optimizer","guidance_v3_reader_lifecycle_v1":1}'), 'numeric value cannot impersonate a JSON capability flag');
ok($probe->('{"program":"bliss-playlist-optimizer","guidance_v3_reader_lifecycle_v1":true}'), 'explicit v3 lifecycle capability is accepted');
my ($fh, $path) = tempfile(UNLINK=>1);
binmode $fh, ':raw';
my $resource = {kind=>'features',path=>'/trusted/snapshot',access=>'read_only',
    consistency=>{kind=>'snapshot',generation=>'sha256:example'}};
my $request = {job_id=>'preview-123-test',guidance_addons=>[{id=>'native',resources_v3=>[$resource],artifacts=>[]}]};
my $json = JSON::PP->new->utf8->canonical->encode($request);
print {$fh} $json; close $fh;
my $hash = sha256_hex($json);
my $released = 0;
my $registry = Plugins::BlissGuidance::ResourceLease->new;
ok($registry->hold('lease-1',{durable=>1,guard=>{},resources=>[$resource],artifacts=>[],release=>sub {$released++}},[$resource],[]),
    'fixture lease is held');
my $coordinator = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new($registry);
ok(!$coordinator->bind('wrong-job',$path,[{lease_id=>'lease-1',provider_id=>'native'}]), 'wrong job cannot bind');
ok($coordinator->bind('preview-123-test',$path,[{lease_id=>'lease-1',provider_id=>'native'}]), 'exact request and descriptors bind');
my $result = {schema_version=>1,artifact_kind=>'contextual-bridge-analysis-v1',job_id=>'preview-123-test',request_sha256=>$hash,
    guidance_reader_lifecycle=>[{provider_id=>'native',state=>'reaped'}]};
ok(!$coordinator->settle($path,{%$result,request_sha256=>'b' x 64}), 'wrong request hash does not release');
ok(!$coordinator->settle($path,{%$result,guidance_reader_lifecycle=>[{provider_id=>'native',state=>'unconfirmed'}]}), 'unconfirmed reader does not release');
is($released,0,'unsafe evidence retained the resource');
open my $changed, '>>:raw', $path or die $!; print {$changed} ' '; close $changed;
ok(!$coordinator->settle($path,$result), 'changed request bytes do not release');
open my $restore, '>:raw', $path or die $!; print {$restore} $json; close $restore;
ok($coordinator->settle($path,$result), 'matching result and request release the lease');
is($released,1,'lease is released exactly once');

my $registry2 = Plugins::BlissGuidance::ResourceLease->new;
ok($registry2->hold('lease-2',{durable=>1,guard=>{},resources=>[$resource],artifacts=>[],release=>sub {$released++}},[$resource],[]),
    'second fixture lease is held');
my $coordinator2 = Plugins::BetterCallBliss::GuidanceLeaseCoordinator->new($registry2);
my $records = [{lease_id=>'lease-2',provider_id=>'native'}];
$request->{guidance_addons}[0]{resources_v3}[0] = {%$resource,path=>'/wrong'};
open my $wrong, '>:raw', $path or die $!; print {$wrong} JSON::PP->new->utf8->canonical->encode($request); close $wrong;
ok(!$coordinator2->bind('preview-123-test',$path,$records), 'substituted snapshot cannot bind');
$request->{guidance_addons}[0]{resources_v3}[0] = $resource;
push @{$request->{guidance_addons}}, $request->{guidance_addons}[0];
open my $duplicate, '>:raw', $path or die $!; print {$duplicate} JSON::PP->new->utf8->canonical->encode($request); close $duplicate;
ok(!$coordinator2->bind('preview-123-test',$path,$records), 'duplicate native identities cannot bind');
is($released,1,'rejected bindings do not release or misattribute the resource');
done_testing();
