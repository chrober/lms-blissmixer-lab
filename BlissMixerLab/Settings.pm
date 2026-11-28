package Plugins::BlissMixerLab::Settings;

#
# Bliss Mixer Lab companion for Lyrion Music Server
#
# Licence: GPL v3
#

use strict;
use base qw(Slim::Web::Settings);

use File::Basename qw(dirname);
use File::Spec;
use Slim::Utils::Misc;
use Slim::Utils::Network;
use Slim::Utils::OSDetect;
use Slim::Utils::PluginManager;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);
use Slim::Utils::Versions;

# The shared host package is vendored below BlissMixerLab/Plugins by
# scripts/sync-guidance-host.ps1.  Keeping it beneath this sidecar makes the
# release self-contained without claiming a package-manager dependency.
use lib dirname(__FILE__);
use Plugins::BlissGuidance::Discovery;
use Plugins::BlissGuidance::Policy;
use Plugins::BlissGuidance::SettingsModel;
use Plugins::BlissMixerLab::MaterialLoader;

my $prefs = preferences('plugin.blissmixerlab');
my $serverprefs = preferences('server');
my $materialprefs = preferences('plugin.material-skin');

sub name {
    return Slim::Web::HTTP::CSRF->protectName('BLISSMIXERLAB');
}

sub page {
    return Slim::Web::HTTP::CSRF->protectURI('plugins/BlissMixerLab/settings/blissmixerlab.html');
}

sub prefs {
    return ($prefs, 'learned_blend', 'artist_repeat_mode',
        'last_played_influence', 'last_played_horizon_days',
        'library_age_influence', 'library_age_horizon_days',
        'triplets_backup_path');
}

sub beforeRender {
    my ($class, $paramRef) = @_;

    my $dbDir = Slim::Utils::Prefs::dir() || Slim::Utils::OSDetect::dirsFor('prefs');
    my $manifest = Slim::Utils::PluginManager->dataForPlugin('Plugins::BlissMixer::Plugin');
    my $host = $paramRef->{host}
        || (Slim::Utils::Network::serverAddr() . ':' . ($serverprefs->get('httpport') || 9000));

    $paramRef->{jsonrpc_url} = "http://${host}/jsonrpc.js";
    $paramRef->{survey_url} = '/blissmixerlab/survey.html';
    $paramRef->{upstream_enabled} = $manifest ? 1 : 0;
    $paramRef->{upstream_version} = $manifest ? ($manifest->{version} || 'unknown') : '';
    $paramRef->{upstream_compatible} = $manifest
        && Slim::Utils::Versions->compareVersions($manifest->{version} || '0', '0.10.0') >= 0
        && eval { require Plugins::BlissMixer::CandidateSelection; 1 }
        && Plugins::BlissMixer::Plugin->can('_fetchSimilarArtistsForSeeds')
        && Plugins::BlissMixer::Plugin->can('_lastfmNormalizeArtist') ? 1 : 0;
    $paramRef->{database_exists} = -e File::Spec->catfile($dbDir, 'bliss.db') ? 1 : 0;
    $paramRef->{matrix_exists} = -e File::Spec->catfile($dbDir, 'learned_matrix.json') ? 1 : 0;
    my $material_sync = $prefs->get('material_sync_config');
    $material_sync = {} unless ref $material_sync eq 'HASH';
    $paramRef->{material_sync_to_player} = $material_sync->{toPlayer} ? 1 : 0;
    $paramRef->{material_sync_to_browser} = $material_sync->{toBrowser} ? 1 : 0;
    $paramRef->{material_sync_mode} = $material_sync->{toPlayer}
        ? ($material_sync->{toBrowser} ? 'both' : 'to_player')
        : ($material_sync->{toBrowser} ? 'to_browser' : 'off');
    $paramRef->{material_library_conflict} = $materialprefs->get('setPlayerLibrary') ? 1 : 0;
    $paramRef->{material_player_library_label} = Slim::Utils::Strings::stringExists('PLUGIN_MATERIAL_SKIN_SET_PLAYER_LIB')
        ? string('PLUGIN_MATERIAL_SKIN_SET_PLAYER_LIB')
        : string('BLISSMIXERLAB_MATERIAL_SETTING_FALLBACK');
    $paramRef->{material_transfer_libraries} = $prefs->get('material_transfer_libraries') ? 1 : 0;
    $paramRef->{library_transition_genre_retry} = $prefs->get('library_transition_genre_retry') // 1;
    my $exceptions = $prefs->get('christmas_exception_libraries');
    $exceptions = [] unless ref $exceptions eq 'ARRAY';
    my %selected = map { $_ => 1 } grep { defined $_ && !ref $_ } @$exceptions;
    $paramRef->{christmas_exception_choices} = [];
    if (eval { require Slim::Music::VirtualLibraries; 1 }) {
        my $libraries = Slim::Music::VirtualLibraries->getLibraries() || {};
        $paramRef->{christmas_exception_choices} = [
            map { { id => $_, name => Slim::Music::VirtualLibraries->getNameForId($_) || $_, selected => $selected{$_} ? 1 : 0 } }
            sort keys %$libraries
        ];
    }
    $paramRef->{no_learner_binary} = !Slim::Utils::Misc::findbin('bliss-learner');
    $paramRef->{learning_start_text} = string('BLISSMIXERLAB_LEARNING_START_TIME');
    $paramRef->{learning_duration_text} = string('BLISSMIXERLAB_LEARNING_DURATION');
    $paramRef->{learning_status_text} = string('BLISSMIXERLAB_LEARNING_STATUS');
    $paramRef->{learning_failed_text} = string('BLISSMIXERLAB_LEARNING_FAILED');
    $paramRef->{restore_in_progress_text} = string('BLISSMIXERLAB_RESTORE_IN_PROGRESS');
    $paramRef->{restore_success_text} = string('BLISSMIXERLAB_RESTORE_SUCCESS');
    $paramRef->{restore_failed_text} = string('BLISSMIXERLAB_RESTORE_FAILED');
    $paramRef->{backup_now_text} = string('BLISSMIXERLAB_BACKUP_NOW');
    $paramRef->{backup_success_text} = string('BLISSMIXERLAB_BACKUP_SUCCESS');
    $paramRef->{backup_failed_text} = string('BLISSMIXERLAB_BACKUP_FAILED');
    my $guidanceProviderSections = _guidance_provider_sections();
    $paramRef->{guidance_provider_sections} = $guidanceProviderSections;
    $paramRef->{guidance_provider_section_count} = scalar @{$guidanceProviderSections};
    # Once Library Signals is discovered, its provider-owned section is the
    # single source of truth.  The legacy Lab controls remain only as a
    # compatibility fallback for installations without that provider.
    $paramRef->{legacy_local_signals_visible} = !grep {
        $_->{provider_id} eq 'library-signals'
    } @{$guidanceProviderSections};
}

sub handler {
    my ($class, $client, $paramRef) = @_;
    if ($paramRef->{saveSettings} && $paramRef->{library_transition_genre_retry_present}) {
        $prefs->set('library_transition_genre_retry', $paramRef->{library_transition_genre_retry} ? 1 : 0);
    }
    if ($paramRef->{saveSettings} && $paramRef->{material_sync_present}
        && !$materialprefs->get('setPlayerLibrary')
        && defined $paramRef->{material_sync_mode}
        && $paramRef->{material_sync_mode} =~ /\A(?:off|to_player|to_browser|both)\z/) {
        my $mode = $paramRef->{material_sync_mode};
        my $new_config = {
            toPlayer => ($mode eq 'to_player' || $mode eq 'both') ? 1 : 0,
            toBrowser => ($mode eq 'to_browser' || $mode eq 'both') ? 1 : 0,
        };
        my $transfer_libraries = $paramRef->{material_transfer_libraries} ? 1 : 0;
        my $ok = 1;
        if ($new_config->{toPlayer} || $new_config->{toBrowser} || $transfer_libraries) {
            my $dir = Slim::Utils::Prefs::dir() || Slim::Utils::OSDetect::dirsFor('prefs');
            $ok = eval { Plugins::BlissMixerLab::MaterialLoader::install(
                File::Spec->catfile($dir, 'material-skin', 'custom.js')
            ); 1 };
        }
        if ($ok) {
            $prefs->set('material_sync_config', $new_config);
            $prefs->set('material_transfer_libraries', $transfer_libraries);
        } else {
            $paramRef->{warning} = string('BLISSMIXERLAB_MATERIAL_SYNC_INSTALL_FAILED');
        }
    }
    if ($paramRef->{saveSettings} && $paramRef->{christmas_exceptions_present}
        && eval { require Slim::Music::VirtualLibraries; 1 }) {
        my $libraries = Slim::Music::VirtualLibraries->getLibraries() || {};
        my @selected = grep { $paramRef->{'christmas_exception_' . $_} } keys %$libraries;
        $prefs->set('christmas_exception_libraries', [sort @selected]);
    }
    if (defined $paramRef->{pref_artist_repeat_mode}) {
        $paramRef->{pref_artist_repeat_mode} = 'shared_artist'
            unless $paramRef->{pref_artist_repeat_mode}
                =~ /^(?:shared_artist|primary_artist|exact_bliss_credit)$/;
    }
    for my $setting (
        ['pref_learned_blend', 0, 100],
        ['pref_last_played_influence', -100, 100],
        ['pref_last_played_horizon_days', 30, 1825],
        ['pref_library_age_influence', -100, 100],
        ['pref_library_age_horizon_days', 30, 3650],
    ) {
        my ($name, $minimum, $maximum) = @$setting;
        next unless defined $paramRef->{$name};
        my $value = int($paramRef->{$name});
        $value = $minimum if $value < $minimum;
        $value = $maximum if $value > $maximum;
        $paramRef->{$name} = $value;
    }
    _apply_guidance_provider_settings($paramRef);
    return $class->SUPER::handler($client, $paramRef);
}

sub _guidance_provider_sections {
    my $discovery = Plugins::BlissGuidance::Discovery::discover();
    my $all_state = _guidance_provider_state();
    return Plugins::BlissGuidance::SettingsModel::provider_sections(
        $discovery,
        $all_state,
        {
            source_labels => {
                host_override => 'Bliss Mixer Lab setting',
                provider_default => 'Provider setting',
                factory_default => 'Provider factory setting',
                job_override => 'Job setting',
            },
            field_names => {
                enabled => \&_provider_enabled_name,
                control => \&_provider_control_name,
                inherit => \&_provider_inherit_name,
                dirty => \&_provider_dirty_name,
            },
            origin_label_token => \&_origin_label_token,
            ui_labels => {
                available => string('BLISSMIXERLAB_GUIDANCE_PROVIDER_AVAILABLE'),
                unavailable => sub {
                    return string('BLISSMIXERLAB_GUIDANCE_PROVIDER_UNAVAILABLE', $_[0]);
                },
                settings => sub {
                    return string('BLISSMIXERLAB_GUIDANCE_PROVIDER_SETTINGS', $_[0]);
                },
                enabled => string('BLISSMIXERLAB_GUIDANCE_PROVIDER_ENABLED'),
                enabled_desc => string('BLISSMIXERLAB_GUIDANCE_PROVIDER_ENABLED_DESC'),
                origin_prefix => string('BLISSMIXERLAB_GUIDANCE_PROVIDER_ORIGIN'),
                host_origin => string('BLISSMIXERLAB_GUIDANCE_PROVIDER_ORIGIN_HOST'),
                origin_pending => string('BLISSMIXERLAB_GUIDANCE_PROVIDER_ORIGIN_PENDING'),
                reset => string('BLISSMIXERLAB_GUIDANCE_PROVIDER_RESET'),
            },
        },
    );
}

sub _apply_guidance_provider_settings {
    my $params = shift || {};
    return unless $params->{saveSettings};
    my $discovery = Plugins::BlissGuidance::Discovery::discover();
    my $all_state = _guidance_provider_state();
    my $changed = 0;
    for my $provider (@{$discovery->{providers} || []}) {
        next unless $provider->{available} && $provider->{provider_id};
        my $provider_id = $provider->{provider_id};
        my $enabled_name = _provider_enabled_name($provider_id);
        my $current = Plugins::BlissGuidance::Policy::host_state(
            $all_state, $provider_id,
        );
        my $current_resolved = Plugins::BlissGuidance::Policy::resolve(
            $provider, $current, {},
        );
        my $next = {
            enabled => exists($params->{$enabled_name}) ? 1 : 0,
            overrides => { %{$current->{overrides} || {}} },
        };

        for my $control (@{$provider->{descriptor}{controls} || []}) {
            my $key = $control->{key};
            next unless $key && $control->{host_overridable};
            my $inherit_name = _provider_inherit_name($provider_id, $key);
            my $dirty_name = _provider_dirty_name($provider_id, $key);
            if ($params->{$inherit_name}) {
                delete $next->{overrides}{$key};
                next;
            }
            my $name = _provider_control_name($provider_id, $key);
            if ($control->{type} eq 'boolean' && $params->{$dirty_name}) {
                my $submitted = exists($params->{$name}) ? 1 : 0;
                $next->{overrides}{$key} = $submitted
                    if Plugins::BlissGuidance::Policy::submitted_value_differs_from_effective(
                        $current_resolved->{effective}->{$key}, $submitted,
                    );
                next;
            }
            next unless exists $params->{$name}
                && (!exists $params->{$dirty_name} || $params->{$dirty_name}
                    || Plugins::BlissGuidance::Policy::submitted_value_differs_from_effective(
                        $current_resolved->{effective}->{$key}, $params->{$name},
                    ));
            $next->{overrides}{$key} = $params->{$name};
        }
        my $resolved = Plugins::BlissGuidance::Policy::resolve($provider, $next, {});
        next unless $resolved->{valid};
        $all_state = Plugins::BlissGuidance::Policy::replace_host_state(
            $all_state, $provider_id, $next,
        );
        $changed = 1;
    }
    $prefs->set('guidance_provider_state', $all_state) if $changed;
}

sub _guidance_provider_state {
    my $state = $prefs->get('guidance_provider_state');
    return ref($state) eq 'HASH' ? $state : { schema_version => 1, providers => {} };
}

sub _provider_enabled_name { return 'pref_guidance_provider_' . $_[0] . '_enabled'; }
sub _provider_control_name { return 'pref_guidance_provider_' . $_[0] . '_' . $_[1]; }
sub _provider_inherit_name { return 'inherit_guidance_provider_' . $_[0] . '_' . $_[1]; }
sub _provider_dirty_name { return 'dirty_guidance_provider_' . $_[0] . '_' . $_[1]; }

sub _origin_label_token {
    my $origin = shift || '';
    return {
        host_override    => 'BLISSMIXERLAB_GUIDANCE_PROVIDER_ORIGIN_HOST',
        provider_default => 'BLISSMIXERLAB_GUIDANCE_PROVIDER_ORIGIN_PROVIDER',
        factory_default  => 'BLISSMIXERLAB_GUIDANCE_PROVIDER_ORIGIN_FACTORY',
        job_override     => 'BLISSMIXERLAB_GUIDANCE_PROVIDER_ORIGIN_JOB',
    }->{$origin} || 'BLISSMIXERLAB_GUIDANCE_PROVIDER_ORIGIN_FACTORY';
}

1;

__END__
