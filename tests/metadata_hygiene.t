use strict;
use warnings;
use FindBin;
use File::Spec;
use Test::More tests => 171;

my $root = File::Spec->catdir($FindBin::Bin, '..');
my $plugin = File::Spec->catdir($root, 'BetterCallBliss');

sub slurp {
    my $path = shift;
    open my $fh, '<:raw', $path or die "Cannot read $path: $!";
    local $/;
    return <$fh>;
}

my $install = slurp(File::Spec->catfile($plugin, 'install.xml'));
like($install, qr/<name>PLUGIN_BETTERCALLBLISS_NAME<\/name>/,
    'install.xml uses the localized plugin name token');
like($install, qr/<description>PLUGIN_BETTERCALLBLISS_DESC<\/description>/,
    'install.xml uses the localized plugin description token');
like($install, qr/<creator>Christoph O'Bermair<\/creator>/,
    'install.xml carries the expected author name');

my ($icon) = $install =~ m{<icon>([^<]+)</icon>};
ok($icon, 'install.xml declares an icon');
my $icon_path = $icon;
$icon_path =~ s{^plugins/BetterCallBliss/}{};
my $classic_web_icon = File::Spec->catfile(
    $plugin, 'HTML', 'EN', 'plugins', 'BetterCallBliss', $icon_path,
);
ok(-f $classic_web_icon,
    'declared icon exists in the classic-web plugin tree');

my $web = slurp(File::Spec->catfile($plugin, 'Web.pm'));
my ($web_icon) = $web =~ m{my \$icon\s*=\s*'([^']+)';};
is($web_icon, $icon, 'Extras and plugin metadata use the same icon');
like($icon, qr{_svg\.png$}, 'icon uses the Material Skin custom SVG naming convention');
(my $svg_icon_path = $classic_web_icon) =~ s{_svg\.png$}{.svg};
ok(-f $svg_icon_path, 'corresponding custom SVG exists');

my $strings_path = File::Spec->catfile($plugin, 'strings.txt');
my $strings = slurp($strings_path);
unlike($strings, qr/\r/,
    'strings.txt is LF-only so LMS does not retain carriage returns in tokens');

for my $token (qw(
    PLUGIN_BETTERCALLBLISS_NAME
    PLUGIN_BETTERCALLBLISS_DESC
    PLUGIN_BETTERCALLBLISS_SETTINGS
    PLUGIN_BETTERCALLBLISS_RESTART_COUNT
    PLUGIN_BETTERCALLBLISS_VARIATION_PERCENT
    PLUGIN_BETTERCALLBLISS_ARTIST_REPEAT_MODE
    PLUGIN_BETTERCALLBLISS_ROUTE_DIRECT_CAUTION
    PLUGIN_BETTERCALLBLISS_ROUTE_LENGTH_POLICY
    PLUGIN_BETTERCALLBLISS_ROUTE_SEARCH_EFFORT
    PLUGIN_BETTERCALLBLISS_ROUTE_MAX_INTERMEDIATES
    PLUGIN_BETTERCALLBLISS_ROUTE_EXACT_INTERMEDIATES
    PLUGIN_BETTERCALLBLISS_LASTFM_TRACK_GUIDANCE
    PLUGIN_BETTERCALLBLISS_LASTFM_ARTIST_GUIDANCE
)) {
    like($strings, qr/^$token\n\tEN\t[^\n]+\n\tDE\t[^\n]+/m,
        "$token has EN and DE localizations");
}

my @tokens = $strings =~ /^(PLUGIN_BETTERCALLBLISS_[A-Z0-9_]+)$/mg;
my %token_count;
$token_count{$_}++ for @tokens;
is_deeply(
    [sort grep { $token_count{$_} > 1 } keys %token_count],
    [],
    'strings.txt contains no duplicate localization tokens',
);

like(
    $strings,
    qr/PLUGIN_BETTERCALLBLISS_AUTO_TRIGGER_PERCENT_DESC.*?Difficult-transition repair.*?automatic destination routing/s,
    'shared percentile preference names both workflows that consume it',
);

my $algorithms = slurp(File::Spec->catfile($root, 'ALGORITHMS.md'));
like(
    $algorithms,
    qr/## Understanding transition-quality percentiles.*?## Bliss me there/s,
    'shared percentile explanation appears before workflow-specific sections',
);

my $extras = slurp(File::Spec->catfile(
    $plugin, 'HTML', 'EN', 'plugins', 'BetterCallBliss', 'index.html',
));
like(
    $extras,
    qr/guidance_summary.*?PLUGIN_BETTERCALLBLISS_RESULT_GUIDANCE_ACTIVITY_LABEL/s,
    'Extras presents provider guidance separately from legacy semantic evidence',
);
like(
    $extras,
    qr/<select name="gap_context_mode".*?value="rolling".*?value="frozen"/s,
    'Extras offers rolling and frozen adaptive gap-context policies',
);
like(
    $extras,
    qr/setVisible\(gapContextModeRow, \(automatic \|\| combinedAutomatic \|\| fixedGapCount\) && algorithm\.value === 'adaptive'\).*?gapContextMode\.disabled = false/s,
    'gap-context control is shown only when relevant but remains submitted so its value survives strategy changes',
);
like(
    $extras,
    qr/id="bea-live-status-banner".*?id="bea-job-overview".*?function showStartingPreviewRow.*?sessionStorage\.setItem\('bettercallbliss_preview_started_ms'.*?bea-starting-duration.*?extrasText\('PREPARING'\)/s,
    'Extras shows immediate preparation feedback in the live banner and the same job overview used by running jobs',
);
like(
    $extras,
    qr/mainForm\.addEventListener\('submit'.*?hidden\.name = submitter\.name.*?setPreviewStartButtons\(true, extrasText\('JOB_PREPARING_SHORT'\)\)/s,
    'submit handler preserves the clicked preview action before disabling the button',
);
like(
    $extras,
    qr/mainForm\.addEventListener\('submit'.*?event\.preventDefault\(\).*?BetterCallBlissPreviewStatus\.follow\(previewJobId, true, actionName\).*?fetch\(mainForm\.action/s,
    'preview submission remains in the Extras document while following the reserved job ID',
);
like(
    $extras,
    qr/function setPreviewStartButtons.*?input\[type="submit"\]\[name="run_preview"\].*?data-bea-preview-action.*?new FormData\(mainForm\)/s,
    'disabling preview buttons leaves the hidden preview action eligible for FormData serialization',
);
like(
    $extras,
    qr/new URLSearchParams\(\).*?application\/x-www-form-urlencoded.*?body: encoded\.toString\(\)/s,
    'AJAX preview submission uses the URL-encoded form format understood by LMS',
);
like(
    $extras,
    qr/var jobId = '\[% IF bettercallbliss_live_job %\].*?window\.BetterCallBlissPreviewStatus.*?if \(jobId\) startPolling\(\)/s,
    'polling is available for a restored running job even when no result job is selected',
);
like(
    $extras,
    qr/new URL\(window\.location\.href\).*?searchParams\.set\('job_id', jobId\)/s,
    'completed preview navigation retains the Material Extras URL context',
);
like(
    $extras,
    qr/if \(response\.result\.job\) \{\s*updateJobLists.*?else if \(response\.result\.state === 'not_found' && !waitingForRegistration && !startupUncertain\)/s,
    'a provisional preparation row survives not-found polls until the reserved job is registered',
);
unlike(
    $extras,
    qr/window\.setInterval\(pollJob, 1500\)/,
    'status polling does not overlap fixed-interval requests while LMS is busy',
);
like(
    $extras,
    qr/function pollJob\(\).*?pollInFlight = true;.*?pollInFlight = false;.*?schedulePoll\(1500\)/s,
    'a settled status request schedules the next poll only after releasing its in-flight guard',
);
like(
    $extras,
    qr/function nativeProgressStarted\(job\).*?state !== 'running' \|\| nativeProgressStarted\(job\).*?stopTimer\(\)/s,
    'the preparation timer remains active until native optimizer work really starts',
);
my $guidance_flow = slurp(File::Spec->catfile($root, 'docs', 'GUIDANCE_DATA_FLOW.md'));
unlike(
    $guidance_flow,
    qr/^\s*\w+(?:-->>|->>)[^\n;]*;/m,
    'sequence-diagram messages do not use Mermaid statement separators',
);
like(
    $extras,
    qr/value="satisfy_constraints".*?PLUGIN_BETTERCALLBLISS_EXTRAS_OLD_SPACING/s,
    'Extras offers a dedicated spacing-track repair purpose',
);
like(
    $strings,
    qr/Optimize and freeze the source-only order first.*?minimum number of spacing tracks needed across its gaps.*?All gaps are planned together/s,
    'spacing-track repair copy distinguishes constraint repair from difficult-transition repair',
);
like(
    $extras,
    qr/setVisible\(triggerPercentRow, automatic \|\| goalState\.showThreshold\).*?setVisible\(gapContextModeRow, \(automatic \|\| combinedAutomatic \|\| fixedGapCount\) && algorithm\.value === 'adaptive'\)/s,
    'gap-trigger controls follow smoothing while adaptive context also supports fixed-gap planning',
);
my $plugin_module = slurp(File::Spec->catfile($plugin, 'Plugin.pm'));
my $defaults_module = slurp(File::Spec->catfile($plugin, 'Defaults.pm'));
my $settings_module = slurp(File::Spec->catfile($plugin, 'Settings.pm'));
my $settings = slurp(File::Spec->catfile(
    $plugin, 'HTML', 'EN', 'plugins', 'BetterCallBliss', 'settings',
    'bettercallbliss.html',
));
my $guidance_controls = slurp(File::Spec->catfile(
    $plugin, 'HTML', 'EN', 'plugins', 'BlissGuidance', 'settings',
    'guidance-provider-controls.html',
));
my $guidance_script = slurp(File::Spec->catfile(
    $plugin, 'HTML', 'EN', 'plugins', 'BlissGuidance', 'settings',
    'guidance-provider-controls.js',
));
my $guidance_model = slurp(File::Spec->catfile(
    $plugin, 'Plugins', 'BlissGuidance', 'SettingsModel.pm',
));
like(
    $settings,
    qr/name="pref_artist_repeat_mode".*?value="shared_artist".*?value="primary_artist".*?value="exact_bliss_credit"/s,
    'settings expose all artist repeat identity policies',
);
like(
    $extras,
    qr/name="artist_repeat_mode".*?value="shared_artist".*?value="primary_artist".*?value="exact_bliss_credit"/s,
    'Extras expose the same per-job artist repeat identity policies',
);
like(
    $extras,
    qr/PLUGIN_BETTERCALLBLISS_RESULT_REPEAT_IDENTITY_LABEL.*?artist_repeat_mode_label/s,
    'completed previews report the artist repeat identity policy used',
);
like(
    $strings,
    qr/PLUGIN_BETTERCALLBLISS_ARTIST_REPEAT_MODE_DESC.*?<b>Any shared credited artist:<\/b>.*?<br\/><br\/>.*?<b>Primary artist only:<\/b>.*?<br\/><br\/>.*?<b>Exact Bliss artist credit:<\/b>.*?<br\/><br\/>The first two options prefer MusicBrainz artist IDs/s,
    'artist repeat tooltip follows the structured upstream tooltip style',
);
unlike(
    $strings,
    qr/<b>Identity matching:<\/b>/,
    'settings identity fallback note is an unlabelled final paragraph',
);
like(
    $strings,
    qr/PLUGIN_BETTERCALLBLISS_REPEAT_IDENTITY_EXPLANATION.*?<b>Any shared credited artist:<\/b>.*?<br\/><br\/>.*?<b>Primary artist only:<\/b>.*?<br\/><br\/>.*?<b>Exact Bliss artist credit:<\/b>.*?<br\/><br\/>The first two options prefer MusicBrainz artist IDs/s,
    'Extras explanation uses the same structured option-by-option format',
);
unlike(
    $extras,
    qr/<b>Identity matching:<\/b>/,
    'Extras identity fallback note is an unlabelled final paragraph',
);
unlike(
    $strings,
    qr/PLUGIN_BETTERCALLBLISS_ARTIST_REPEAT_EXACT\n\t(?:EN|DE)\t[^\n]*\((?:legacy|bisheriges Verhalten)\)/,
    'exact-credit setting option does not carry a legacy qualifier',
);
unlike(
    $extras,
    qr/Exact Bliss artist credit \(legacy\)/,
    'Extras option does not carry a legacy qualifier',
);
unlike(
    slurp(File::Spec->catfile($plugin, 'Web.pm')),
    qr/exact Bliss artist credit \(legacy\)/,
    'completed-preview label does not carry a legacy qualifier',
);
like(
    $algorithms,
    qr/Exact Bliss artist credit.*?previous default behavior/s,
    'algorithm documentation explains the exact-credit history without labeling the option legacy',
);
like(
    slurp(File::Spec->catfile($plugin, 'Web.pm')),
    qr/learned_percent artist_window artist_repeat_mode album_window/,
    'Extras retain the selected artist identity policy across preview runs',
);
like(
    $plugin_module,
    qr/use Plugins::BetterCallBliss::Defaults.*?preference_defaults.*?ensure_preference_defaults/s,
    'plugin initializes settings from the shared Better Call Bliss default table',
);
like(
    $defaults_module,
    qr/route_min_intermediates\s*=>\s*0,.*?route_max_intermediates\s*=>\s*4,.*?route_exact_intermediates\s*=>\s*2,/s,
    'shared defaults include concrete destination-route slider values',
);
like(
    $settings_module,
    qr/ensure_preference_defaults\(\$prefs\).*?\$params->\{prefs\}->\{\$name\}\s*=\s*\$prefs->get\(\$name\)/s,
    'settings page backfills and renders missing defaults before Material sliders are built',
);
like(
    $settings_module,
    qr/bliss_compatibility.*?BlissCompatibility::snapshot\(\)/s,
    'settings capture live provider compatibility from the shared runtime snapshot',
);
like(
    $settings,
    qr/PLUGIN_BETTERCALLBLISS_BLISSMIXER_OK.*?bliss_version.*?PLUGIN_BETTERCALLBLISS_DATABASE_OK.*?PLUGIN_BETTERCALLBLISS_BLISSMIXERLAB_OK.*?blissmixerlab_version.*?PLUGIN_BETTERCALLBLISS_MATRIX_OK/s,
    'settings display provider versions plus database and learned-matrix presence',
);
like(
    $settings,
    qr/compatibility-section-header.*?job-defaults-section-header.*?route-section-header.*?guidance-providers-section-header/s,
    'settings page groups preferences into collapsible sections',
);
unlike($settings, qr/roadmap-section|pref_(?:listenbrainz_enabled|semantic_cache_days|semantic_stale_days|report_retention_days)/,
    'unconnected roadmap settings are not displayed');
like(
    $settings,
    qr/<div id="compatibility-section">.*?<hr[^>]+class="sub-sep"[^>]*>.*?<\/div>.*?'compatibility-section': true/s,
    'compatibility status and its separator fold together and default to expanded',
);
like(
    $settings,
    qr/string\("<code>bliss\.db<\/code>"\).*?string\("<code>learned_matrix\.json<\/code>"\)/s,
    'compatibility resources are rendered in a fixed-width font',
);
like(
    $settings,
    qr/mskslider\..*?updateRouteLengthPolicy.*?route_min_intermediates.*?route_max_intermediates.*?route_exact_intermediates.*?route_direct_caution/s,
    'route policy disables both inapplicable inputs and Material sliders',
);
unlike(
    $settings . $extras,
    qr/lastfm_enabled|updateLastFmGuidance/,
    'Last.fm target controls have no separate enable checkbox',
);
unlike(
    $defaults_module,
    qr/lastfm_track_guidance_percent|lastfm_artist_guidance_percent|lastfm_artist_mode/,
    'Last.fm preferences are owned by the discoverable provider rather than Better Call Bliss defaults',
);
like(
    $settings_module,
    qr/_apply_guidance_provider_settings.*?guidance_provider_state/s,
    'settings persist provider-owned guidance overrides through host state',
);
like(
    $settings . $guidance_controls,
    qr/guidance_provider_sections.*?provider\.controls/s,
    'settings render discovered provider controls from their descriptor',
);
like(
    $guidance_controls . $settings_module,
    qr/provider\.settings_uri.*?guidance_ui\.settings_token.*?PLUGIN_BETTERCALLBLISS_GUIDANCE_PROVIDER_SETTINGS/s,
    'provider settings link identifies the specific provider it opens',
);
like(
    $guidance_controls,
    qr/<input type="checkbox" name="\[% provider\.enable_field_name \| html %\]" value="1".*?checked="checked"/s,
    'guidance provider activation uses a checkbox',
);
unlike(
    $settings,
    qr/<select class="stdedit" name="\[% provider\.enable_field_name \| html %\]"/s,
    'guidance provider activation no longer uses a two-value select',
);
like(
    $guidance_controls,
    qr/id="guidance-provider-controls-\[% provider\.provider_id \| html %\]" class="\[% UNLESS provider\.enabled %\]hidden\[% END %\]".*?\[% FOREACH control IN provider\.controls %\]/s,
    'provider-specific controls are present in a client-toggleable container',
);
like(
    $guidance_script,
    qr/function updateGuidanceProviderControls\(checkbox\).*?checkbox\.checked.*?classList\.toggle\('hidden', !enabled\).*?bindGuidanceProviderControls/s,
    'provider checkbox immediately reveals or hides its controls without submitting the settings form',
);
like(
    $settings,
    qr/'guidance-providers-section': false.*?setSectionShown\(id, stored === null \? defaults\[id\] : stored === 'true'\)/s,
    'guidance-provider section persists its collapsed or expanded state in local storage',
);
like(
    $guidance_controls,
    qr/control\.render_as == 'slider'.*?sliderInput_\[% control\.minimum %\]_\[% control\.maximum %\]_\[% control_step %\]/s,
    'provider descriptor selects slider rendering instead of making every integer a slider',
);
like(
    $guidance_controls,
    qr/<button type="button" class="stdclick".*?data-guidance-inherited-field=.*?data-guidance-inherited-value=/s,
    'inherited-default button is a client-side control rather than a submit action',
);
like(
    $guidance_script,
    qr/function copyGuidanceInheritedDefault\(button\).*?input\.dispatchEvent\(new Event\('change'/s,
    'inherited-default control copies its value into the ordinary form field',
);
like(
    $guidance_controls . $guidance_script,
    qr/type="hidden" name="\[% control\.inherit_field_name \| html %\]".*?data-guidance-inherited-marker=.*?marker\.value = '1'/s,
    'inherited-default control marks the next explicit save to remove its host override',
);
like(
    $guidance_controls . $guidance_script,
    qr/data-guidance-inherited-origin-label=.*?function setGuidanceOrigin.*?data-guidance-host-origin-label/s,
    'inherited-default control updates its provenance annotation before the settings are saved',
);
like(
    $guidance_controls . $guidance_script,
    qr/id="guidance-inherit-button-\[% control\.field_name \| html %\]".*?control\.origin == 'provider_default'.*?class="hidden".*?classList\.toggle\('hidden', sourceOrigin === 'provider_default'\)/s,
    'provider-default controls hide their redundant inherited-default button',
);
like(
    $settings_module,
    qr/return unless \$params->\{saveSettings\};.*?\$state->\{enabled\} = exists \$params->\{\$enable_field\} \? 1 : 0/s,
    'an unchecked provider activation checkbox disables the provider on an explicit settings save',
);
like(
    $settings_module . $guidance_model,
    qr/SettingsModel.*?inherited\s*=>.*?_inherited_value/s,
    'settings expose the provider default value for client-side inheritance through the shared model',
);
unlike(
    $plugin_module,
    qr/lastfm_track_guidance_percent|lastfm_artist_guidance_percent|lastfm_guidance_binary/,
    'plugin startup no longer owns legacy Last.fm preferences or a bundled provider binary',
);
like(
    $plugin_module,
    qr/preference_defaults_version\s*<\s*3.*?set\('preference_defaults_version',\s*3\)/s,
    'policy and saturation defaults advance the explicit preference migration version',
);
unlike(
    $extras,
    qr/id="lastfm_guidance_fields"|name="lastfm_track_guidance_percent"|name="lastfm_artist_guidance_percent"/,
    'Extras has no duplicate Last.fm fields outside descriptor-rendered provider controls',
);
like(
    $extras,
    qr/bettercallbliss_guidance_provider_sections.*?guidance_provider_.*?control\.field_name/s,
    'Extras renders per-job guidance controls from discovered provider descriptors',
);
like(
    $extras,
    qr/FOREACH option IN control\.enum_options.*?option\.value.*?option\.label_token \| string/s,
    'Extras renders localized descriptor enum options instead of empty raw-value selects',
);
like(
    $extras,
    qr/control\.render_as == 'slider'.*?sliderInput_\[% control\.minimum %\]_\[% control\.maximum %\]_1/s,
    'Extras renders a slider only when the provider explicitly requests one',
);
like(
    $settings_module,
    qr/host_override\s*=>\s*'PLUGIN_BETTERCALLBLISS_GUIDANCE_PROVIDER_ORIGIN_HOST'.*?provider_default\s*=>\s*'PLUGIN_BETTERCALLBLISS_GUIDANCE_PROVIDER_ORIGIN_PROVIDER'/s,
    'settings map internal policy provenance to localized user-facing labels',
);
like(
    $strings,
    qr/Target share deliberately seeks.*?Bounded influence gives.*?Zero disables/s,
    'setting help describes the artist policy tradeoff and zero-value disable rule',
);
unlike(
    $plugin_module,
    qr/_guidanceProviderPolicies|channel_policies|lastfm-guidance/,
    'plugin startup leaves Last.fm policy metadata to the discoverable provider',
);
like(
    $plugin_module,
    qr/\['bettercallbliss',\s*'route_to'\]\s*,\s*\[1,\s*0,\s*1,\s*\\&routeToCommand\]/s,
    'route_to requires a player and permits tagged destination parameters',
);
like(
    $plugin_module,
    qr/stillScanning\(\).*?LIBRARY_SCAN_IN_PROGRESS.*?setResultLoopHash\('item_loop'.*?type\s*=>\s*'text'.*?style\s*=>\s*'item'.*?setStatusDone\(\).*?return;.*?start_route_to_track_preview_deferred/s,
    'route_to reports an in-progress library scan as unwrapped notification text before starting a deferred job',
);
like(
    $strings,
    qr/PLUGIN_BETTERCALLBLISS_LIBRARY_SCAN_IN_PROGRESS.*?temporarily unavailable while the music library is being scanned/s,
    'the direct route scan rejection has localized user-facing text',
);

my $context_menu = slurp(File::Spec->catfile($plugin, 'ContextMenu.pm'));
like(
    $context_menu,
    qr/cmd\s*=>\s*\['bettercallbliss',\s*'route_to'\]/,
    'Bliss me there invokes a direct LMS command instead of opening Extras',
);
like(
    $context_menu,
    qr/bettercallbliss_route_to_now_playing.*?before\s*=>\s*'favorites'/s,
    'now-playing route is the first sibling track action',
);
like(
    $context_menu,
    qr/bettercallbliss_route_round_trip.*?after\s*=>\s*'bettercallbliss_route_to_now_playing'/s,
    'round-trip route is the second sibling track action',
);
like(
    $context_menu,
    qr/bettercallbliss_route_to.*?after\s*=>\s*'bettercallbliss_route_round_trip'/s,
    'queue-end route is the third sibling track action',
);
like(
    $context_menu,
    qr/AlbumInfo->registerInfoProvider\(.*?bettercallbliss_album_route_to_now_playing.*?bettercallbliss_album_route_round_trip.*?bettercallbliss_album_route_to/s,
    'the three album actions are registered in the same semantic order as track actions',
);
ok(
    $plugin_module =~ /_optimizerSupportsDestinationBlocks.*?"destination_blocks"/s
        && $plugin_module
            =~ /ContextMenu::init\(\s*\$optimizer_supports_destination_blocks/s,
    'album context actions are exposed only with an optimizer advertising destination blocks',
);
my $web_module = slurp(File::Spec->catfile($plugin, 'Web.pm'));
like(
    $web_module,
    qr/use\s+File::Basename\s+qw\(basename\s+dirname\);.*?use\s+lib\s+dirname\(__FILE__\);/s,
    'Web loads vendored guidance modules from the self-contained plugin directory',
);
like(
    $web_module,
    qr/render_as\s*=>\s*\$control->\{render_as\}.*?type\} eq 'integer' \? 'slider'/s,
    'Extras carries provider-declared control presentation metadata into its form model',
);
like(
    $web_module,
    qr/route_target_album_id.*?_form_from_job.*?route_target_album_id.*?start_route_to_track_preview/s,
    'an opened album-route job retains its album identity for recalculation',
);
like(
    $extras,
    qr/name="route_target_album_id".*?bettercallbliss_form\.route_target_album_id/s,
    'the route editor round-trips its hidden destination album ID',
);
my $album_destination = slurp(File::Spec->catfile($plugin, 'AlbumDestination.pm'));
like(
    $album_destination,
    qr/\$_->remote.*?\$_->audio.*?cannot be routed in full.*?\$a->disc.*?\$a->tracknum.*?\$a->title/s,
    'album destinations reject partial playback and use canonical disc/track ordering',
);
like(
    $context_menu,
    qr/'queue_end'.*?'now_playing'/s,
    'the one-way context actions submit distinct route sources',
);
my $jobs = slurp(File::Spec->catfile($plugin, 'Jobs.pm'));
like(
    $jobs,
    qr/use Plugins::BetterCallBliss::RepeatConflicts;.*?\$effective->\{ordering_policy\}.*?'preserve_order'.*?\$effective->\{extension_mode\}.*?'automatic'.*?RepeatConflicts::first_preserved_order_conflict.*?PRESERVED_ANCHOR_REPEAT_CONFLICT.*?if \(\$native_command eq 'bridge'\).*?CandidateInventory::prepare/s,
    'preserved-order difficult-transition conflicts are rejected before candidate capture',
);
like(
    $jobs,
    qr/sub start_reorder_preview.*?_create_deferred_sequence_job.*?_defer_web_preparation.*?build_reorder_request/s,
    'saved-playlist previews register a visible job before deferred request preparation',
);
like(
    $jobs,
    qr/sub start_queue_preview.*?_create_deferred_sequence_job.*?_defer_web_preparation.*?build_queue_request/s,
    'queue previews register a visible job before deferred snapshot preparation',
);
like(
    $jobs,
    qr/my \$existing_job = \$jobs\{\$job_id\}.*?my \$started_at.*?started_at => \$started_at/s,
    'deferred preparation preserves the job start time shown to the user',
);
like(
    $jobs,
    qr/WEB_RESPONSE_GRACE\s*=>\s*2.*?sub note_web_activity.*?sub _schedule_web_preparation.*?WEB_RESPONSE_GRACE.*?sub _defer_web_preparation.*?pending_web_preparations.*?sub finish_web_response/s,
    'HTML preview preparation waits until the initiating or reopened Extras response can finish',
);
like(
    $jobs,
    qr/playingSongIndex\(\$client\).*?for my \$index \(\$first \.\. \$source_index\)/s,
    'now-playing capture excludes queued tracks after the selected route start',
);
my $route_mode = slurp(File::Spec->catfile($plugin, 'RouteMode.pm'));
like(
    $route_mode,
    qr/now_playing.*?replace_upcoming.*?append/s,
    'one shared route-mode contract locks source selection to queue mutation',
);
like($route_mode, qr/round_trip.*?play_next/s,
    'round-trip source is centrally locked to non-destructive play-next insertion');
like($jobs, qr/route_output_skip_suffix_count.*?route_rejoin_url/s,
    'round-trip jobs preserve a locked rejoin anchor outside the inserted body');
unlike(
    $jobs,
    qr/The selected destination is already present in the upcoming queue/,
    'a round-trip waypoint may also occur later in the queue that remains preserved',
);
like(
    $plugin_module,
    qr/ROUTE_START_FAILED.*?addResult\('message',\s*\$error\).*?setStatusDone/s,
    'route precondition failures return a visible action message instead of JSON-RPC bad params',
);
like(
    $plugin_module,
    qr/my \$optimizer_supports_trusted_request\s*=\s*_optimizerSupportsTrustedRequest.*?Jobs::init\(.*?\$optimizer_supports_trusted_request/s,
    'plugin enables trusted requests only after optimizer capability detection',
);
like(
    $plugin_module,
    qr/my \$optimizer_supports_genre_policy\s*=\s*_optimizerSupportsGenrePolicy.*?BlissCompatibility::init\(.*?\$optimizer_supports_genre_policy/s,
    'plugin requires explicit optimizer support for the genre-policy contract',
);
like(
    $plugin_module,
    qr/my \$optimizer_supports_candidate_library_scope\s*=\s*_optimizerSupportsCandidateLibraryScope.*?BlissCompatibility::init\(.*?\$optimizer_supports_candidate_library_scope/s,
    'plugin requires explicit optimizer support for candidate-library scoping',
);
like(
    $plugin_module,
    qr/my \$optimizer_supports_guidance_spi_v2\s*=\s*_optimizerSupportsGuidanceSpiV2.*?BlissCompatibility::init\(.*?\$optimizer_supports_guidance_spi_v2/s,
    'plugin requires the generic guidance SPI v2 contract rather than legacy source-specific flags',
);
like(
    $plugin_module,
    qr/my \$optimizer_supports_v3_reader_lifecycle\s*=.*?GuidanceLeaseCoordinator::supports_optimizer.*?Jobs::init\(.*?\$optimizer_supports_v3_reader_lifecycle/s,
    'plugin passes the explicit v3 reader lifecycle capability to jobs',
);
my $compatibility = slurp(File::Spec->catfile($plugin, 'BlissCompatibility.pm'));
like(
    $compatibility,
    qr/preferences\('plugin\.blissmixer'\).*?preferences\('plugin\.blissmixerlab'\)/s,
    'base and extension preference namespaces are captured independently',
);
like(
    $compatibility,
    qr/MIN_BLISSMIXER_VERSION\s*=>\s*'0\.10\.0'.*?MIN_BLISSMIXERLAB_VERSION\s*=>\s*'0\.5\.0'/s,
    'compatibility records explicit minimum versions for both providers',
);
like(
    $compatibility,
    qr/learned_matrix\.json.*?matrix_available\s*=\s*\$bliss_ext->\{compatible\}\s*&&\s*-r\s+\$matrix/s,
    'the canonical learned matrix is activated only by compatible BlissMixerLab',
);
like(
    $compatibility,
    qr/filter_genres.*?filter_xmas.*?exclude_christmas.*?genre_groups.*?match_all_genres.*?use_track_genre/s,
    'Bliss compatibility captures every relevant BlissMixer genre preference',
);
like(
    $compatibility,
    qr/GuidanceProviderDiscovery::discover\(\).*?GuidanceProviderPolicy::resolve.*?discovered_guidance_providers/s,
    'compatibility discovers provider-owned guidance and resolves host policy',
);
my $request_builder = slurp(File::Spec->catfile($plugin, 'RequestBuilder.pm'));
like(
    $request_builder,
    qr/candidate_policy\s*=>\s*\{\s*genre\s*=>.*?restrict_genres.*?exclude_christmas.*?genre_groups.*?match_all_genres.*?use_track_genre/s,
    'the shared request builder applies one genre policy to all feature modes',
);
like(
    $request_builder,
    qr/CandidateLibrary::describe.*?candidate_library\s*=>\s*\$candidate_library/s,
    'the shared request builder freezes the selected virtual library for every job',
);
like(
    $request_builder,
    qr/provider_policies.*?guidance_channel.*?native_spi_config/s,
    'the request applies per-job provider controls through the trusted native factory',
);
like(
    $request_builder,
    qr/recording_guidance_percent\s*=>.*?artist_guidance_percent\s*=>/s,
    'the bridge request exposes provider-neutral recording and artist guidance strengths',
);
my $candidate_inventory_module = slurp(File::Spec->catfile(
    $plugin, 'CandidateInventory.pm',
));
like(
    $candidate_inventory_module,
    qr/candidate_identities.*?recording_mbid.*?artist_mbid/s,
    'the frozen local inventory carries the identities needed for provider resolution',
);
my $candidate_guidance = slurp(File::Spec->catfile(
    $plugin, 'CandidateGuidance.pm',
));
like(
    $jobs . $candidate_guidance,
    qr/CandidateGuidance::resolve.*?resolved_candidate_id/s,
    'Better Call Bliss resolves provider evidence to local candidate IDs before optimizer launch',
);
like(
    $jobs . $candidate_guidance,
    qr/CandidateGuidance::resolve_async.*?Slim::Utils::Timers::setTimer/s,
    'large provider-to-library matching is split across LMS timer turns',
);
like(
    $extras,
    qr/guidance_provider_\[\% provider\.provider_id.*?control\.field_name/s,
    'Extras exposes descriptor-driven per-job provider controls',
);
my $settings_page = slurp(File::Spec->catfile(
    $plugin, 'HTML', 'EN', 'plugins', 'BetterCallBliss', 'settings',
    'bettercallbliss.html',
));
unlike(
    $settings_module . $settings_page . $defaults_module,
    qr/\bpref_playcount_influence\b/,
    'Better Call Bliss does not persist a competing plugin-wide play-count setting',
);
like(
    $extras,
    qr/<select name="candidate_library_id".*?bettercallbliss_candidate_libraries.*?materialCandidateLibraryId/s,
    'Extras offers candidate libraries and follows Material active-library state initially',
);
like(
    $extras,
    qr/setVisible\(candidateLibraryRow, true\).*?setVisible\(candidateLibraryRow, additions\)/s,
    'candidate-library control stays visible for destination routes and only track-adding editor modes',
);
my $candidate_inventory = slurp(File::Spec->catfile(
    $plugin, 'CandidateInventory.pm',
));
like(
    $candidate_inventory,
    qr/library_track WHERE library = \?.*?candidate_files.*?virtual_library_excluded_bliss_row_count/s,
    'candidate inventory distinguishes selected-library additions from LMS tracks outside it',
);
like(
    $plugin_module,
    qr/candidate_library_name.*?candidate_library_track_count.*?candidate_library_allowed_bliss_row_count.*?candidate_library_excluded_bliss_row_count/s,
    'status command reports the last frozen candidate-library boundary',
);
like(
    $extras,
    qr/PLUGIN_BETTERCALLBLISS_RESULT_GENRE_POLICY_LABEL.*?genre_filter_excluded.*?genre_filter_christmas_excluded/s,
    'completed previews expose genre-filtering results',
);
like(
    $extras,
    qr/Current BlissMixerLab setting:.*?setReadOnlyWithSlider\(learnedPercent, !learnedMatrixAvailable\)/s,
    'Extras attributes and gates the optional learned blend through BlissMixerLab',
);
like(
    $jobs,
    qr/push \@params,\s*'--trusted-request'\s+if \$optimizer_supports_trusted_request/,
    'optimizer launch adds the trusted flag only when the capability is advertised',
);
like(
    $jobs,
    qr/\$job->\{state\}\s+eq\s+'completed'\s+&&\s+\$job->\{auto_apply\}.*?send_to_queue\(\$job_id/s,
    'completed quick routes automatically send their suffix to the player queue',
);
unlike(
    $extras,
    qr/first route-to-track slice|native multi-bridge gap support/,
    'Extras page no longer describes Bliss me there as an incomplete first slice',
);
like(
    $extras,
    qr/route_best_effort.*?PLUGIN_BETTERCALLBLISS_ROUTE_BEST_EFFORT/s,
    'Extras reports a quality-target miss as an explicit best-effort route',
);
my $web = slurp(File::Spec->catfile($plugin, 'Web.pm'));
like(
    $web,
    qr/my \$live_job;.*?state.*?eq 'running'.*?\$live_job \|\|= \$running_jobs->\[0\].*?bettercallbliss_live_job/s,
    'Web view exposes the selected or newest running preview independently of the opened result',
);
like(
    $web,
    qr/getPlaylistIdsSQL\('all'.*?JOIN playlist_track.*?GROUP BY tracks\.id/s,
    'Extras obtains playlist sizes in one query instead of one query per playlist',
);
like(
    $web,
    qr/my \$selected_player_id\s*=.*?\$client->id.*?JobOptions::defaults\(\s*\$capability,\s*\$selected_player_id/s,
    'Extras supplies the currently selected LMS player to queue-output defaults',
);
like(
    $extras,
    qr/id="bea-main-form".*?name="queue_player_id"\s+value="\[% bettercallbliss_form\.queue_player_id \| html %\]"/s,
    'preview submission preserves the selected player for later queue acceptance',
);
like(
    $extras,
    qr/name="queue_start_playback_present"\s+value="1".*?name="queue_start_playback"/s,
    'queue acceptance distinguishes an explicitly unchecked start-playback control',
);
like(
    $jobs,
    qr/exists \$params->\{queue_start_playback_present\}.*?exists \$params->\{queue_start_playback\}/s,
    'queue acceptance preserves an explicit unchecked start-playback choice',
);
like(
    $web,
    qr/elsif \(\$params->\{run_preview\}\).*?start_reorder_preview.*?my \$playlists = _playlists\(\)/s,
    'preview jobs are registered before the Extras selection lists are rendered',
);
my $responsive_candidate_inventory = slurp(
    File::Spec->catfile($plugin, 'CandidateInventory.pm'),
);
like(
    $responsive_candidate_inventory,
    qr/sub _candidate_library_membership.*?_yield_to_lms_if_due/s,
    'virtual-library membership capture yields to LMS while walking large libraries',
);
like(
    $responsive_candidate_inventory,
    qr/SELECT tracks\.id.*?while.*?_yield_to_lms_if_due/s,
    'candidate inventory construction yields while walking LMS tracks',
);
like(
    $responsive_candidate_inventory,
    qr/SELECT rowid, File, Title, Artist, Album.*?while.*?_yield_to_lms_if_due/s,
    'candidate inventory construction yields while walking Bliss rows',
);
unlike(
    $responsive_candidate_inventory . $jobs,
    qr/prepare_playcounts(?:_async)?/,
    'the plugin no longer walks the entire LMS library to create a play-count artifact',
);
like(
    $responsive_candidate_inventory,
    qr/_candidate_library_membership\(\$candidate_library\).*?_load_cached_inventory\(.*?\$membership_sha256, \$membership_count/s,
    'candidate inventory validates cached virtual-library membership by digest and count',
);
my $responsive_candidate_guidance = slurp(
    File::Spec->catfile($plugin, 'CandidateGuidance.pm'),
);
like(
    $responsive_candidate_guidance,
    qr/sub _index_candidates.*?_yield_to_lms\(\).*?sub resolve.*?_yield_to_lms\(\)/s,
    'Last.fm candidate matching yields during both indexing and edge resolution',
);
like(
    $responsive_candidate_inventory . $responsive_candidate_guidance,
    qr/_write_identity_lookup.*?identity_lookup_path.*?_candidate_ids_for_lookup/s,
    'persisted candidate identities avoid rebuilding the full Last.fm lookup index after restart',
);
like(
    $web,
    qr/route_best_effort.*?\$preview->\{best_effort\}/s,
    'Web view maps native best-effort metadata',
);
like(
    $web,
    qr/route_achieved_percent.*?achieved_max_leg_percentile/s,
    'Web view maps the achieved worst-leg percentile',
);
like(
    $web,
    qr/route_no_beneficial_bridge.*?no-beneficial-bridge-over-direct/s,
    'Web view maps the explicit no-beneficial-bridge outcome',
);
like(
    $extras,
    qr/route_no_beneficial_bridge.*?PLUGIN_BETTERCALLBLISS_ROUTE_CAUTIOUS_NO_BENEFIT/s,
    'Extras explains why an unhelpful bridge was not inserted',
);
like(
    $web,
    qr/route_model_comparison.*?static-weights.*?learned-matrix/s,
    'Web view maps both acoustic views for destination-route diagnostics',
);
like(
    $web,
    qr/\$view->\{additions\}\s*=\s*\\\@additions;.*?\$view->\{guidance_stats\}\s*=\s*_guidance_stats\(\$job->\{additions\}\);/s,
    'guidance totals are calculated from native additions before display rows omit their contribution details',
);
like(
    $extras,
    qr/route_adaptive_model_comparison.*?PLUGIN_BETTERCALLBLISS_ROUTE_ADAPTIVE_MODEL/s,
    'destination-route result explains that the configured adaptive context governed',
);

my $tracked = qx{git -C "$root" ls-files -- BetterCallBliss/Bin};
my @committed_binary_candidates = grep {
    m{^BetterCallBliss/Bin/[^/]+/bliss-playlist-optimizer(?:\.exe)?$}
} split /\r?\n/, $tracked;
is_deeply(\@committed_binary_candidates, [],
    'source checkout does not track native optimizer binaries');

my $release_workflow = slurp(
    File::Spec->catfile($root, '.github', 'workflows', 'release.yml'),
);
unlike(
    $release_workflow,
    qr/bliss-guidance-lastfm|LASTFM_GUIDANCE_REPO|lastfm_guidance_release/,
    'release workflow leaves the separately installed Last.fm provider out of Better Call Bliss packages',
);
unlike(
    $release_workflow,
    qr/bliss-guidance-library-signals/,
    'release workflow does not bundle separately installed local-library guidance',
);
