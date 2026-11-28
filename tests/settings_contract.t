use strict;
use warnings;
use FindBin;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;

BEGIN {
    package main;
    sub STATISTICS () { 1 }

    package Slim::Web::Settings;
    sub handler { return $_[2] }
    $INC{'Slim/Web/Settings.pm'} = __FILE__;

    package Slim::Web::HTTP::CSRF;
    sub protectName { return $_[1] }
    sub protectURI { return $_[1] }
    $INC{'Slim/Web/HTTP/CSRF.pm'} = __FILE__;

    package TestSettingsPrefs;
    our %values = (
        'plugin.blissmixerlab' => {},
        'plugin.blissmixer' => {},
        server => {httpport => 9000},
    );
    sub get { return $values{$_[0]->{name}}{$_[1]} }
    sub set { $values{$_[0]->{name}}{$_[1]} = $_[2] }

    package Slim::Utils::Prefs;
    sub preferences { return bless {name => $_[0]}, 'TestSettingsPrefs' }
    sub dir { return $TestSettingsPrefs::directory || '/missing-test-prefs' }
    sub import {
        no strict 'refs';
        *{caller() . '::preferences'} = \&preferences;
    }
    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;
    package Slim::Music::VirtualLibraries;
    sub getLibraries { return { jazz => {}, christmas => {} } }
    sub getNameForId { return $_[1] }
    $INC{'Slim/Music/VirtualLibraries.pm'} = __FILE__;

    package Slim::Utils::Misc;
    sub findbin { return '/test/bliss-learner' }
    $INC{'Slim/Utils/Misc.pm'} = __FILE__;

    package Slim::Utils::Network;
    sub serverAddr { return '127.0.0.1' }
    $INC{'Slim/Utils/Network.pm'} = __FILE__;

    package Slim::Utils::OSDetect;
    sub dirsFor { return '/missing-test-prefs' }
    $INC{'Slim/Utils/OSDetect.pm'} = __FILE__;

    package Slim::Utils::PluginManager;
    sub dataForPlugin { return {version => '0.10.0'} }
    sub isEnabled { return 1 }
    sub enabledPlugins { return ('Plugins::LibrarySignals::Plugin') }
    $INC{'Slim/Utils/PluginManager.pm'} = __FILE__;

    package Slim::Utils::Strings;
    our $material_label_missing = 0;
    sub string { return undef if $_[0] eq 'PLUGIN_MATERIAL_SKIN_SET_PLAYER_LIB' && $material_label_missing; return "localized:$_[0]" }
    sub stringExists { return !$material_label_missing }
    sub import {
        no strict 'refs';
        *{caller() . '::string'} = \&string;
    }
    $INC{'Slim/Utils/Strings.pm'} = __FILE__;

    package Slim::Utils::Versions;
    sub compareVersions { return 0 }
    $INC{'Slim/Utils/Versions.pm'} = __FILE__;

    package Plugins::BlissMixer::CandidateSelection;
    $INC{'Plugins/BlissMixer/CandidateSelection.pm'} = __FILE__;

    package Plugins::BlissMixer::Plugin;
    sub _lastfmNormalizeArtist { return }
    sub _fetchSimilarArtistsForSeeds { return }

    package Plugins::LibrarySignals::Plugin;
    sub guidance_provider_descriptor_v1 {
        return {
            protocol_version => 1,
            provider_id => 'library-signals',
            display_name => 'Bliss Guidance: Library Signals',
            settings_uri => 'plugins/LibrarySignals/settings/librarysignals.html',
            capabilities => [qw(play_count last_played library_age)],
            scopes => ['global_candidate'],
            settings_schema_version => 1,
            controls => [
                { key => 'playcount_influence', type => 'integer', minimum => -100, maximum => 100, factory_default => 0, host_overridable => 1, guidance_channel => 'playcount', render_as => 'slider' },
                { key => 'last_played_influence', type => 'integer', minimum => -100, maximum => 100, factory_default => 0, host_overridable => 1, guidance_channel => 'last_played', render_as => 'slider' },
                { key => 'last_played_horizon_days', type => 'integer', minimum => 30, maximum => 1825, factory_default => 180, host_overridable => 1, render_as => 'number' },
                { key => 'library_age_influence', type => 'integer', minimum => -100, maximum => 100, factory_default => 0, host_overridable => 1, guidance_channel => 'library_age', render_as => 'slider' },
                { key => 'library_age_horizon_days', type => 'integer', minimum => 30, maximum => 3650, factory_default => 365, host_overridable => 1, render_as => 'number' },
                { key => 'use_alternative_play_count', type => 'boolean', factory_default => 0, host_overridable => 1 },
                { key => 'source', type => 'enum', values => [qw(lastmix api_key)], factory_default => 'lastmix', host_overridable => 1 },
            ],
            native_spi => {
                provider_id => 'library-signals-guidance', spi_version => 2,
                protocol => 'bliss-guidance-jsonl-v2',
                channels => { play_count => 'playcount', last_played => 'last_played', library_age => 'library_age' },
                artifact_kinds => ['eligible-candidate-identities-v1'], resource_kinds => ['lms-persist-sqlite-v1'],
            },
        };
    }
    sub guidance_provider_defaults_v1 {
        return {
            playcount_influence => 0,
            last_played_influence => 0,
            last_played_horizon_days => 180,
            library_age_influence => 0,
            library_age_horizon_days => 365,
            use_alternative_play_count => 0,
            source => 'lastmix',
            settings_revision => 1,
        };
    }
    sub guidance_provider_status_v1 { return { available => 1 } }
}

use lib "$FindBin::Bin/..";
require Plugins::BlissMixerLab::Settings;

is(Plugins::BlissMixerLab::Settings->name(), 'BLISSMIXERLAB',
    'settings menu uses the catalog-backed plugin name token');
is(
    Plugins::BlissMixerLab::Settings->page(),
    'plugins/BlissMixerLab/settings/blissmixerlab.html',
    'settings page keeps the sidecar route',
);
my (undef, @preference_names) = Plugins::BlissMixerLab::Settings->prefs();
is_deeply(
    \@preference_names,
    [qw(learned_blend artist_repeat_mode last_played_influence last_played_horizon_days library_age_influence library_age_horizon_days triplets_backup_path)],
    'settings expose only user-meaningful experimental preferences',
);

my %request_host = (host => '192.168.1.111:9000');
Plugins::BlissMixerLab::Settings->beforeRender(\%request_host);
is($request_host{material_player_library_label}, 'localized:PLUGIN_MATERIAL_SKIN_SET_PLAYER_LIB', 'warning uses Material setting translation');
{
    local $Slim::Utils::Strings::material_label_missing = 1;
    my %view;
    Plugins::BlissMixerLab::Settings->beforeRender(\%view);
    is($view{material_player_library_label}, 'localized:BLISSMIXERLAB_MATERIAL_SETTING_FALLBACK', 'warning falls back when Material translation is unavailable');
}
is($request_host{library_transition_genre_retry}, 1, 'genre retry is enabled by default');
Plugins::BlissMixerLab::Settings->handler(undef, { library_transition_genre_retry_present => 1 });
ok(!exists $TestSettingsPrefs::values{'plugin.blissmixerlab'}{library_transition_genre_retry}, 'unsaved edits do not change genre retry');
Plugins::BlissMixerLab::Settings->handler(undef, { saveSettings => 1, library_transition_genre_retry_present => 1 });
is($TestSettingsPrefs::values{'plugin.blissmixerlab'}{library_transition_genre_retry}, 0, 'saving unchecked disables genre retry');
Plugins::BlissMixerLab::Settings->handler(undef, { saveSettings => 1, library_transition_genre_retry_present => 1, library_transition_genre_retry => 1 });
is($TestSettingsPrefs::values{'plugin.blissmixerlab'}{library_transition_genre_retry}, 1, 'saving checked enables genre retry');
is(
    $request_host{jsonrpc_url},
    'http://192.168.1.111:9000/jsonrpc.js',
    'JSON-RPC uses the browser-facing LMS request host',
);
ok($request_host{upstream_compatible}, 'compatible upstream is reported');
is($request_host{upstream_version}, '0.10.0',
    'the displayed upstream version comes from the live loaded manifest');
ok(!$request_host{no_learner_binary}, 'available sidecar learner is reported');
is($request_host{backup_success_text}, 'localized:BLISSMIXERLAB_BACKUP_SUCCESS',
    'dynamic JavaScript messages are localized before rendering');
is($request_host{backup_now_text}, 'localized:BLISSMIXERLAB_BACKUP_NOW',
    'backup button text is localized before rendering like upstream');
is($request_host{learning_start_text},
    'localized:BLISSMIXERLAB_LEARNING_START_TIME',
    'live learner start time label is localized before rendering');
is($request_host{learning_duration_text},
    'localized:BLISSMIXERLAB_LEARNING_DURATION',
    'live learner duration label is localized before rendering');
is($request_host{learning_status_text},
    'localized:BLISSMIXERLAB_LEARNING_STATUS',
    'live learner progress label is localized before rendering');
is(
    $request_host{guidance_provider_sections}->[0]->{provider_id},
    'library-signals',
    'the discoverable Library Signals provider is rendered for an opt-in host',
);
is(
    $request_host{guidance_provider_section_count},
    1,
    'Lab supplies an explicit provider-section count for settings rendering',
);
ok(
    !$request_host{guidance_provider_sections}->[0]->{enabled},
    'a newly discovered provider remains disabled until Lab explicitly enables it',
);
ok(
    exists $request_host{legacy_local_signals_visible},
    'Lab explicitly supplies the legacy-local-signals visibility state',
);
ok(
    !$request_host{legacy_local_signals_visible},
    'a discovered Library Signals provider replaces the legacy direct control group even while disabled',
);
my ($last_played_horizon_control) = grep {
    $_->{key} eq 'last_played_horizon_days'
} @{$request_host{guidance_provider_sections}->[0]->{controls}};
is(
    $last_played_horizon_control->{render_as},
    'number',
    'Lab preserves the provider-declared control presentation',
);
is(
    $request_host{guidance_provider_sections}->[0]->{enable_field_name},
    'pref_guidance_provider_library-signals_enabled',
    'provider enable field follows the shared host contract',
);
my $playcount_control = $request_host{guidance_provider_sections}->[0]->{controls}->[0];
is(
    $playcount_control->{field_name},
    'pref_guidance_provider_library-signals_playcount_influence',
    'provider control field follows the shared host contract',
);
is(
    $playcount_control->{inherit_field_name},
    'inherit_guidance_provider_library-signals_playcount_influence',
    'provider control has Better Call Bliss style inheritance marker',
);
is(
    $playcount_control->{dirty_field_name},
    'dirty_guidance_provider_library-signals_playcount_influence',
    'provider control has Better Call Bliss style dirty marker',
);
is($playcount_control->{origin}, 'provider_default',
    'a new provider control reports its provider setting origin');
is($playcount_control->{origin_label_token},
    'BLISSMIXERLAB_GUIDANCE_PROVIDER_ORIGIN_PROVIDER',
    'provider origin is rendered with the Lab-localized human label');
my ($apc_control) = grep {
    $_->{key} eq 'use_alternative_play_count'
} @{$request_host{guidance_provider_sections}->[0]->{controls}};
is($apc_control->{type}, 'boolean',
    'Lab renders the provider-declared APC source as a checkbox');

my %fallback_host;
Plugins::BlissMixerLab::Settings->beforeRender(\%fallback_host);
is(
    $fallback_host{jsonrpc_url},
    'http://127.0.0.1:9000/jsonrpc.js',
    'server address is used only when the request has no host',
);

my %submitted = (
    pref_last_played_influence => -101,
    pref_last_played_horizon_days => 1,
    pref_library_age_influence => 101,
    pref_library_age_horizon_days => 10000,
);
Plugins::BlissMixerLab::Settings->handler(undef, \%submitted);
is($submitted{pref_last_played_influence}, -100,
    'submitted last-played influence preserves the signed lower bound');
is($submitted{pref_last_played_horizon_days}, 30,
    'submitted last-played horizon preserves the lower bound');
is($submitted{pref_library_age_influence}, 100,
    'submitted library-age influence preserves the signed upper bound');
is($submitted{pref_library_age_horizon_days}, 3650,
    'submitted library-age horizon preserves the upper bound');

$TestSettingsPrefs::values{'plugin.blissmixer'}{playcount_influence} = -80;
$TestSettingsPrefs::values{'plugin.blissmixerlab'}{last_played_influence} = -60;
$TestSettingsPrefs::values{'plugin.blissmixerlab'}{last_played_horizon_days} = 180;
$TestSettingsPrefs::values{'plugin.blissmixerlab'}{library_age_influence} = 70;
$TestSettingsPrefs::values{'plugin.blissmixerlab'}{library_age_horizon_days} = 365;
my %enable_provider = (
    saveSettings => 1,
    'pref_guidance_provider_library-signals_enabled' => 1,
);
Plugins::BlissMixerLab::Settings->handler(undef, \%enable_provider);
my $provider_state = $TestSettingsPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state};
is_deeply(
    $provider_state->{providers}{'library-signals'}{overrides},
    {},
    'first provider enable starts from provider settings like Better Call Bliss',
);

Plugins::BlissMixerLab::Settings->beforeRender(\%request_host);
$playcount_control = $request_host{guidance_provider_sections}->[0]->{controls}->[0];
is($playcount_control->{origin}, 'provider_default',
    'first provider enable visibly inherits the provider setting');

my %save_host_override = (
    saveSettings => 1,
    'pref_guidance_provider_library-signals_enabled' => 1,
    'pref_guidance_provider_library-signals_playcount_influence' => -79,
    'dirty_guidance_provider_library-signals_playcount_influence' => 0,
);
Plugins::BlissMixerLab::Settings->handler(undef, \%save_host_override);
Plugins::BlissMixerLab::Settings->beforeRender(\%request_host);
$playcount_control = $request_host{guidance_provider_sections}->[0]->{controls}->[0];
is($playcount_control->{origin}, 'host_override',
    'a changed submitted Lab value reports Bliss Mixer Lab setting even without a client-side dirty marker');
is($playcount_control->{origin_label_token},
    'BLISSMIXERLAB_GUIDANCE_PROVIDER_ORIGIN_HOST',
    'the Lab override uses the Lab-localized origin annotation');

my %use_inherited_default = (
    saveSettings => 1,
    'pref_guidance_provider_library-signals_enabled' => 1,
    'inherit_guidance_provider_library-signals_playcount_influence' => 1,
    'dirty_guidance_provider_library-signals_playcount_influence' => 0,
);
Plugins::BlissMixerLab::Settings->handler(undef, \%use_inherited_default);
$provider_state = $TestSettingsPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state};
ok(!exists $provider_state->{providers}{'library-signals'}{overrides}{playcount_influence},
    'explicit save after Use inherited default clears the Lab override');

Plugins::BlissMixerLab::Settings->beforeRender(\%request_host);
$playcount_control = $request_host{guidance_provider_sections}->[0]->{controls}->[0];
is($playcount_control->{origin}, 'provider_default',
    'cleared host override returns the visible origin to Provider setting');

my %enable_apc_override = (
    saveSettings => 1,
    'pref_guidance_provider_library-signals_enabled' => 1,
    'pref_guidance_provider_library-signals_use_alternative_play_count' => 1,
    'dirty_guidance_provider_library-signals_use_alternative_play_count' => 1,
);
Plugins::BlissMixerLab::Settings->handler(undef, \%enable_apc_override);
$provider_state = $TestSettingsPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state};
is($provider_state->{providers}{'library-signals'}{overrides}{use_alternative_play_count}, 1,
    'Lab saves a checked APC source as a host override');

my %disable_apc_override = (
    saveSettings => 1,
    'pref_guidance_provider_library-signals_enabled' => 1,
    'dirty_guidance_provider_library-signals_use_alternative_play_count' => 1,
);
Plugins::BlissMixerLab::Settings->handler(undef, \%disable_apc_override);
$provider_state = $TestSettingsPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state};
is($provider_state->{providers}{'library-signals'}{overrides}{use_alternative_play_count}, 0,
    'Lab saves an unchecked dirty APC source as false');

my %save_enum_override = (
    saveSettings => 1,
    'pref_guidance_provider_library-signals_enabled' => 1,
    'pref_guidance_provider_library-signals_source' => 'api_key',
    'dirty_guidance_provider_library-signals_source' => 1,
);
Plugins::BlissMixerLab::Settings->handler(undef, \%save_enum_override);
$provider_state = $TestSettingsPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state};
is($provider_state->{providers}{'library-signals'}{overrides}{source}, 'api_key',
    'Lab saves an enum provider control as a host override');

my $template = do {
    local $/;
    open my $fh, '<', "$FindBin::Bin/../BlissMixerLab/HTML/EN/plugins/BlissMixerLab/settings/blissmixerlab.html"
        or die "cannot read settings template: $!";
    <$fh>;
};
my $strings = do {
    local $/;
    open my $fh, '<', "$FindBin::Bin/../BlissMixerLab/strings.txt"
        or die "cannot read strings: $!";
    <$fh>;
};
my $guidance_partial = do {
    local $/;
    open my $fh, '<', "$FindBin::Bin/../BlissMixerLab/HTML/EN/plugins/BlissGuidance/settings/guidance-provider-controls.html"
        or die "cannot read shared guidance partial: $!";
    <$fh>;
};
my $guidance_script = do {
    local $/;
    open my $fh, '<', "$FindBin::Bin/../BlissMixerLab/HTML/EN/plugins/BlissGuidance/settings/guidance-provider-controls.js"
        or die "cannot read shared guidance script: $!";
    <$fh>;
};
like($template, qr/PROCESS\s+"plugins\/BlissGuidance\/settings\/guidance-provider-controls\.html"/,
    'settings template has a dedicated discoverable-guidance section');
like($template, qr/name="pref_artist_repeat_mode"/,
    'settings expose the artist repeat identity policy');
like($template, qr/value="shared_artist".*value="primary_artist".*value="exact_bliss_credit"/s,
    'artist repeat identity policy offers all three shared contract values');
like(
    $strings,
    qr/BLISSMIXERLAB_ARTIST_REPEAT_MODE_DESC.*?<b>Any shared credited artist:<\/b>.*?<br\/><br\/>.*?<b>Primary artist only:<\/b>.*?<br\/><br\/>.*?<b>Exact Bliss artist credit:<\/b>.*?<br\/><br\/>The first two options prefer MusicBrainz artist IDs/s,
    'artist repeat tooltip follows the structured upstream tooltip style',
);
unlike(
    $strings,
    qr/<b>Identity matching:<\/b>/,
    'identity fallback note is an unlabelled final paragraph',
);
unlike(
    $strings,
    qr/BLISSMIXERLAB_ARTIST_REPEAT_EXACT\n\tEN\t[^\n]*\(legacy\)/,
    'exact-credit option label does not expose the implementation-history qualifier',
);
like($template, qr/IF\s+guidance_provider_section_count\s*>\s*0/,
    'settings template gates the discoverable-guidance section on the explicit count');
like($guidance_partial, qr/provider\.controls/,
    'settings template renders controls from the provider descriptor');
like($guidance_partial, qr/control\.render_as == 'slider'/,
    'settings template preserves provider slider versus number presentation');
unlike($template, qr/lastfm_track_guidance_percent|lastfm_artist_reranking_strategy|lastfm_artist_influence_percent/,
    'obsolete Lab-owned Last.fm controls are absent from the settings template');
like($template, qr/guidance-providers-section-header/,
    'provider controls use their own collapsible section like Better Call Bliss');
like($guidance_partial, qr/data-guidance-provider-controls=/,
    'provider enable controls use the Better Call Bliss data contract');
like($guidance_partial, qr/data-guidance-inherited-field=/,
    'provider controls expose the Better Call Bliss inherited-default contract');
like($guidance_partial, qr/data-guidance-dirty-marker=/,
    'provider controls expose the Better Call Bliss dirty-marker contract');
like($guidance_partial, qr/guidance-origin-\[\% control\.field_name/,
    'provider controls render the Better Call Bliss value-origin annotation');
like($guidance_partial, qr/guidance_ui\.reset_token/,
    'provider reset control uses the same user-facing action as Better Call Bliss');
like($template, qr/BlissGuidanceHostControls\.bindGuidanceInheritedDefaultButtons\(document\)/,
    'provider reset buttons use the Better Call Bliss client-side handler');
like($template, qr/BlissGuidanceHostControls\.bindGuidanceInheritedMarkers\(document\)/,
    'provider controls use the Better Call Bliss dirty-state handler');
like($guidance_script, qr/bindGuidanceProviderControls/,
    'shared guidance script preserves immediate provider-toggle handling');
like($template, qr/restoreSectionState\('guidance-providers-section', false\)/,
    'provider section restores its collapse state like Better Call Bliss');

my $temp_prefs = tempdir(CLEANUP => 1);
$TestSettingsPrefs::directory = $temp_prefs;
for my $case (
    ['off', 0, 0], ['to_player', 1, 0], ['to_browser', 0, 1], ['both', 1, 1],
) {
    my ($mode, $player, $browser) = @$case;
    $TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_sync_config} = {toPlayer => $player, toBrowser => $browser};
    my %view;
    Plugins::BlissMixerLab::Settings->beforeRender(\%view);
    is($view{material_sync_mode}, $mode, "existing settings display as $mode");
    Plugins::BlissMixerLab::Settings->handler(undef, {saveSettings => 1, material_sync_present => 1, material_sync_mode => $mode});
    is_deeply($TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_sync_config}, {toPlayer => $player, toBrowser => $browser}, "saving $mode preserves both directions");
}
$TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_transfer_libraries} = 1;
$TestSettingsPrefs::values{'plugin.material-skin'}{setPlayerLibrary} = 1;
my %conflict_view;
Plugins::BlissMixerLab::Settings->beforeRender(\%conflict_view);
ok($conflict_view{material_library_conflict}, 'server Material setting marks conflicting controls disabled');
Plugins::BlissMixerLab::Settings->handler(undef, {saveSettings => 1, material_sync_present => 1});
is_deeply($TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_sync_config}, {toPlayer => 1, toBrowser => 1}, 'save during conflict retains synchronization preferences');
is($TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_transfer_libraries}, 1, 'save during conflict retains queue transfer preference');
Plugins::BlissMixerLab::Settings->handler(undef, {saveSettings => 1, material_sync_present => 1, material_sync_mode => 'off'});
is_deeply($TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_sync_config}, {toPlayer => 1, toBrowser => 1}, 'stale or forged submission cannot change disabled preferences');
$TestSettingsPrefs::values{'plugin.material-skin'}{setPlayerLibrary} = 0;
Plugins::BlissMixerLab::Settings->handler(undef, {saveSettings => 1, material_sync_present => 1});
is_deeply($TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_sync_config}, {toPlayer => 1, toBrowser => 1}, 'a stale disabled form cannot erase settings after conflict clears');
my $config_before = $TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_sync_config};
Plugins::BlissMixerLab::Settings->handler(undef, { material_sync_present => 1, material_sync_to_player => 1 });
is($TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_sync_config}, $config_before, 'unsaved changes do not activate synchronization');
my %save_sync = (saveSettings => 1, material_sync_present => 1, material_sync_mode => 'to_player', christmas_exceptions_present => 1, christmas_exception_christmas => 1);
Plugins::BlissMixerLab::Settings->handler(undef, \%save_sync);
is_deeply($TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_sync_config}, {toPlayer => 1, toBrowser => 0}, 'save persists independent synchronization directions');
is_deeply($TestSettingsPrefs::values{'plugin.blissmixerlab'}{christmas_exception_libraries}, ['christmas'], 'save persists selected library identity');
ok(-e File::Spec->catfile($temp_prefs, 'material-skin', 'custom.js'), 'save installs Material loader');
my %disable_sync = (saveSettings => 1, material_sync_present => 1, material_sync_mode => 'off');
Plugins::BlissMixerLab::Settings->handler(undef, \%disable_sync);
is_deeply($TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_sync_config}, {toPlayer => 0, toBrowser => 0}, 'disabling is saved');
my %save_transfer = (saveSettings => 1, material_sync_present => 1, material_sync_mode => 'off', material_transfer_libraries => 1);
Plugins::BlissMixerLab::Settings->handler(undef, \%save_transfer);
is($TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_transfer_libraries}, 1, 'queue library transfer is saved independently of synchronization');
my %disable_transfer = (saveSettings => 1, material_sync_present => 1, material_sync_mode => 'off');
Plugins::BlissMixerLab::Settings->handler(undef, \%disable_transfer);
is($TestSettingsPrefs::values{'plugin.blissmixerlab'}{material_transfer_libraries}, 0, 'queue library transfer can be disabled');

done_testing();
