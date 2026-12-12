use strict;
use warnings;
use utf8;
use FindBin;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;

BEGIN {
    package TestWebPrefs;
    our %values;
    sub get { $values{$_[1]} }
    sub set { $values{$_[1]} = $_[2] }
    package Slim::Utils::Prefs;
    sub preferences { bless {}, 'TestWebPrefs' }
    sub import { no strict 'refs'; *{caller() . '::preferences'} = \&preferences }
    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;
    package Slim::Utils::Log;
    sub logger { bless {}, 'TestWebLog' }
    package Slim::Utils::Strings;
    our $language = 'EN';
    sub string {
        my ($token, @args) = @_;
        my %values = (
            PLUGIN_BETTERCALLBLISS_AUTO_IMPROVE => { EN => 'Improve playlist automatically', DE => 'Wiedergabeliste automatisch verbessern' },
            PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_PROVIDER => { EN => '%s: %s/%s additions.', DE => '%s: %s/%s zusätzliche Titel.' },
            PLUGIN_BETTERCALLBLISS_JOB_COMPLETED_ADDED => { EN => 'Completed - added %s', DE => 'Abgeschlossen – %s hinzugefügt' },
            PLUGIN_BETTERCALLBLISS_RESULT_REASON_SPACING => { EN => 'Repeat-window spacing', DE => 'Abstand für Wiederholungsregeln' },
            PLUGIN_BETTERCALLBLISS_RESULT_REASON_SMOOTHING => { EN => 'Transition smoothing', DE => 'Übergangsverbesserung' },
            PLUGIN_BETTERCALLBLISS_EXTRAS_SCAN_PROBLEM => { EN => 'The music library is being scanned; the preview will resume when the scan finishes.', DE => 'Die Musikbibliothek wird durchsucht; die Vorschau wird fortgesetzt, sobald der Suchlauf abgeschlossen ist.' },
            PLUGIN_BETTERCALLBLISS_JOB_NOT_FOUND => { EN => 'This job is no longer available.', DE => 'Dieser Auftrag ist nicht mehr verfügbar.' },
            PLUGIN_BETTERCALLBLISS_JOB_INTERRUPTED => { EN => 'Lyrion stopped before the job finished.', DE => 'Lyrion wurde vor Abschluss des Auftrags beendet.' },
            PLUGIN_BETTERCALLBLISS_JOB_TOO_LARGE => { EN => 'This job exceeded the storage limit.', DE => 'Dieser Auftrag überschritt das Speicherlimit.' },
            PLUGIN_BETTERCALLBLISS_DEFAULTS_INVALID_JOB => { EN => 'Saved job settings are no longer valid.', DE => 'Gespeicherte Auftragseinstellungen sind nicht mehr gültig.' },
            PLUGIN_BETTERCALLBLISS_DEFAULTS_NEW_JOB_SETTINGS => { EN => 'These job settings use current plugin defaults:', DE => 'Diese Auftragseinstellungen verwenden die aktuellen Plugin-Standardwerte:' },
            PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_LASTFM => { EN => 'Last.fm: %s/%s (similar tracks: %s; similar artists: %s).', DE => 'Last.fm: %s/%s (ähnliche Titel: %s; ähnliche Interpreten: %s).' },
            PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_LISTENBRAINZ => { EN => 'ListenBrainz: %s/%s (similar tracks: %s; similar artists: %s).', DE => 'ListenBrainz: %s/%s (ähnliche Titel: %s; ähnliche Interpreten: %s).' },
            PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_PLAYCOUNT => { EN => 'Play-count guidance: %s/%s.', DE => 'Wiedergabehäufigkeit: %s/%s.' },
            PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_LAST_PLAYED => { EN => 'Last-played guidance: %s/%s.', DE => 'Letzte Wiedergabe: %s/%s.' },
            PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_LIBRARY_AGE => { EN => 'Library-age guidance: %s/%s.', DE => 'Mediatheksalter: %s/%s.' },
            PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_NONE => { EN => 'No optional adjustment: %s/%s additions.', DE => 'Keine optionale Gewichtung: %s/%s zusätzliche Titel.' },
            PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_OTHER => { EN => 'Other guidance: %s/%s additions.', DE => 'Andere Gewichtung: %s/%s zusätzliche Titel.' },
        );
        my $value = $values{$token}{$language} // $token;
        return @args ? sprintf($value, @args) : $value;
    }
    sub import { no strict 'refs'; *{caller() . '::string'} = \&string }
    $INC{'Slim/Utils/Strings.pm'} = __FILE__;
    package TestWebLog;
    sub warn {}
    package Slim::Web::HTTP;
    sub filltemplatefile { return $_[1] }
    package Plugins::BetterCallBliss::BlissCompatibility;
    sub snapshot { return {seed_limit => 3, learned_percent => 0, artist_window => 5,
        album_window => 5, track_window => 5, matrix_available => 1,
        static_weight_sliders => {tempo => 4, timbre => 30, loudness => 9, chroma => 57},
        discovered_guidance_providers => []} }
    package Plugins::BetterCallBliss::Jobs;
    our $started = 0;
    sub note_web_activity {}
    sub finish_web_response {}
    sub start_reorder_preview { $started++; return undef }
    sub status_detail { '' }
    sub status_detail_lines { [] }
    sub start_text { '' }
    sub duration_text { '' }
    sub compact_status { '' }
    package Plugins::BetterCallBliss::CandidateLibrary;
    sub active_id { '' }
    sub choices { [] }
    package Plugins::BetterCallBliss::CandidateInventory;
    sub status { {} }
    for my $module (qw(
        Slim/Schema.pm Slim/Player/Client.pm Slim/Player/Playlist.pm
        Slim/Player/Source.pm Slim/Utils/Log.pm Slim/Utils/Misc.pm
        Slim/Utils/Unicode.pm Slim/Web/HTTP.pm Slim/Web/Pages.pm
        Plugins/BetterCallBliss/AlbumDestination.pm
        Plugins/BetterCallBliss/BlissCompatibility.pm
        Plugins/BetterCallBliss/CandidateInventory.pm
        Plugins/BetterCallBliss/CandidateLibrary.pm
        Plugins/BetterCallBliss/GuidanceReporting.pm
        Plugins/BlissGuidance/SettingsModel.pm
        Plugins/BetterCallBliss/Jobs.pm Plugins/BetterCallBliss/PlaylistWriter.pm
        Plugins/BetterCallBliss/RouteMode.pm
    )) { $INC{$module} = __FILE__ }
}

use lib "$FindBin::Bin/..";
require Plugins::BetterCallBliss::Web;
my $presentation = Plugins::BetterCallBliss::Web::_guidance_presentation({
    discovered_guidance_providers => [{available=>1, descriptor=>{
        native_spi=>{provider_id=>'third-party-rating'},
        presentation=>{channel_labels=>{rating=>'RATING_LABEL'}},
    }}],
});
is($presentation->{providers}{'third-party-rating'}{channel_labels}{rating}, 'RATING_LABEL',
    'preview presentation is indexed by the native provider identity');
is($presentation->{translate}->('UNKNOWN_TOKEN'), 'UNKNOWN_TOKEN', 'presentation uses host localization');
my $conflict_summary = Plugins::BetterCallBliss::Web::_guidance_summary({
    guidance_addon_diagnostics=>[{provider_id=>'example', state=>'policy_conflict', message=>'Target share not applied'}],
});
like($conflict_summary->{text}, qr/example: Target share not applied/,
    'policy conflict explains the affected channel without claiming the whole provider is unavailable');
unlike($conflict_summary->{text}, qr/unavailable/, 'independent provider channels are not described as unavailable');
my $aggregate_stats = Plugins::BetterCallBliss::Web::_guidance_stats([
    { guidance_contributions => [ {provider_id => 'library-signals-guidance', channel => 'album_playcount'} ] },
    { guidance_contributions => [ {provider_id => 'library-signals-guidance', channel => 'artist_last_played'} ] },
    { guidance_contributions => [] },
]);
is($aggregate_stats->{album_playcount}, 1, 'album play-count guidance is counted');
is($aggregate_stats->{artist_last_played}, 1, 'artist last-played guidance is counted');
is($aggregate_stats->{playcount}, 1, 'album play-count contributes to the play-count family summary');
is($aggregate_stats->{last_played}, 1, 'artist last-played contributes to the last-played family summary');
is($aggregate_stats->{none}, 1, 'aggregate-supported additions are not reported as unguided');
my $listenbrainz_stats = Plugins::BetterCallBliss::Web::_guidance_stats([
    { guidance_contributions => [ {provider_id => 'listenbrainz-guidance', channel => 'listenbrainz_artist'} ] },
    { guidance_contributions => [ {provider_id => 'listenbrainz-guidance', channel => 'listenbrainz_track'} ] },
]);
is($listenbrainz_stats->{listenbrainz_any}, 2, 'ListenBrainz additions are counted');
is($listenbrainz_stats->{listenbrainz_artist}, 1, 'ListenBrainz artist additions are counted');
is($listenbrainz_stats->{listenbrainz_track}, 1, 'ListenBrainz track additions are counted');
is($listenbrainz_stats->{none}, 0, 'ListenBrainz-supported additions are not called unguided');
my @recent_additions = ((map { { guidance_contributions => [] } } 1 .. 56),
    (map { { guidance_contributions => [{ provider_id => 'listenbrainz-guidance', channel => 'listenbrainz_artist', contribution => 0.02 }] } } 1 .. 7));
my $recent_stats = Plugins::BetterCallBliss::Web::_guidance_stats(\@recent_additions);
my $recent_lines = Plugins::BetterCallBliss::Web::_guidance_summary_lines($recent_stats, {
    guidance_provider_policies => { lastfm => { enabled => 0 }, 'library-signals' => { enabled => 0 }, listenbrainz => { enabled => 1 } },
});
is_deeply($recent_lines, [ 'ListenBrainz: 7/63 (similar tracks: 0; similar artists: 7).', 'No optional adjustment: 56/63 additions.' ],
    'ListenBrainz-only job shows its influence and omits disabled Last.fm and library signals');
{
    local $Slim::Utils::Strings::language = 'DE';
    is_deeply(Plugins::BetterCallBliss::Web::_guidance_summary_lines($recent_stats, {
        guidance_provider_policies => { lastfm => { enabled => 0 }, 'library-signals' => { enabled => 0 }, listenbrainz => { enabled => 1 } },
    }), [ 'ListenBrainz: 7/63 (ähnliche Titel: 0; ähnliche Interpreten: 7).', 'Keine optionale Gewichtung: 56/63 zusätzliche Titel.' ],
        'German ListenBrainz-only summary shows the correct counts');
}
my $enabled_zero_stats = Plugins::BetterCallBliss::Web::_guidance_stats([{ guidance_contributions => [] }]);
is_deeply(Plugins::BetterCallBliss::Web::_guidance_summary_lines($enabled_zero_stats, {
    guidance_provider_policies => { lastfm => { enabled => 1 }, 'library-signals' => { enabled => 1, effective => { album_playcount_influence => -50 } }, listenbrainz => { enabled => 1 } },
}), [ 'Last.fm: 0/1 (similar tracks: 0; similar artists: 0).', 'ListenBrainz: 0/1 (similar tracks: 0; similar artists: 0).', 'Play-count guidance: 0/1.', 'No optional adjustment: 1/1 additions.' ],
    'enabled sources with no contribution remain visible, including aggregate library signals');
my $other_stats = Plugins::BetterCallBliss::Web::_guidance_stats([
    { guidance_contributions => [ {provider_id => 'future-guidance', channel => 'future', contribution => 0.1},
        {provider_id => 'future-guidance', channel => 'second', contribution => -0.2} ] },
    { guidance_contributions => [ {provider_id => 'future-guidance', channel => 'future', contribution => 0} ] },
]);
is($other_stats->{other}, 1, 'unknown nonzero guidance is counted as other guidance');
is($other_stats->{none}, 1, 'zero adjustment is not counted as applied guidance');
is($other_stats->{other_providers}->{'future-guidance'}, 1, 'multiple channels count once per provider and addition');
is_deeply(Plugins::BetterCallBliss::Web::_guidance_summary_lines($other_stats, {}),
    ['Other guidance: 1/2 additions.', 'future-guidance: 1/2 additions.', 'No optional adjustment: 1/2 additions.'],
    'unfamiliar contributing provider is identified without inventing disabled activity');
{
    local $Slim::Utils::Strings::language = 'DE';
    my $lines = Plugins::BetterCallBliss::Web::_guidance_summary_lines($other_stats, {});
    ok((grep { $_ eq 'future-guidance: 1/2 zusätzliche Titel.' } @$lines),
        'unfamiliar provider count uses localized host wording');
}
no warnings 'redefine';
*Plugins::BetterCallBliss::Web::_playlists = sub { [] };
*Plugins::BetterCallBliss::Web::_players = sub { [] };
*Plugins::BetterCallBliss::Web::_job_lists = sub { ([], []) };

my $response = Plugins::BetterCallBliss::Web::handler(undef, {
    save_extras_defaults => 1, run_preview => 1, playlist_id => 42,
});
my $disabled_form = Plugins::BetterCallBliss::Web::_form_from_params(
    {repeat_constraints_enabled_present => 1}, {repeat_constraints_enabled => 1});
is($disabled_form->{repeat_constraints_enabled}, 0, 'unchecked repeat checkbox remains disabled in the form');
is($Plugins::BetterCallBliss::Jobs::started, 0,
    'saving defaults never starts a preview even with a stale preview action');
ok($TestWebPrefs::values{extras_defaults}, 'save persists the profile');

Plugins::BetterCallBliss::Web::handler(undef, {
    load_extras_defaults => 1, extras_defaults_source => 'plugin',
    run_preview => 1, playlist_id => 42,
});
is($Plugins::BetterCallBliss::Jobs::started, 0,
    'loading defaults never starts a preview even with a stale preview action');

my $selection_result = Plugins::BetterCallBliss::Web::handler(undef, {
    select_extras_defaults => 1, extras_defaults_source => 'extras',
    run_preview => 1, playlist_id => 42,
});
is($$selection_result, 'ok', 'selector persistence returns a short success response');
is($TestWebPrefs::values{extras_defaults_source}, 'extras', 'selector persistence stores the choice');
is($Plugins::BetterCallBliss::Jobs::started, 0, 'selector persistence cannot start a preview');

my $job_form = Plugins::BetterCallBliss::Web::_form_from_job({
    options => {}, capability => {static_weight_sliders =>
        {tempo => 9, timbre => 30, loudness => 9, chroma => 57}},
}, {});
is($job_form->{extras_weight_tempo}, 9,
    'reopening a plugin-default job restores the captured static weights');

require "$FindBin::Bin/../BetterCallBliss/JobHistory.pm";
my $history_root = tempdir(CLEANUP => 1);
make_path("$history_root/preview-1000-editor");
my $history = Plugins::BetterCallBliss::JobHistory->new($history_root);
$history->save({
    id => 'preview-1000-editor', state => 'completed', started_at => 1000,
    playlist_id => 42, source_mode => 'saved_playlist',
    capability => { static_weight_sliders => {tempo => 9, timbre => 30, loudness => 9, chroma => 57} },
    options => { ordering_policy => 'preserve_order', extension_mode => 'automatic_improvement',
        addition_purpose => 'automatic_improvement', satisfy_repeat_windows => 0,
        smooth_transitions => 1, artist_window => 4 },
    artifact => { artifact_kind => 'adaptive-route-v1' },
});
my ($restored_job) = $history->load;
my $restored_form = Plugins::BetterCallBliss::Web::_form_from_job($restored_job, {});
is($restored_form->{playlist_id}, 42, 'reopening restored preview retains playlist');
is($restored_form->{artist_window}, 4, 'reopening restored preview retains repeat window');
is($restored_form->{satisfy_repeat_windows}, 0, 'reopening restored preview retains disabled goal');
is($restored_form->{smooth_transitions}, 1, 'reopening restored preview retains enabled goal');
is($restored_form->{extras_weight_tempo}, 9, 'reopening restored preview retains captured weights');
my $disabled_restored = Plugins::BetterCallBliss::Web::_form_from_job({
    options => {repeat_constraints_enabled => 0, artist_window => 0, album_window => 0, track_window => 0,
        saved_artist_window => 5, saved_album_window => 10, saved_track_window => 100},
}, {repeat_constraints_enabled => 1});
is($disabled_restored->{repeat_constraints_enabled}, 0, 'reopening restores unchecked repeat constraints');
is_deeply([@{$disabled_restored}{qw(artist_window album_window track_window)}], [5, 10, 100],
    'reopening restores the entered repeat windows rather than the disabled execution values');
my $restored_disabled_spacing = Plugins::BetterCallBliss::Web::_form_from_job({
    options => {repeat_constraints_enabled => 0, satisfy_repeat_windows => 0,
        saved_satisfy_repeat_windows => 1, smooth_transitions => 1},
}, {repeat_constraints_enabled => 1, satisfy_repeat_windows => 0});
is($restored_disabled_spacing->{satisfy_repeat_windows}, 1,
    'reopening retains the spacing selection while repeat rules are disabled');
my $submitted_disabled_spacing = Plugins::BetterCallBliss::Web::_form_from_params({
    repeat_constraints_enabled_present => 1, satisfy_repeat_windows_present => 1,
    saved_satisfy_repeat_windows => 1,
}, {repeat_constraints_enabled => 1, satisfy_repeat_windows => 1});
is($submitted_disabled_spacing->{satisfy_repeat_windows}, 1,
    'form processing retains the disabled spacing selection');

my $goals = Plugins::BetterCallBliss::Web::_form_from_params({
    addition_purpose => 'automatic_improvement',
    satisfy_repeat_windows_present => 1,
    smooth_transitions_present => 1,
    smooth_transitions => 1,
}, {satisfy_repeat_windows => 1, smooth_transitions => 1});
is($goals->{satisfy_repeat_windows}, 0, 'unchecked spacing remains unchecked in the editor');
is($goals->{smooth_transitions}, 1, 'checked smoothing remains checked in the editor');

my $restored_goals = Plugins::BetterCallBliss::Web::_form_from_job({
    options => {satisfy_repeat_windows => 0, smooth_transitions => 1},
}, {satisfy_repeat_windows => 1, smooth_transitions => 1});
is($restored_goals->{satisfy_repeat_windows}, 0, 'reopened preview restores unchecked spacing');
is($restored_goals->{smooth_transitions}, 1, 'reopened preview restores checked smoothing');

my $legacy_goals = {addition_purpose => 'satisfy_constraints', extension_mode => 'repeat_window_repair'};
Plugins::BetterCallBliss::Web::_migrate_legacy_automatic_goals(
    $legacy_goals, {automatic_improvement_available => 1},
);
is($legacy_goals->{addition_purpose}, 'automatic_improvement', 'legacy spacing becomes combined editor');
is($legacy_goals->{satisfy_repeat_windows}, 1, 'legacy spacing selects spacing goal');
is($legacy_goals->{smooth_transitions}, 0, 'legacy spacing does not silently enable smoothing');
is(Plugins::BetterCallBliss::Web::_addition_reason_label('spacing'), 'Repeat-window spacing',
    'spacing additions explain their purpose');
is(Plugins::BetterCallBliss::Web::_addition_reason_label('smoothing'), 'Transition smoothing',
    'smoothing additions explain their purpose');
is(Plugins::BetterCallBliss::Web::_job_mode_label({options => {
    extension_mode => 'automatic_improvement', addition_purpose => 'automatic_improvement',
}}), 'Improve playlist automatically', 'running job identifies the combined workflow');

$Slim::Utils::Strings::language = 'DE';
is_deeply(Plugins::BetterCallBliss::Web::_localized_capability_problems([
    'an LMS library scan is updating the catalog; preview will resume when it finishes',
    'another error',
]), ['Die Musikbibliothek wird durchsucht; die Vorschau wird fortgesetzt, sobald der Suchlauf abgeschlossen ist.', 'another error'],
    'scan capability message is localized without hiding other problems');
is(Plugins::BetterCallBliss::Web::_addition_reason_label('spacing'), 'Abstand für Wiederholungsregeln',
    'addition reason is localized');
my $translated_summary = Plugins::BetterCallBliss::Web::_job_summary({
    id => 'preview-test', state => 'completed', added_track_count => 3,
    options => {addition_purpose => 'automatic_improvement', extension_mode => 'automatic_improvement'}
});
is($translated_summary->{mode}, 'Wiedergabeliste automatisch verbessern',
    'recent preview mode is localized');
is($translated_summary->{status}, 'Abgeschlossen – 3 hinzugefügt',
    'recent preview completion and addition count are localized');
$Slim::Utils::Strings::language = 'EN';
is(eval { Plugins::BetterCallBliss::Web::_localized_job_error('Preview job is no longer available') },
    'This job is no longer available.', 'missing-job fallback is localized for English');
$Slim::Utils::Strings::language = 'DE';
is(eval { Plugins::BetterCallBliss::Web::_localized_job_error('Preview job is no longer available') },
    'Dieser Auftrag ist nicht mehr verfügbar.', 'missing-job fallback is localized for German');
is(Plugins::BetterCallBliss::Web::_localized_job_error('Lyrion stopped before the preview finished. Adjust the settings and run the preview again.'),
    'Lyrion wurde vor Abschluss des Auftrags beendet.', 'interrupted stored jobs use localized terminology');
is(Plugins::BetterCallBliss::Web::_localized_job_error('This preview exceeded the configured storage limit and was removed. Increase the limit and run it again.'),
    'Dieser Auftrag überschritt das Speicherlimit.', 'oversized stored jobs use localized terminology');
is(Plugins::BetterCallBliss::Web::_localized_job_error('Native optimizer diagnostic'),
    'Native optimizer diagnostic', 'native diagnostics remain unchanged');
my $localized_warnings = eval { Plugins::BetterCallBliss::Web::_localized_defaults_warnings([
    'These preview settings use current plugin defaults: artist window.',
    'Saved preview settings are no longer valid; current plugin defaults will be used.',
]) };
is_deeply($localized_warnings, ['Diese Auftragseinstellungen verwenden die aktuellen Plugin-Standardwerte: artist window.',
    'Gespeicherte Auftragseinstellungen sind nicht mehr gültig.'],
    'saved-default warnings use localized job terminology');
$Slim::Utils::Strings::language = 'EN';
{
    local *Plugins::BlissGuidance::SettingsModel::enum_options = sub { [] };
    my $sections = Plugins::BetterCallBliss::Web::_guidance_provider_sections({
        discovered_guidance_providers => [{provider_id => 'lastfm', available => 1,
            descriptor => {controls => [
                {key => 'source', type => 'enum', host_overridable => 0},
                {key => 'level', type => 'integer', host_overridable => 1},
            ]}, host_policy => {enabled => 1, valid => 1,
                effective => {source => 'api_key', level => 25}}}],
    }, {});
    is_deeply([map { $_->{key} } @{$sections->[0]{controls}}], ['level'],
        'Extras omits the provider-owned Last.fm source');
    my $fallback = Plugins::BetterCallBliss::Web::_guidance_provider_sections({
        discovered_guidance_providers => [{provider_id => 'example', available => 1,
            descriptor => {controls => [{key => 'identity', type => 'enum', host_overridable => 1,
                unavailable_value_fallback_tokens => {follow => 'EXAMPLE_FOLLOW_UNAVAILABLE'}}]},
            host_policy => {enabled => 1, valid => 1, effective => {identity => 'shared'},
                fallbacks => {identity => 'follow'}}}],
    }, {});
    is($fallback->[0]{controls}[0]{fallback_note_token}, 'EXAMPLE_FOLLOW_UNAVAILABLE',
        'Extras exposes a provider-defined explanation for a temporary policy fallback');
    my $default_fallback = Plugins::BetterCallBliss::Web::_guidance_provider_sections({
        discovered_guidance_providers => [{provider_id => 'example', available => 1,
            descriptor => {controls => [{key => 'identity', type => 'enum', host_overridable => 1,
                unavailable_value_fallback_tokens => {follow => 'EXAMPLE_FOLLOW_UNAVAILABLE'}}]},
            status => {effective_default_fallbacks => {identity => 'follow'}},
            host_policy => {enabled => 1, valid => 1, effective => {identity => 'shared'},
                origins => {identity => 'provider_default'}}}],
    }, {});
    is($default_fallback->[0]{controls}[0]{fallback_note_token}, 'EXAMPLE_FOLLOW_UNAVAILABLE',
        'Extras explains a fallback inherited from the provider default');
}
is_deeply(Plugins::BetterCallBliss::Web::_localized_capability_problems([
    'an LMS library scan is updating the catalog; preview will resume when it finishes',
]), ['The music library is being scanned; the preview will resume when the scan finishes.'],
    'scan capability message is also available in English');

done_testing();
