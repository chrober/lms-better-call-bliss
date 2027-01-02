use strict;
use warnings;
use FindBin;
use Test::More;
use JSON::XS ();
use JSON::PP ();

BEGIN {
    package main;
    sub DEBUGLOG () { 0 }

    package TestLog;
    our @WARNINGS;
    sub info { }
    sub warn { push @WARNINGS, $_[1] }
    sub is_debug { 0 }

    package Slim::Utils::Log;
    sub logger { return bless {}, 'TestLog' }
    $INC{'Slim/Utils/Log.pm'} = __FILE__;

    package Slim::Schema;
    our $playlist;
    sub find { return $playlist }
    $INC{'Slim/Schema.pm'} = __FILE__;

    package Slim::Player::Client;
    $INC{'Slim/Player/Client.pm'} = __FILE__;

    package Slim::Player::Playlist;
    $INC{'Slim/Player/Playlist.pm'} = __FILE__;

    package Slim::Player::Source;
    $INC{'Slim/Player/Source.pm'} = __FILE__;
    package Plugins::BetterCallBliss::BlissCompatibility;
    sub snapshot {
        return {
            ready => 1,
            problems => [],
            fixed_gap_count_available => 1,
            repeat_window_repair_available => 1,
            duration_extension_available => 1,
            database => '/tmp/bliss-2026.db',
            matrix_available => 1,
            matrix => '/tmp/learned_matrix.json',
            music_roots => ['/music'],
            seed_limit => '3',
            learned_percent => '20',
            artist_window => '5',
            artist_repeat_mode => 'shared_artist',
            album_window => '10',
            track_window => '100',
            guidance_providers => {
                library_signals => {
                    available => 1,
                    program => '/trusted/plugin/bin/bliss-guidance-library-signals',
                    persist_db => '/trusted/lms/persist.db',
                },
            },
            discovered_guidance_providers => [{
                provider_id => 'lastfm',
                available => 1,
                descriptor => {
                    native_spi => {provider_id => 'lastfm-guidance'},
                    controls => [
                        {key => 'lastfm_track_influence', guidance_channel => 'lastfm_track'},
                        {key => 'lastfm_artist_mode'},
                        {
                            key => 'lastfm_artist_level',
                            guidance_channel => 'lastfm_artist',
                            guidance_policy => 'target_share_or_bounded',
                            guidance_mode_key => 'lastfm_artist_mode',
                        },
                    ],
                },
            }, {
                provider_id => 'library-signals',
                available => 1,
                descriptor => {
                    native_spi => {provider_id => 'library-signals-guidance'},
                    controls => [
                        {key => 'playcount_influence', guidance_channel => 'playcount'},
                        {key => 'last_played_influence', guidance_channel => 'last_played'},
                        {key => 'library_age_influence', guidance_channel => 'library_age'},
                        {key => 'last_played_horizon_days'},
                        {key => 'library_age_horizon_days'},
                    ],
                },
            }],
            use_adaptive_weights => 1,
            use_forest => 0,
            filter_genres => 1,
            filter_xmas => 1,
            exclude_christmas => 1,
            genre_groups => [
                ['Rock', 'Hard Rock'],
                ['Jazz*'],
            ],
            match_all_genres => 0,
            use_track_genre => 1,
            static_weight_sliders => {
                tempo => '25',
                timbre => '25',
                loudness => '25',
                chroma => '25',
            },
        };
    }
    $INC{'Plugins/BetterCallBliss/BlissCompatibility.pm'} = __FILE__;

    package Plugins::BetterCallBliss::CandidateInventory;
    sub database_file_for_track { return '/music/1999.flac' }
    $INC{'Plugins/BetterCallBliss/CandidateInventory.pm'} = __FILE__;

    package Plugins::BetterCallBliss::CandidateLibrary;
    sub describe { return {id => '', name => 'All tracks', virtual => 0} }
    $INC{'Plugins/BetterCallBliss/CandidateLibrary.pm'} = __FILE__;

    package Plugins::BetterCallBliss::GuidanceProviderDiscovery;
    our $last_context;
    sub native_spi_config {
        my ($provider, $policy, $context) = @_;
        $last_context = $context;
        if ($provider->{provider_id} eq 'lastfm') {
            return {
                id => 'lastfm-guidance',
                program => '/trusted/provider/bin/bliss-guidance-lastfm',
                options => {
                    acquisition_mode => 'artifact',
                    lastfm_track_influence => $policy->{lastfm_track_influence},
                    lastfm_artist_mode => $policy->{lastfm_artist_mode},
                    lastfm_artist_level => $policy->{lastfm_artist_level},
                },
                artifacts => [{
                    kind => 'resolved-lastfm-evidence-v1',
                    path => $context->{lastfm_relations_artifact}->{path},
                    sha256 => $context->{lastfm_relations_artifact}->{sha256},
                }],
                resources => [],
                timeout_ms => 5000,
            };
        }
        return {
            id => 'library-signals-guidance',
            program => '/trusted/provider/bin/bliss-guidance-library-signals',
            options => {
                as_of_unix_seconds => $context->{as_of_unix_seconds},
                last_played_horizon_days => $policy->{last_played_horizon_days},
                library_age_horizon_days => $policy->{library_age_horizon_days},
            },
            artifacts => [{
                kind => 'eligible-candidate-identities-v1',
                path => $context->{candidate_identity_artifact}->{path},
                sha256 => $context->{candidate_identity_artifact}->{sha256},
            }],
            resources => [{
                kind => 'lms-persist-sqlite-v1',
                path => '/trusted/lms/persist.db',
                access => 'read_only',
            }],
            timeout_ms => 5000,
        };
    }
    $INC{'Plugins/BetterCallBliss/GuidanceProviderDiscovery.pm'} = __FILE__;

    package Plugins::BetterCallBliss::JobOptions;
    our $extension_mode = 'exact_count';
    our $ordering_policy = 'preserve_order';
    our $algorithm = 'adaptive';
    our $additional_track_count = '1';
    our $bridge_target_track_count = '25';
    our $target_track_count = '25';
    our $max_added_tracks = '8';
    our $addition_purpose = '';
    our $satisfy_repeat_windows = 1;
    our $smooth_transitions = 1;
    our $tracks_per_gap = '1';
    our $static_weights;
    sub normalize {
        my $input = $_[1] || {};
        return {
            ordering_policy => $ordering_policy,
            extension_mode => $extension_mode,
            addition_purpose => $addition_purpose,
            satisfy_repeat_windows => $satisfy_repeat_windows,
            smooth_transitions => $smooth_transitions,
            tracks_per_gap => $tracks_per_gap,
            algorithm => $algorithm,
            (defined $static_weights ? (static_weights => $static_weights) : ()),
            seed_limit => '3',
            learned_percent => '20',
            artist_window => '5',
            artist_repeat_mode => 'shared_artist',
            album_window => '10',
            track_window => '100',
            restart_count => '50',
            variation_percent => '25',
            playcount_influence => '-35',
            last_played_influence => '-80',
            library_age_influence => '45',
            generation_seed => '123456',
            generation_seed_supplied => 1,
            lastfm_enabled => 1,
            lastfm_track_guidance_percent => '75',
            lastfm_artist_guidance_percent => '75',
            lastfm_artist_mode => 'target_share',
            last_played_horizon_days => '180',
            library_age_horizon_days => '365',
            guidance_as_of_unix_seconds => '1790208000',
            max_added_tracks => $max_added_tracks,
            trigger_percent => '70',
            gap_context_mode => 'frozen',
            additional_track_count => $additional_track_count,
            bridge_target_track_count => $bridge_target_track_count,
            target_track_count => $target_track_count,
            route_length_policy => 'automatic',
            route_direct_caution => 'cautious',
            route_min_intermediates => '0',
            route_max_intermediates => '4',
            route_exact_intermediates => '2',
            route_search_effort => 'fast',
            output_mode => 'create_copy',
            output_name => '',
            output_name_generated => 0,
            guidance_provider_policies => {
                lastfm => {
                    valid => 1,
                    enabled => 1,
                    effective => {
                        lastfm_track_influence => 75,
                        lastfm_artist_mode => 'target_share',
                        lastfm_artist_level => 75,
                    },
                },
                'library-signals' => {
                    valid => 1,
                    enabled => 1,
                    effective => {
                        playcount_influence => -35,
                        last_played_influence => -80,
                        library_age_influence => 45,
                        last_played_horizon_days => 180,
                        library_age_horizon_days => 365,
                    },
                },
            },
            (($input->{addition_amount_mode} || '') eq 'target_duration' ? (
                %$input,
                extension_mode => 'fixed_source_extension',
                duration_tolerance_below_percent => $input->{duration_tolerance_below_percent} // 10,
                duration_tolerance_above_percent => $input->{duration_tolerance_above_percent} // 10,
            ) : ()),
        };
    }
    $INC{'Plugins/BetterCallBliss/JobOptions.pm'} = __FILE__;
}

{
    package TestArtist;
    sub new {
        return bless {
            id => $_[1],
            name => $_[2],
            musicbrainz_id => $_[3],
        }, $_[0];
    }
    sub id { return $_[0]->{id} }
    sub name { return $_[0]->{name} }
    sub musicbrainz_id { return $_[0]->{musicbrainz_id} }

    package TestTrack;
    our $seconds = 60;
    sub new { return bless {id => $_[1], title => $_[2]}, $_[0] }
    sub remote { return 0 }
    sub secs { return $seconds }
    sub id { return $_[0]->{id} }
    sub artistName { return 'Numeric Artist' }
    sub title { return $_[0]->{title} }
    sub path { return '/music/' . $_[0]->{title} . '.flac' }
    sub albumname { return '1984' }
    sub url { return 'file:///music/' . $_[0]->{title} . '.flac' }
    sub musicbrainz_id { return undef }
    sub artist { return undef }
}

{
    package TestPlaylist;
    sub new { return bless {}, $_[0] }
    sub tracks {
        return (
            TestTrack->new(42, '1999'),
            TestTrack->new(43, '1234'),
        );
    }
    sub title { return 'Numeric titles' }
    sub name { return 'Numeric titles' }
}

$Slim::Schema::playlist = TestPlaylist->new();
use lib "$FindBin::Bin/..";
require Plugins::BetterCallBliss::RequestBuilder;
require Plugins::BetterCallBliss::RepeatIdentity;
{
    local $Plugins::BetterCallBliss::JobOptions::extension_mode = 'none';
    local $Plugins::BetterCallBliss::JobOptions::ordering_policy = 'optimize_order';
    ok(!eval { Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
        7, 'preview-reorder-preflight', '/tmp/semantic-evidence.json', {}); 1 },
        'impossible source fails through the actual reorder request builder');
    like($@, qr/repeat constraints.*(?:reduce|disable)/i,
        'reorder request reports repeat constraints and the available remedies');
}
my $impossible_reorder = [ map { { artist => 'Same artist', album => 'Same album' } } 1 .. 4 ];
ok(!eval { Plugins::BetterCallBliss::RequestBuilder::_assert_reorder_repeat_feasibility(
    $impossible_reorder, { artist_window => 5, album_window => 10, artist_repeat_mode => 'exact_bliss_credit' }); 1 },
    'impossible reorder repeat windows are rejected before optimizer launch');
like($@, qr/repeat.*(?:disable|reduce)|(?:disable|reduce).*repeat/i, 'preflight explains how to change repeat constraints');
ok(eval { Plugins::BetterCallBliss::RequestBuilder::_assert_reorder_repeat_feasibility(
    $impossible_reorder, { artist_window => 0, album_window => 0 }); 1 },
    'reorder is permitted when repeat constraints are disabled');

is(
    Plugins::BetterCallBliss::RepeatIdentity::contributor_artist_key(
        TestArtist->new(10, 'Queen', '0383DADF-2A4E-4D10-A46A-E9E041DA8EB3'),
    ),
    'artist-mbid:0383dadf-2a4e-4d10-a46a-e9e041da8eb3',
    'source identity prefers a valid artist MBID',
);
is(
    Plugins::BetterCallBliss::RepeatIdentity::contributor_artist_key(
        TestArtist->new(20, 'Fallback Artist', 'not-an-mbid'),
    ),
    'lms-contributor:20',
    'source identity falls back from a malformed MBID to the contributor ID',
);
is(
    Plugins::BetterCallBliss::RepeatIdentity::contributor_artist_key(
        TestArtist->new(30, 'Various Artists', '89ad4ac3-39f7-470e-963a-56509c546377'),
    ),
    undef,
    'Various Artists never becomes a shared source identity',
);

my $built = Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
    7, 'preview-json-types', '/tmp/semantic-evidence.json', {},
);
my $duration_built = Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
    7, 'preview-duration', '/tmp/semantic-evidence.json', {
        addition_purpose => 'extend_playlist', addition_amount_mode => 'target_duration',
        target_duration_minutes => 4, duration_tolerance_below_percent => 10,
        duration_tolerance_above_percent => 10, artist_window => 0, album_window => 0, track_window => 0,
    },
);
is_deeply($duration_built->{request}->{extension}->{duration_target},
    {source_ms => 120000, minimum_ms => 216000, maximum_ms => 264000},
    'duration request captures source duration and both hard millisecond bounds');
for my $key (qw(source_ms minimum_ms maximum_ms)) {
    $duration_built->{request}->{extension}->{duration_target}->{$key} =
        "" . $duration_built->{request}->{extension}->{duration_target}->{$key};
}
Plugins::BetterCallBliss::RequestBuilder::normalize_request_types($duration_built->{request});
my $duration_json = JSON::XS->new->encode($duration_built->{request});
like($duration_json, qr/"source_ms"\s*:\s*120000\b/,
    'duration bounds remain JSON integers after normalization');
my $v3_types = {guidance_addons => [{spi_version => '3'}]};
Plugins::BetterCallBliss::RequestBuilder::normalize_request_types($v3_types);
like(JSON::XS->new->encode($v3_types), qr/"spi_version"\s*:\s*3(?:[,}])/, 'native SPI version is serialized as a JSON integer');
my $provider_booleans = {guidance_addons => [{spi_version=>3, options=>{
    lastmix_graph_persistence=>JSON::PP::true,
    future_option=>{nested=>[JSON::PP::false, JSON::PP::true]},
}}]};
Plugins::BetterCallBliss::RequestBuilder::normalize_request_types($provider_booleans);
my $provider_encoded = eval { JSON::XS->new->canonical->encode($provider_booleans) };
ok(defined($provider_encoded), 'provider-owned JSON::PP booleans can be serialized in an optimizer request') or diag $@;
if (defined $provider_encoded) {
    my $roundtrip = JSON::XS->new->decode($provider_encoded);
    my $options = $roundtrip->{guidance_addons}[0]{options};
    ok(JSON::XS::is_bool($options->{lastmix_graph_persistence}) && $options->{lastmix_graph_persistence}, 'provider true remains a JSON true');
    ok(JSON::XS::is_bool($options->{future_option}{nested}[0]) && !$options->{future_option}{nested}[0], 'nested provider false remains a JSON false');
    ok(JSON::XS::is_bool($options->{future_option}{nested}[1]) && $options->{future_option}{nested}[1], 'nested provider true remains a JSON true');
}
my $within_built = Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
    7, 'preview-duration-within', '/tmp/semantic-evidence.json', {
        addition_purpose => 'extend_playlist', addition_amount_mode => 'target_duration',
        target_duration_minutes => 2, artist_window => 0, album_window => 0, track_window => 0,
    },
);
is($within_built->{request}->{extension}->{target_track_count}, 2,
    'duration request allows the unextended source when already in range');
ok(!eval { Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
    7, 'preview-too-long', '/tmp/semantic-evidence.json', {
        addition_purpose => 'extend_playlist', addition_amount_mode => 'target_duration',
        target_duration_minutes => 1, artist_window => 0, album_window => 0, track_window => 0,
    }); 1 }, 'duration request rejects a source longer than the upper tolerance');
{
    local $TestTrack::seconds;
    ok(!eval { Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
        7, 'preview-no-duration', '/tmp/semantic-evidence.json', {
            addition_purpose => 'extend_playlist', addition_amount_mode => 'target_duration',
            target_duration_minutes => 4, artist_window => 0, album_window => 0, track_window => 0,
        }); 1 }, 'duration request rejects a source with missing track durations');
}
$built->{capability}->{bounded_signal_families_v1} = 1;
{
    no warnings 'redefine';
    local *Plugins::BetterCallBliss::GuidanceProviderDiscovery::native_spi_config = sub {
        return {id=>'third-party-native', spi_version=>3, program=>'/trusted/provider', options=>{}, artifacts=>[], resources=>[]};
    };
    my $request = {selection=>{guidance_as_of_unix_seconds=>1790208000}};
    my $artifacts = {candidate_identities=>{path=>'/private/candidates',sha256=>'b' x 64},
        provider_policies=>{'third-party'=>{valid=>1,enabled=>1,effective=>{
            bad=>60, good=>40, bad_mode_level=>25, mode=>'future_mode', share=>50, out_of_range=>101}}}};
    Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons($request, {
        discovered_guidance_providers=>[{provider_id=>'third-party',available=>1,descriptor=>{
            native_spi=>{provider_id=>'third-party-native'}, controls=>[
                {key=>'bad',guidance_channel=>'future_channel',guidance_policy=>'future_policy'},
                {key=>'bad_mode_level',guidance_channel=>'artist',guidance_policy=>'target_share_or_bounded',guidance_mode_key=>'mode'},
                {key=>'share',guidance_channel=>'genre',guidance_policy=>'target_share'},
                {key=>'out_of_range',guidance_channel=>'bad_rating',guidance_policy=>'bounded_influence'},
                {key=>'good',guidance_channel=>'rating',guidance_policy=>'bounded_influence'}]}}],
    }, $artifacts);
    is_deeply($request->{guidance_policy}, [
        {provider_id=>'third-party-native',channel=>'genre',weight=>1,target_percent=>50},
        {provider_id=>'third-party-native',channel=>'rating',weight=>0.4}],
        'unsupported guidance policy is not silently interpreted as bounded influence');
    like($artifacts->{guidance_provider_diagnostics}[0]{message}, qr/unsupported/i,
        'unsupported policy is diagnosed without disabling a supported independent channel');
    like($artifacts->{guidance_provider_diagnostics}[1]{message}, qr/unsupported/i,
        'unsupported policy mode is diagnosed without aborting the job');
    like($artifacts->{guidance_provider_diagnostics}[2]{message}, qr/range/i,
        'out-of-range policy values are rejected independently');
    ok(scalar(grep { /third-party: unsupported policy for channel future_channel/ } @TestLog::WARNINGS),
        'unsupported policy is visible in the server log');
    ok(scalar(grep { /third-party: unsupported mode for channel artist/ } @TestLog::WARNINGS),
        'unsupported mode is visible in the server log');
}
{
    no warnings 'redefine';
    local *Plugins::BetterCallBliss::GuidanceProviderDiscovery::native_spi_config = sub { return {
        id=>'third-party-native', spi_version=>3, program=>'/trusted/provider', options=>{}, artifacts=>[], resources=>[],
        resources_v3=>[{kind=>'features', path=>'/trusted/features', access=>'read_only', consistency=>{kind=>'snapshot',generation=>'digest'}}],
    } };
    my $request = {selection=>{guidance_as_of_unix_seconds=>1790208000}};
    my $artifacts = {candidate_identities=>{path=>'/private/candidates',sha256=>'b' x 64},
        provider_policies=>{'third-party'=>{valid=>1,enabled=>1,effective=>{strength=>50}}}};
    Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons($request, {
        discovered_guidance_providers=>[{provider_id=>'third-party',available=>1,descriptor=>{
            native_spi=>{provider_id=>'third-party-native'}, controls=>[{key=>'strength',guidance_channel=>'rating'}]}}],
    }, $artifacts);
    is_deeply($request->{guidance_addons}, [], 'unleased snapshot is not handed to the optimizer');
    like($artifacts->{guidance_provider_diagnostics}[0]{message}, qr/lease/, 'unavailable lease is diagnosed');
    ok(scalar(grep { /third-party.*lease/ } @TestLog::WARNINGS), 'unavailable lease is visible in the server log');
}
{
    open my $jobs_fh, '<', 'BetterCallBliss/Jobs.pm' or die $!;
    local $/;
    my $jobs_source = <$jobs_fh>;
    like($jobs_source, qr/track_identities\s*=>\s*\$built->\{request\}->\{artifacts\}\s*->\{track_identities\}/s,
        'optimizer launch forwards the trusted identity artifact to guidance configuration');
}
{
    no warnings 'redefine';
    local *Plugins::BetterCallBliss::GuidanceProviderDiscovery::native_spi_config = sub {
        my ($provider) = @_;
        return {id=>$provider->{descriptor}{native_spi}{provider_id}, spi_version=>3,
            program=>'/trusted/provider', options=>{}, artifacts=>[], resources=>[]};
    };
    my @providers = (
        {provider_id=>'lastfm', available=>1, descriptor=>{
            native_spi=>{provider_id=>'lastfm-guidance'}, controls=>[
                {key=>'artist_mode'},
                {key=>'artist_level', guidance_channel=>'lastfm_artist', guidance_policy=>'target_share_or_bounded', guidance_mode_key=>'artist_mode'},
                {key=>'track_level', guidance_channel=>'lastfm_track'},
            ]}},
        {provider_id=>'listenbrainz', available=>1, descriptor=>{
            native_spi=>{provider_id=>'listenbrainz-guidance'}, controls=>[
                {key=>'artist_mode'},
                {key=>'artist_level', guidance_channel=>'listenbrainz_artist', guidance_policy=>'target_share_or_bounded', guidance_mode_key=>'artist_mode'},
            ]}},
        {provider_id=>'library-signals', available=>1, descriptor=>{
            native_spi=>{provider_id=>'library-signals-guidance'}, controls=>[
                {key=>'playcount_influence', guidance_channel=>'playcount'},
            ]}},
    );
    my $request = {selection=>{guidance_as_of_unix_seconds=>1790208000}};
    my $artifacts = {candidate_identities=>{path=>'/private/candidates',sha256=>'b' x 64}, provider_policies=>{
        lastfm=>{valid=>1,enabled=>1,effective=>{artist_mode=>'target_share',artist_level=>75,track_level=>25}},
        listenbrainz=>{valid=>1,enabled=>1,effective=>{artist_mode=>'bounded_influence',artist_level=>60}},
        'library-signals'=>{valid=>1,enabled=>1,effective=>{playcount_influence=>-80}},
    }};
    Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons($request,
        {discovered_guidance_providers=>\@providers}, $artifacts);
    is_deeply([map {$_->{id}} @{$request->{guidance_addons}}],
        [qw(lastfm-guidance listenbrainz-guidance library-signals-guidance)],
        'all three enabled SPIv3 providers reach the optimizer');
    is_deeply($request->{guidance_policy}, [
        {provider_id=>'lastfm-guidance',channel=>'lastfm_artist',weight=>1,target_percent=>75},
        {provider_id=>'lastfm-guidance',channel=>'lastfm_track',weight=>0.25},
        {provider_id=>'listenbrainz-guidance',channel=>'listenbrainz_artist',weight=>0.6},
        {provider_id=>'library-signals-guidance',channel=>'playcount',weight=>-0.8},
    ], 'simultaneous provider policies retain their separate modes and signed weights');
}
Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons(
    $built->{request},
    $built->{capability},
    {
        semantic_evidence => {
            path => '/private/job/semantic-evidence.json',
            sha256 => 'a' x 64,
        },
        candidate_identities => {
            path => '/private/cache/candidate-identities.json',
            sha256 => 'b' x 64,
        },
        track_identities => { path => '/private/cache/track-identities.sqlite', sha256 => 'c' x 64 },
        provider_policies => $built->{options}->{guidance_provider_policies},
        provider_artifacts => {
            lastfm => {
                lastfm_relations_artifact => {
                    kind => 'resolved-lastfm-evidence-v1',
                    path => '/private/job/semantic-evidence.json',
                    sha256 => 'a' x 64,
                },
            },
        },
    },
);
is($Plugins::BetterCallBliss::GuidanceProviderDiscovery::last_context->{bounded_signal_families_v1}, 1,
    'native provider receives the negotiated bounded-family capability');
is($Plugins::BetterCallBliss::GuidanceProviderDiscovery::last_context->{track_identity_snapshot},
    '/private/cache/track-identities.sqlite', 'provider receives the trusted frozen track identity snapshot');
is($Plugins::BetterCallBliss::GuidanceProviderDiscovery::last_context->{track_identity_snapshot_sha256},
    'c' x 64, 'provider receives the frozen snapshot integrity hash');
my $logged_shortlist = "$built->{request}->{extension}->{shortlist_limit}";
$built->{request}->{extension}->{allow_opening_track} = 0;
Plugins::BetterCallBliss::RequestBuilder::normalize_request_types(
    $built->{request},
);
my $json = JSON::XS->new->canonical->pretty->encode($built->{request});
my $request = JSON::XS->new->decode($json);

is($request->{repeat_windows}->{artist_identity_mode}, 'shared_artist',
    'artist repeat identity mode is serialized as a string enum');
is_deeply($request->{source_tracks}->[0]->{artist_identity_keys}, [],
    'source tracks carry structured artist identity keys even without LMS contributor metadata');

is($request->{extension}->{gap_context_mode}, 'frozen',
    'adaptive gap context is serialized as a string enum');
is($request->{extension}->{shortlist_limit}, 256, 'shortlist is numeric');
like(
    $json,
    qr/"shortlist_limit"\s*:\s*256\b/,
    'shortlist is serialized as a JSON integer',
);
unlike(
    $json,
    qr/"shortlist_limit"\s*:\s*"256"/,
    'shortlist is never serialized as a JSON string',
);
ok(!exists $request->{selection}->{recording_guidance_percent},
    'legacy Last.fm guidance is not carried in optimizer selection settings');
ok(!exists $request->{selection}->{artist_guidance_percent},
    'legacy artist guidance is not carried in optimizer selection settings');
ok(!exists $request->{selection}->{playcount_influence},
    'local listening guidance is not carried in optimizer selection settings');
ok(!exists $request->{selection}->{last_played_influence},
    'last-played guidance is not carried in optimizer selection settings');
ok(!exists $request->{selection}->{library_age_influence},
    'library-age guidance is not carried in optimizer selection settings');
is_deeply($request->{guidance_policy}, [
    {provider_id => 'lastfm-guidance', channel => 'lastfm_track', weight => 0.75},
    {provider_id => 'lastfm-guidance', channel => 'lastfm_artist', weight => 1, target_percent => 75},
    {provider_id => 'library-signals-guidance', channel => 'playcount', weight => -0.35},
    {provider_id => 'library-signals-guidance', channel => 'last_played', weight => -0.8},
    {provider_id => 'library-signals-guidance', channel => 'library_age', weight => 0.45},
], 'Last.fm policy kinds and signed local-library preferences become separate policies');

my $zero_lastfm_request = {
    selection => {
        recording_guidance_percent => 0,
        artist_guidance_percent => 0,
        playcount_influence => 0,
        last_played_influence => 0,
        library_age_influence => 0,
    },
};
Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons(
    $zero_lastfm_request,
    $built->{capability},
    {
        semantic_evidence => {
            path => '/private/job/semantic-evidence.json',
            sha256 => 'a' x 64,
        },
    },
);
is_deeply($zero_lastfm_request->{guidance_addons}, [],
    'zero Last.fm targets do not start the Last.fm provider');
is_deeply($request->{guidance_addons}, [
    {
        id => 'lastfm-guidance',
        program => '/trusted/provider/bin/bliss-guidance-lastfm',
        options => {
            acquisition_mode => 'artifact',
            lastfm_track_influence => 75,
            lastfm_artist_mode => 'target_share',
            lastfm_artist_level => 75,
        },
        artifacts => [{
            kind => 'resolved-lastfm-evidence-v1',
            path => '/private/job/semantic-evidence.json',
            sha256 => 'a' x 64,
        }],
        resources => [],
        timeout_ms => 5000,
    },
    {
        id => 'library-signals-guidance',
        program => '/trusted/provider/bin/bliss-guidance-library-signals',
        options => {
            as_of_unix_seconds => 1790208000,
            last_played_horizon_days => 180,
            library_age_horizon_days => 365,
        },
        artifacts => [{
            kind => 'eligible-candidate-identities-v1',
            path => '/private/cache/candidate-identities.json',
            sha256 => 'b' x 64,
        }],
        resources => [{
            kind => 'lms-persist-sqlite-v1',
            path => '/trusted/lms/persist.db',
            access => 'read_only',
        }],
        timeout_ms => 5000,
    },
], 'only trusted capability paths produce provider descriptors');
my $zero_local_request = {
    selection => {
        playcount_influence => 0,
        last_played_influence => 0,
        library_age_influence => 0,
    },
};
Plugins::BetterCallBliss::RequestBuilder::configure_guidance_addons(
    $zero_local_request,
    $built->{capability},
    {
        candidate_identities => {
            path => '/private/cache/candidate-identities.json',
            sha256 => 'b' x 64,
        },
        provider_policies => {
            'library-signals' => {
                valid => 1,
                enabled => 1,
                effective => {
                    playcount_influence => 0,
                    last_played_influence => 0,
                    library_age_influence => 0,
                    last_played_horizon_days => 180,
                    library_age_horizon_days => 365,
                },
            },
        },
    },
);
is_deeply($zero_local_request->{guidance_addons}, [],
    'all-zero local-library controls do not start the library-signals provider');
ok(!exists $request->{scoring}->{captured_blissmixer_preferences}->{playcount_influence},
    'provider-owned play-count guidance is not attributed to BlissMixer provenance');
ok(JSON::XS::is_bool($request->{candidate_policy}->{genre}->{restrict_genres}),
    'genre restriction is serialized as a JSON boolean');
ok($request->{candidate_policy}->{genre}->{restrict_genres},
    'enabled BlissMixer genre restriction is carried into every request');
ok(JSON::XS::is_bool($request->{candidate_policy}->{genre}->{exclude_christmas}),
    'Christmas exclusion is serialized as a JSON boolean');
ok($request->{candidate_policy}->{genre}->{exclude_christmas},
    'effective BlissMixer Christmas exclusion is carried into every request');
is_deeply($request->{candidate_policy}->{genre}->{genre_groups},
    [['Rock', 'Hard Rock'], ['Jazz*']],
    'configured BlissMixer genre groups and glob patterns are preserved');
ok(!$request->{candidate_policy}->{genre}->{match_all_genres},
    'match-all genre mode is carried as false');
ok($request->{candidate_policy}->{genre}->{use_track_genre},
    'per-track genre mode is carried as true');
ok(JSON::XS::is_bool(
        $request->{scoring}->{captured_blissmixer_preferences}->{filter_xmas}),
    'captured configured Christmas preference remains a JSON boolean');
ok(
    JSON::XS::is_bool($request->{extension}->{allow_opening_track}),
    'opening flag remains a JSON boolean',
);
ok(
    !$request->{extension}->{allow_opening_track},
    'opening flag is false',
);
like(
    $json,
    qr/"allow_opening_track"\s*:\s*false\b/,
    'opening flag is serialized as JSON false',
);
ok(
    JSON::XS::is_bool($request->{output}->{include_private_paths}),
    'output flag remains a JSON boolean',
);
ok(!exists $request->{scoring}->{captured_blissmixer_preferences}->{learned_blend},
    'extension-owned learned blend is not attributed to captured BlissMixer preferences');
like(
    $json,
    qr/"title"\s*:\s*"1999"/,
    'digit-only track titles remain JSON strings',
);
like(
    $json,
    qr/"album"\s*:\s*"1984"/,
    'digit-only album names remain JSON strings',
);

$Plugins::BetterCallBliss::JobOptions::algorithm = 'static';
$Plugins::BetterCallBliss::JobOptions::extension_mode = 'automatic';
$Plugins::BetterCallBliss::JobOptions::max_added_tracks = '20';
my $automatic_needs_spacing = eval {
    Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
        7, 'preview-json-types-automatic-needs-spacing',
        '/tmp/semantic-evidence.json', {},
    );
    1;
};
ok(!$automatic_needs_spacing,
    'difficult-transition repair fails before optimizer launch when repeat spacing is needed');
like($@, qr/Add spacing tracks as needed/s,
    'difficult-transition repair points users to the dedicated spacing-track mode');

$Plugins::BetterCallBliss::JobOptions::extension_mode = 'fixed_source_extension';
$Plugins::BetterCallBliss::JobOptions::target_track_count = '11';
my $extension_too_small = eval {
    Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
        7, 'preview-json-types-extension-too-small',
        '/tmp/semantic-evidence.json', {},
    );
    1;
};
ok(!$extension_too_small,
    'fixed-source extension fails early when the chosen target cannot satisfy repeat windows');
like($@, qr/final playlist of at least 12 tracks.*current request targets 11 tracks/s,
    'fixed-source extension failure reports the chosen target and minimum feasible target');

$Plugins::BetterCallBliss::JobOptions::extension_mode = 'fixed_source_extension';
$Plugins::BetterCallBliss::JobOptions::addition_purpose = 'satisfy_constraints';
$Plugins::BetterCallBliss::JobOptions::max_added_tracks = '20';
$Plugins::BetterCallBliss::JobOptions::static_weights = {
    tempo => 8, timbre => 30, loudness => 9, chroma => 57,
};
my $static = Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
    7, 'preview-json-types-spacing', '/tmp/semantic-evidence.json', {},
);
cmp_ok(abs($static->{request}->{scoring}->{feature_weights}->[0] - 8 / 104 * 25),
    '<', 0.000001, 'preview scoring uses the captured Extras weights');
$Plugins::BetterCallBliss::JobOptions::static_weights = undef;
is($static->{request}->{extension}->{mode}, 'repeat_window_repair',
    'spacing-track repair uses the native minimum-total repair mode');
is($static->{options}->{target_track_count}, 12,
    'spacing diagnostics retain the preflight lower-bound start target');
ok(!exists $static->{request}->{extension}->{target_track_count},
    'spacing-track repair does not turn the lower-bound preflight into a target');
is($static->{request}->{extension}->{max_added_tracks}, 20,
    'spacing-track repair gives the optimizer the maximum additions budget for dynamic growth');

$Plugins::BetterCallBliss::JobOptions::addition_purpose = 'automatic_improvement';
$Plugins::BetterCallBliss::JobOptions::extension_mode = 'automatic_improvement';
my $combined = Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
    7, 'preview-json-types-combined', '/tmp/semantic-evidence.json', {},
);
is($combined->{request}->{extension}->{mode}, 'automatic_improvement',
    'combined goals select the native automatic-improvement mode');
is(JSON::XS->new->encode($combined->{request}->{extension}->{satisfy_repeat_windows}), 'true',
    'spacing goal is a JSON boolean');
is(JSON::XS->new->encode($combined->{request}->{extension}->{smooth_transitions}), 'true',
    'smoothing goal is a JSON boolean');
is($combined->{request}->{extension}->{max_added_tracks}, 20,
    'combined phases share the submitted budget');
$Plugins::BetterCallBliss::JobOptions::satisfy_repeat_windows = 0;
my $smoothing_conflict = eval {
    Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
        7, 'preview-json-types-smoothing-conflict', '/tmp/semantic-evidence.json', {},
    );
    1;
};
ok(!$smoothing_conflict, 'smoothing alone rejects an impossible source before launch');
like($@, qr/enable.*spacing/i, 'smoothing conflict points to the spacing goal');
{
    package TestDiverseTrack;
    our @ISA = ('TestTrack');
    sub artistName { return $_[0]->{artist_name} }
    sub albumname { return 'album ' . $_[0]->{id} }
}
{
    no warnings 'redefine';
    local *TestPlaylist::tracks = sub {
        return map {
            my $track = TestDiverseTrack->new($_, "track $_");
            $track->{artist_name} = $_ <= 2 ? 'Repeated artist' : "artist $_";
            $track;
        } 1..8;
    };
    my $local_conflict = eval {
        Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
            7, 'preview-preserved-local-conflict', '/tmp/semantic-evidence.json', {},
        );
        1;
    };
    ok(!$local_conflict, 'smoothing alone rejects a preserved local repeat even when overall capacity is sufficient');
    like($@, qr/enable.*spacing/i, 'preserved local repeat explains how to enable spacing');
}
$Plugins::BetterCallBliss::JobOptions::satisfy_repeat_windows = 1;
$Plugins::BetterCallBliss::JobOptions::addition_purpose = 'satisfy_constraints';
$Plugins::BetterCallBliss::JobOptions::extension_mode = 'fixed_source_extension';
ok(!exists $static->{request}->{extension}->{gap_context_mode},
    'Static spacing-track repair omits the Adaptive-only gap-context policy');

$Plugins::BetterCallBliss::JobOptions::max_added_tracks = '4';
my $spacing_too_small = eval {
    Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
        7, 'preview-json-types-spacing-too-small',
        '/tmp/semantic-evidence.json', {},
    );
    1;
};
ok(!$spacing_too_small,
    'spacing-track repair fails before optimizer launch when the maximum is too small');
like($@, qr/final playlist of at least 12 tracks.*current request targets 6 tracks/s,
    'spacing-track repair failure reports the minimum feasible target');

$Plugins::BetterCallBliss::JobOptions::algorithm = 'adaptive';
$Plugins::BetterCallBliss::JobOptions::addition_purpose = 'fixed_gap_count';
$Plugins::BetterCallBliss::JobOptions::extension_mode = 'fixed_gap_count';
$Plugins::BetterCallBliss::JobOptions::tracks_per_gap = '2';
my $fixed_gap = Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
    7, 'preview-json-types-fixed-gap', '/tmp/semantic-evidence.json', {},
);
my $fixed_gap_json = JSON::XS->new->canonical->encode($fixed_gap->{request});
my $fixed_gap_request = JSON::XS->new->decode($fixed_gap_json);
is($fixed_gap_request->{extension}->{mode}, 'fixed_gap_count',
    'fixed-gap workflow uses the native fixed-gap request mode');
is($fixed_gap_request->{extension}->{tracks_per_gap}, 2,
    'fixed-gap bridge count is serialized as an integer');
is($fixed_gap_request->{extension}->{gap_context_mode}, 'frozen',
    'fixed-gap workflow carries the selected adaptive context policy');
is($fixed_gap->{options}->{additional_track_count}, 2,
    'fixed-gap workflow derives B times S minus one additions');
is($fixed_gap->{options}->{target_track_count}, 4,
    'fixed-gap workflow derives the final playlist size');

$Plugins::BetterCallBliss::JobOptions::algorithm = 'adaptive';
$Plugins::BetterCallBliss::JobOptions::addition_purpose = '';
$Plugins::BetterCallBliss::JobOptions::extension_mode = 'double_count';
$Plugins::BetterCallBliss::JobOptions::max_added_tracks = '8';
$Plugins::BetterCallBliss::JobOptions::target_track_count = '25';
$Plugins::BetterCallBliss::JobOptions::additional_track_count = '1';
$Plugins::BetterCallBliss::JobOptions::bridge_target_track_count = '25';
my $double = Plugins::BetterCallBliss::RequestBuilder::build_reorder_request(
    7, 'preview-json-types-double', '/tmp/semantic-evidence.json', {},
);
my $double_json = JSON::XS->new->canonical->pretty->encode($double->{request});
my $double_request = JSON::XS->new->decode($double_json);
is($double_request->{extension}->{mode}, 'exact_count',
    'double track count uses the native exact-count request');
is($double_request->{extension}->{additional_track_count}, 2,
    'double track count derives one addition per source track');
ok(JSON::XS::is_bool($double_request->{extension}->{allow_opening_track}),
    'double-count opening flag is a JSON boolean');
ok($double_request->{extension}->{allow_opening_track},
    'double-count enables an endpoint slot when internal gaps are insufficient');
like($double_json, qr/"allow_opening_track"\s*:\s*true\b/,
    'double-count opening flag is serialized as JSON true');
$Plugins::BetterCallBliss::JobOptions::extension_mode = 'destination_route';
my $destination = Plugins::BetterCallBliss::RequestBuilder::build_sequence_request(
    'Bliss me there test',
    [TestTrack->new(42, '1999'), TestTrack->new(43, '1234')],
    'preview-json-types-destination',
    '/tmp/semantic-evidence.json',
    {},
    [TestTrack->new(42, '1999'), TestTrack->new(42, '1999')],
);
my $destination_json = JSON::XS->new->canonical->pretty->encode($destination->{request});
my $destination_request = JSON::XS->new->decode($destination_json);
is($destination_request->{route}->{ordering_policy}, 'queue_destination',
    'destination route uses its first-class locked ordering policy');
is($destination_request->{route}->{start_track_id}, 'lms-track-42',
    'destination route locks the queue-tail source track');
is($destination_request->{route}->{destination_track_id}, 'lms-track-43',
    'destination route locks the selected target track');
ok(!exists $destination_request->{route}->{destination_track_ids},
    'single-track routes retain the wire shape accepted by older optimizers');
is($destination_request->{extension}->{mode}, 'destination_route',
    'destination route uses the dedicated native extension mode');
is($destination_request->{scoring}->{algorithm}, 'adaptive',
    'destination route inherits the selected BlissMixer strategy');
is($destination_request->{scoring}->{adaptive}->{seed_limit}, 3,
    'destination route carries the BlissMixer adaptive context limit');
is($destination_request->{scoring}->{adaptive}->{learned_percent}, 20,
    'destination route carries the configured learned-matrix blend');
is($destination_request->{extension}->{destination_mode}, 'automatic',
    'destination route carries the automatic length policy');
is($destination_request->{extension}->{direct_transition_caution}, 'cautious',
    'destination route carries the automatic direct-transition caution');
is(scalar @{$destination_request->{source_tracks}}, 2,
    'only the queue tail and destination are route members');
is(scalar @{$destination_request->{history_tracks}}, 2,
    'listening history is serialized separately from route members');
is_deeply([map { $_->{id} } @{$destination_request->{history_tracks}}],
    [qw(lms-track-42 lms-track-42)], 'repeated listening history remains intact');
is($destination_request->{extension}->{max_added_tracks}, 4,
    'destination maximum is serialized as a JSON integer');
is($destination_request->{extension}->{min_added_tracks}, 0,
    'destination minimum is serialized as a JSON integer');
is($destination_request->{extension}->{search_effort}, 'fast',
    'destination route carries its selected search effort');
is($destination_request->{extension}->{candidate_limit}, 6,
    'Fast destination search uses the bounded candidate width');
is($destination_request->{extension}->{shortlist_limit}, 128,
    'Fast destination search uses the bounded shortlist');
is($destination_request->{extension}->{trigger_percentile}, 0.7,
    'destination quality threshold is serialized as a JSON number');
is($destination_request->{selection}->{variation_percent}, 25,
    'destination route carries per-job variation');
is($destination_request->{selection}->{generation_seed}, 123456,
    'destination route carries its reproducible generation seed');
unlike($destination_json, qr/"max_added_tracks"\s*:\s*"4"/,
    'destination numeric fields are never serialized as strings');
unlike($destination_json, qr/"min_added_tracks"\s*:\s*"0"/,
    'destination minimum is never serialized as a string');

my $round_trip = Plugins::BetterCallBliss::RequestBuilder::build_sequence_request(
    'Bliss me there and back again test',
    [
        TestTrack->new(42, '1999'),
        TestTrack->new(43, '1234'),
        TestTrack->new(44, '2001'),
    ],
    'preview-json-types-round-trip',
    '/tmp/semantic-evidence.json',
    {},
    [TestTrack->new(41, '1984')],
    1,
);
my $round_request = JSON::XS->new->decode(
    JSON::XS->new->canonical->encode($round_trip->{request}),
);
is($round_request->{route}->{start_track_id}, 'lms-track-42',
    'round-trip route locks the currently playing start');
is($round_request->{route}->{destination_track_id}, 'lms-track-43',
    'round-trip route locks the selected waypoint');
is($round_request->{route}->{rejoin_track_id}, 'lms-track-44',
    'round-trip route locks the first upcoming rejoin track');
is(scalar @{$round_request->{source_tracks}}, 3,
    'round-trip request contains exactly its three audible anchors');

my $album_round_trip = Plugins::BetterCallBliss::RequestBuilder::build_sequence_request(
    'Bliss me through a complete album and back test',
    [
        TestTrack->new(42, '1999'),
        TestTrack->new(43, '1234'),
        TestTrack->new(44, '1235'),
        TestTrack->new(45, '1236'),
        TestTrack->new(46, '2001'),
    ],
    'preview-json-types-album-round-trip',
    '/tmp/semantic-evidence.json',
    {},
    [TestTrack->new(41, '1984')],
    1,
    3,
);
my $album_round_request = JSON::XS->new->decode(
    JSON::XS->new->canonical->encode($album_round_trip->{request}),
);
is($album_round_request->{route}->{start_track_id}, 'lms-track-42',
    'album route locks the current-song entrance');
is_deeply($album_round_request->{route}->{destination_track_ids},
    [qw(lms-track-43 lms-track-44 lms-track-45)],
    'album route carries every destination track in canonical order');
is($album_round_request->{route}->{destination_track_id}, 'lms-track-43',
    'album route keeps the first destination track as its compatible entrance anchor');
is($album_round_request->{route}->{rejoin_track_id}, 'lms-track-46',
    'album round trip locks the queue rejoin after the album exit');
is(scalar @{$album_round_request->{source_tracks}}, 5,
    'album round trip keeps start, complete album, and rejoin as route members');

my $identity_spacing_source = [
    {
        artist => 'Queen & David Bowie', album => 'Hot Space',
        artist_identity_keys => ['artist-mbid:queen', 'artist-mbid:bowie'],
        primary_artist_identity_key => 'artist-mbid:bowie',
    },
    {artist => 'Other Artist', album => 'Other Album'},
    {
        artist => 'Queen', album => 'The Game',
        artist_identity_keys => ['artist-mbid:queen'],
        primary_artist_identity_key => 'artist-mbid:queen',
    },
];
is(
    Plugins::BetterCallBliss::RequestBuilder::_minimum_repeat_safe_target(
        $identity_spacing_source,
        {artist_window => 5, album_window => 0, artist_repeat_mode => 'shared_artist'},
    ),
    7,
    'spacing capacity counts every shared collaboration artist identity',
);
is(
    Plugins::BetterCallBliss::RequestBuilder::_minimum_repeat_safe_target(
        $identity_spacing_source,
        {artist_window => 5, album_window => 0, artist_repeat_mode => 'primary_artist'},
    ),
    3,
    'primary-artist spacing ignores a non-primary collaboration member',
);
is(
    Plugins::BetterCallBliss::RequestBuilder::_minimum_repeat_safe_target(
        $identity_spacing_source,
        {artist_window => 5, album_window => 0, artist_repeat_mode => 'exact_bliss_credit'},
    ),
    3,
    'legacy exact-credit spacing retains display-credit behavior',
);

my $positional_spacing_source = [
    {
        id => 'lms-track-1', artist => 'Repeated Artist', album => 'One',
        artist_identity_keys => ['artist-mbid:repeated'],
    },
    {
        id => 'lms-track-2', artist => 'Repeated Artist', album => 'Two',
        artist_identity_keys => ['artist-mbid:repeated'],
    },
    map {
        {
            id => 'lms-track-' . ($_ + 2), artist => 'Artist ' . $_,
            album => 'Album ' . $_,
            artist_identity_keys => ['artist-mbid:artist-' . $_],
        }
    } 1 .. 8,
];
is(
    Plugins::BetterCallBliss::RequestBuilder::_minimum_repeat_spacing_additions_for_order(
        $positional_spacing_source,
        {
            artist_window => 5, album_window => 0, track_window => 0,
            artist_repeat_mode => 'shared_artist',
        },
    ),
    5,
    'preserved adjacent artist repeats require local spacing even when the total source count is already large',
);

my $already_safe_source = [
    $positional_spacing_source->[0],
    @{$positional_spacing_source}[2 .. 7],
    $positional_spacing_source->[1],
];
is(
    Plugins::BetterCallBliss::RequestBuilder::_minimum_repeat_spacing_additions_for_order(
        $already_safe_source,
        {
            artist_window => 5, album_window => 0, track_window => 0,
            artist_repeat_mode => 'shared_artist',
        },
    ),
    0,
    'preserved source order needs no spacing when repeated artists are already beyond the window',
);

done_testing();
