use strict;
use warnings;
use Test::More;

BEGIN {
    package main;
    sub ISWINDOWS () { 0 }
    sub DEBUGLOG () { 0 }
    sub INFOLOG () { 0 }
    package JSON::XS;
    $INC{'JSON/XS.pm'} = __FILE__;
    package File::Slurp;
    sub import { no strict 'refs'; *{caller().'::read_file'} = sub {}; *{caller().'::write_file'} = sub {} }
    $INC{'File/Slurp.pm'} = __FILE__;
    package Slim::Utils::Prefs;
    sub import { no strict 'refs'; *{caller().'::preferences'} = sub { bless {}, 'TestPrefs' } }
    package Slim::Utils::Log;
    sub logger { bless {}, 'TestLog' }
    package TestLog;
    sub warn {}
    for my $module (qw(
        Proc/Background.pm Slim/Music/Import.pm Slim/Utils/Log.pm Slim/Utils/Misc.pm
        Slim/Utils/Prefs.pm Slim/Utils/Strings.pm Slim/Utils/Timers.pm Slim/Utils/Unicode.pm
        Slim/Player/Client.pm Slim/Player/Playlist.pm Slim/Player/Source.pm
        Plugins/BetterCallBliss/BlissCompatibility.pm Plugins/BetterCallBliss/BridgeResolver.pm
        Plugins/BetterCallBliss/CandidateInventory.pm Plugins/BetterCallBliss/ScanJobBinding.pm
        Plugins/BetterCallBliss/CandidateGuidance.pm Plugins/BetterCallBliss/DurationTarget.pm
        Plugins/BetterCallBliss/GuidanceProviderDiscovery.pm Plugins/BetterCallBliss/AlbumDestination.pm
        Plugins/BetterCallBliss/JobOptions.pm Plugins/BetterCallBliss/JobHistory.pm
        Plugins/BetterCallBliss/LogDiagnostics.pm Plugins/BetterCallBliss/RequestBuilder.pm
        Plugins/BetterCallBliss/PlaylistWriter.pm Plugins/BetterCallBliss/QueueWriter.pm
        Plugins/BetterCallBliss/RepeatConflicts.pm Plugins/BetterCallBliss/RouteMode.pm
        Plugins/BetterCallBliss/UserNotification.pm
    )) { $INC{$module} = __FILE__ }
}
require './BetterCallBliss/Jobs.pm';
{
    package SnapshotFixture;
    sub cleanup { $_[0]->{cleaned}++ }
}
my $snapshot = bless {}, 'SnapshotFixture';
my $job = {_scan_snapshot_process=>$snapshot, _guidance_unconfirmed_readers=>1};
Plugins::BetterCallBliss::Jobs::_cleanup_scan_snapshot($job);
ok(!$snapshot->{cleaned}, 'a potentially live guidance reader protects the scan snapshot');
ok($job->{_scan_snapshot_process}, 'snapshot ownership stays attached while reader exit is unconfirmed');
delete $job->{_guidance_unconfirmed_readers};
Plugins::BetterCallBliss::Jobs::_cleanup_scan_snapshot($job);
is($snapshot->{cleaned}, 1, 'confirmed reader exit allows snapshot cleanup');
ok(!$job->{_scan_snapshot_process}, 'cleaned snapshot is detached');
done_testing();
