package Plugins::BlissMixerLab::Plugin;

#
# Bliss Mixer Lab companion for Lyrion Music Server
#
# (c) 2022-2026 Craig Drummond
# Additional sidecar adaptations (c) 2026 Christoph O'Bermair
#
# Licence: GPL v3
#

use strict;

use Config ();
use Digest::SHA qw(sha256_hex);
use Scalar::Util qw(blessed refaddr weaken);
use IO::Socket::INET;
use LWP::UserAgent;
use JSON::XS ();
use JSON::XS::VersionOneAndTwo;
use File::Basename;
use File::Spec::Functions qw(catdir catfile);
use Proc::Background;
use Time::HiRes ();

use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::OSDetect;
use Slim::Utils::PluginManager;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(cstring);
use Slim::Utils::Versions;

use Plugins::BlissMixerLab::Settings;
use Plugins::BlissMixerLab::Survey;
use Plugins::BlissMixerLab::LastFmTrackSimilarity;
use Plugins::BlissMixerLab::ListenBrainzSelection;
use Plugins::BlissMixerLab::LocalLibrarySignals;
use Plugins::BlissMixerLab::GuidanceProviderAdapter;
use Plugins::BlissMixerLab::GenericGuidanceRunner;
use Plugins::BlissMixerLab::GuidanceOneShot;
use Plugins::BlissMixerLab::GenericSimilarityPresentation;
use Plugins::BlissMixerLab::RepeatIdentitySnapshot;
use Plugins::BlissMixerLab::CandidateLibrarySnapshot;
use Plugins::BlissMixerLab::LibraryPolicy;
use Plugins::BlissMixerLab::LibraryTransition;
use Plugins::BlissMixerLab::QueueTransferGuard;
use Plugins::BlissMixerLab::MaterialLoader;

use lib dirname(__FILE__);
use Plugins::BlissGuidance::Discovery;
use Plugins::BlissGuidance::Policy;
use Plugins::BlissGuidance::Presentation;
use Plugins::BlissGuidance::ResourceLease;
use Plugins::BlissGuidance::LeaseJournal;
use Plugins::BlissMixerLab::GuidanceLeaseRecovery;

use constant DEF_NUM_DSTM_TRACKS => 5;
use constant NUM_FOREST_SEED_TRACKS => 10;
use constant NUM_SEED_TRACKS => 5;
use constant MAX_PREVIOUS_TRACKS => 200;
use constant DEF_MAX_PREVIOUS_TRACKS => 100;
use constant NUM_MIX_TRACKS_FEW => 20;
use constant NUM_MIX_TRACKS => 50;
use constant NUM_LIST_TRACKS => 50;
use constant MIN_FOREST_SEEDS => 4;
use constant DB_NAME  => "bliss.db";
use constant STOP_MIXER => 60 * 60;
use constant MAX_MIXER_START_CHECKS => 10;
use constant FIRST_MIXER_PORT => 12001;
use constant LAST_MIXER_PORT => 12100;
use constant MIN_BLISSMIXER_VERSION => '0.10.0';
use constant LASTFM_EVIDENCE_TIMEOUT => 8;

my $log = Slim::Utils::Log->addLogCategory({
    'category'     => 'plugin.blissmixerlab',
    'defaultLevel' => 'WARN',
    'logGroups'    => 'SCANNER',
});

my $prefs = preferences('plugin.blissmixer');
my $labprefs = preferences('plugin.blissmixerlab');
my $dbPath = "";
my $dbSignature = "";
my $databaseRefreshDeferred = 0;
my $initialized = 0;
my $dstm_generation = 0;
my $dstm_request_sequence = 0;
my %dstm_active_requests;
my $resourceLeases = Plugins::BlissGuidance::ResourceLease->new;
my $resourceLeaseSerial = 0;
my $queue_transfer_guard = Plugins::BlissMixerLab::QueueTransferGuard->new;
my $library_transitions = Plugins::BlissMixerLab::LibraryTransition->new;
my $library_change_registered = 0;
my %queue_transfer_waiting;
# Current bliss-mixer process
my $mixer;
# Port number mixer is running on
my $mixerPort = 0;
# Path to bliss-mixer that will be used on current system
my $mixerBinary;
# store time when bliss-mixer was started. This is then checked in _startMixer
# to ensure it is not attempted to be started again
my $lastMixerStart = 0;

my $lastWeights = "";
my $mixerGuidanceEnvironmentSignature = '';

sub _upstreamCompatible {
    my $manifest = Slim::Utils::PluginManager->dataForPlugin('Plugins::BlissMixer::Plugin');
    return 0 unless $manifest;
    return 0 unless Slim::Utils::Versions->compareVersions(
        $manifest->{version} || '0', MIN_BLISSMIXER_VERSION
    ) >= 0;
    return 0 unless eval { require Plugins::BlissMixer::CandidateSelection; 1 };
    return Plugins::BlissMixer::Plugin->can('_fetchSimilarArtistsForSeeds')
        && Plugins::BlissMixer::Plugin->can('_lastfmNormalizeArtist') ? 1 : 0;
}

sub shutdownPlugin {
    $dstm_generation++;
    $queue_transfer_guard = Plugins::BlissMixerLab::QueueTransferGuard->new;
    %queue_transfer_waiting = ();
    $library_transitions = Plugins::BlissMixerLab::LibraryTransition->new;
    eval { Plugins::BlissMixerLab::CandidateLibrarySnapshot::shutdown_shared_refresh() };
    _stopMixer();
    Plugins::BlissMixerLab::Survey::shutdown();
    if (Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin')) {
        Slim::Plugin::DontStopTheMusic::Plugin->unregisterHandler('BLISSMIXERLAB_DSTM');
    }
    $initialized = 0;
}

sub _recordLibraryTransition {
    my ($client, $old, $new) = @_;
    return unless $client && defined $old && defined $new;
    $library_transitions->changed($client->id, $old, $new);
    main::DEBUGLOG && $log->debug(sprintf(
        'DSTM library transition: player=%s old=%s new=%s pending=%d generation=%d',
        $client->id, length($old) ? $old : 'all', length($new) ? $new : 'all',
        $library_transitions->pending($client->id, $new),
        $library_transitions->generation($client->id)));
}

sub _effectiveLibraryPreference {
    my ($value, $global) = @_;
    $value = $global unless defined($value) && length($value) && $value ne '0';
    return '' unless defined($value) && length($value) && $value ne '-1';
    require Slim::Music::VirtualLibraries;
    return Slim::Music::VirtualLibraries->getRealId($value);
}

sub _libraryPreferenceChanged {
    my ($name, $new, $client, $old) = @_;
    return unless $initialized;
    my $serverprefs = preferences('server');
    if ($client) {
        return if _queueTransferHeld($client);
        my $global = $serverprefs->get('libraryId');
        _recordLibraryTransition($client, _effectiveLibraryPreference($old, $global),
            _effectiveLibraryPreference($new, $global));
    } else {
        for my $player (Slim::Player::Client::clients()) {
            next if _queueTransferHeld($player);
            my $own = $serverprefs->client($player)->get('libraryId');
            next if defined($own) && length($own) && $own ne '0';
            _recordLibraryTransition($player, _effectiveLibraryPreference($old, undef),
                _effectiveLibraryPreference($new, undef));
        }
    }
}

sub _observeLibraryAfterTransfer {
    my ($client) = @_;
    return if _queueTransferHeld($client);
    my $library = eval { Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id($client) };
    $library_transitions->observe($client->id, $library) if defined $library;
}

sub _dstmQueueSnapshot {
    my ($client) = @_;
    my $playlist = Slim::Player::Playlist::playList($client);
    die 'Player queue is unavailable' unless ref($playlist) eq 'ARRAY';
    return [map { blessed($_) ? $_->url : $_ } @$playlist];
}

sub _sameDstmQueue {
    my ($left, $right) = @_;
    return 0 unless ref($left) eq 'ARRAY' && ref($right) eq 'ARRAY' && @$left == @$right;
    for my $index (0 .. $#$left) {
        return 0 if !defined($left->[$index]) || !defined($right->[$index])
            || $left->[$index] ne $right->[$index];
    }
    return 1;
}

# LastMix's library-view handler returns local URLs. Recheck them against the
# captured scope because its asynchronous lookup may outlive a library change.
sub _validateLastMixCandidates {
    my ($tracks, $library) = @_;
    return [] unless ref($tracks) eq 'ARRAY' && defined $library;
    my $sql = 'SELECT 1 FROM tracks WHERE url = ? AND audio = 1 AND COALESCE(remote, 0) = 0';
    $sql .= ' AND EXISTS (SELECT 1 FROM library_track WHERE library = ? AND track = tracks.id)'
        if length $library;
    my $sth = Slim::Schema->dbh->prepare($sql) or die 'Cannot prepare fallback membership check';
    my @valid;
    for my $url (@$tracks) {
        next unless defined($url) && !ref($url) && $url =~ m{^file:}i;
        $sth->execute($url, (length($library) ? ($library) : ()))
            or die 'Cannot check fallback track membership';
        my ($found) = $sth->fetchrow_array;
        $sth->finish;
        push @valid, $url if $found;
    }
    return \@valid;
}

sub _queueTransferHeld {
    my ($client) = @_;
    my @players = ($client);
    push @players, eval { $client->syncedWith() } if $client->can('syncedWith');
    for my $player (@players) {
        next unless $player && $player->can('id');
        return 1 if $queue_transfer_guard->active($player->id, Time::HiRes::time());
    }
    return 0;
}

sub _queueTransferLogLine {
    my ($phase, $mode, $from_id, $from_library, $to_id, $to_library) = @_;
    return sprintf('Queue library transfer: phase=%s mode=%s from=%s library=%s to=%s library=%s',
        $phase, $mode, $from_id, length($from_library) ? $from_library : 'all',
        $to_id, length($to_library) ? $to_library : 'all');
}

sub _retryAfterQueueTransfer {
    my ($client, $generation) = @_;
    return if $generation != $dstm_generation;
    return if _queueTransferHeld($client);
    my $master = $client->can('master') ? (eval { $client->master } || $client) : $client;
    my $expected_handler = delete $queue_transfer_waiting{$master->id} || return;
    my $current_handler = Slim::Plugin::DontStopTheMusic::Plugin->getHandler($client);
    return unless $current_handler && $current_handler == $expected_handler;
    Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic($client);
}

sub _holdQueueTransfer {
    my ($client, $token) = @_;
    my $now = Time::HiRes::time();
    unless (_queueTransferHeld($client)) {
        my $library = eval { Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id($client) };
        $library_transitions->observe($client->id, $library) if defined $library;
    }
    $queue_transfer_guard->hold($client->id, $token, $now, 120);
    my $generation = $dstm_generation;
    Slim::Utils::Timers::setTimer($client, $now + 120, sub {
        my ($held_client) = @_;
        return if $generation != $dstm_generation;
        return unless $queue_transfer_guard->release($held_client->id, $token);
        _observeLibraryAfterTransfer($held_client);
        _retryAfterQueueTransfer($held_client, $generation);
    });
}

sub _releaseQueueTransfer {
    my ($client, $token) = @_;
    return unless $queue_transfer_guard->release($client->id, $token);
    _observeLibraryAfterTransfer($client);
    Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + 0.1, \&_retryAfterQueueTransfer, $dstm_generation);
}

sub _ensureMaterialLoader {
    my $sync = $labprefs->get('material_sync_config');
    $sync = {} unless ref($sync) eq 'HASH';
    return 1 unless $sync->{toPlayer} || $sync->{toBrowser} || $labprefs->get('material_transfer_libraries');
    my $dir = Slim::Utils::Prefs::dir() || Slim::Utils::OSDetect::dirsFor('prefs');
    return Plugins::BlissMixerLab::MaterialLoader::install(catfile($dir, 'material-skin', 'custom.js'));
}

sub initPlugin {
    my $class = shift;

    return 1 if $initialized;

    $labprefs->init({
        learned_blend    => 50,
        artist_repeat_mode => 'shared_artist',
        christmas_exception_libraries => [],
        library_transition_genre_retry => 1,
        material_sync_config => { toPlayer => 0, toBrowser => 0 },
        material_transfer_libraries => 0,
        last_played_influence => 0,
        last_played_horizon_days => 180,
        library_age_influence => 0,
        library_age_horizon_days => 365,
        guidance_provider_state => { schema_version => 1, providers => {} },
        guidance_observation_providers => {},
        triplets_backup_path => ''
    });
    unless ($library_change_registered) {
        preferences('server')->setChange(sub {
            eval { _libraryPreferenceChanged(@_) };
            $log->warn('Could not track player library transition: ' . $@) if $@;
        }, 'libraryId');
        $library_change_registered = 1;
    }

    eval { _ensureMaterialLoader() };
    $log->warn("Could not update Material synchronization loader: $@") if $@;

    if ( main::WEBUI ) {
        Plugins::BlissMixerLab::Settings->new;
    }

    #                                                            |requires Client
    #                                                            |  |is a Query
    #                                                            |  |  |has Tags
    #                                                            |  |  |  |Function to call
    #                                                            C  Q  T  F
    Slim::Control::Request::addDispatch(['blissmixerlab', '_cmd'], [0, 0, 1, \&_cliCommand]);

    Slim::Menu::TrackInfo->registerInfoProvider( blissmixerlabmix => (
        after    => 'blisssimilaritybyartist',
        func     => \&trackInfoHandler,
    ) );

    Slim::Menu::TrackInfo->registerInfoProvider( blissmixerlabsimilarity => (
        after    => 'blissmixerlabmix',
        func     => \&similarTracksHandler,
    ) );

    Slim::Menu::TrackInfo->registerInfoProvider( blissmixerlabsimilaritybyartist => (
        after    => 'blissmixerlabsimilarity',
        func     => \&similarTracksByArtistHandler,
    ) );

    Slim::Menu::AlbumInfo->registerInfoProvider( blissmixerlabmix => (
        below    => 'addalbum',
        func     => \&albumInfoHandler,
    ) );

    Slim::Menu::ArtistInfo->registerInfoProvider( blissmixerlabmix => (
        below    => 'addartist',
        func     => \&artistInfoHandler,
    ) );

    my $dbDir = Slim::Utils::Prefs::dir() || Slim::Utils::OSDetect::dirsFor('prefs');
    $dbPath = $dbDir . "/" . DB_NAME;

    eval { Plugins::BlissMixerLab::CandidateLibrarySnapshot::init_shared_refresh() };
    $log->warn("Could not initialize shared candidate refresh: $@") if $@;

    _initBinaries();

    if (!_upstreamCompatible()) {
        $log->warn('BlissMixerLab requires an enabled upstream BlissMixer ' . MIN_BLISSMIXER_VERSION . ' or newer');
    }

    $initialized = 1;
    my $generation = $dstm_generation;
    # Freeze the orphan cohort before accepting new requests. A later live job
    # must never be treated as an abandoned reader by a recovery timer.
    my $orphans = _guidanceRecoveryCandidates();
    if (@$orphans && Plugins::BlissGuidance::LeaseJournal->recovery_supported) {
        Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 10, sub {
            return unless $initialized && $generation == $dstm_generation;
            _recoverGuidanceLeases($generation, 10, $orphans);
        });
    }
    return $initialized;
}

sub _guidanceRecoveryCandidates {
    my $root = Slim::Utils::Prefs::preferences('server')->get('cachedir');
    return [] unless defined($root) && !ref($root);
    require Cwd;
    $root = Cwd::abs_path($root);
    return [] unless defined($root) && -d $root;
    opendir(my $dh, $root) or return [];
    my @dirs = map { File::Spec->catdir($root, $_) }
        grep { /\Abliss-guidance-[A-Za-z0-9_]+\z/ } readdir($dh);
    closedir $dh;
    return [grep { -d File::Spec->catdir($_, 'leases') && !-l $_ } @dirs];
}

sub _recoverGuidanceLeases {
    my ($generation, $delay, $dirs) = @_;
    return unless Plugins::BlissGuidance::LeaseJournal->recovery_supported;
    $dirs = _guidanceRecoveryCandidates() unless ref($dirs) eq 'ARRAY';
    return unless @$dirs;
    my $discovery = eval { Plugins::BlissGuidance::Discovery::discover() };
    my $providers = ref($discovery) eq 'HASH' && ref($discovery->{providers}) eq 'ARRAY'
        ? $discovery->{providers} : [];
    my $resolve = sub {
        my ($public, $native, $resources, $artifacts) = @_;
        my @matches = grep { $_->{available} && ($_->{provider_id} || '') eq $public
            && (($_->{descriptor}{native_spi} || {})->{provider_id} || '') eq $native } @$providers;
        return unless @matches == 1;
        return Plugins::BlissGuidance::Discovery::recover_lease($matches[0], $resources, $artifacts);
    };
    my @pending;
    for my $dir (@$dirs) {
        my $ok = eval { Plugins::BlissMixerLab::GuidanceLeaseRecovery::recover($dir, $resolve) };
        if ($ok) { $log->info('Recovered a completed native guidance lease') }
        elsif (-d $dir && !-l $dir) { push @pending, $dir }
    }
    if (@pending) {
        $delay = 10 unless defined($delay) && $delay >= 10;
        $delay = 3600 if $delay > 3600;
        my $next = $delay < 1800 ? $delay * 2 : 3600;
        Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + $delay, sub {
            return unless $initialized && $generation == $dstm_generation;
            _recoverGuidanceLeases($generation, $next, \@pending);
        });
    }
}

# Retry only a release for which this host already received reader-lifecycle
# proof. An ambiguous transport failure is never eligible for this path.
sub _scheduleGuidanceLeaseRetry {
    my ($id, $resources, $artifacts, $lifecycle, $cleanup, $generation, $delay) = @_;
    return unless defined($lifecycle) && $lifecycle =~ /\A(?:reaped|not_started)\z/;
    $delay ||= 10;
    Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + $delay, sub {
        return unless $generation == $dstm_generation;
        return unless $resourceLeases->matches($id, $resources, $artifacts);
        if ($resourceLeases->settle($id, $lifecycle)) {
            $cleanup->() if ref($cleanup) eq 'CODE';
            return;
        }
        _scheduleGuidanceLeaseRetry($id, $resources, $artifacts, $lifecycle, $cleanup,
            $generation, $delay < 1800 ? $delay * 2 : 3600);
    });
}

sub postinitPlugin {
    my $class = shift;

    # Register a distinct provider. Upstream's BLISSMIXER_DSTM remains untouched.
    if ( _upstreamCompatible()
        && Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin') ) {
        require Slim::Plugin::DontStopTheMusic::Plugin;
        my $handler;
        $handler = sub {
            my ($client, $cb) = @_;
            if (_queueTransferHeld($client)) {
                $queue_transfer_waiting{$client->id} = $handler;
                my $dstm_data = $client->_pluginData->{DontStopTheMusic};
                $dstm_data->{playlist} = 0;
                $dstm_data->{active} = 0;
                return;
            }
            my $key = refaddr($client);
            my $token = ++$dstm_request_sequence;
            $dstm_active_requests{$key} = $token;
            my $generation = $dstm_generation;
            my $queue = eval { _dstmQueueSnapshot($client) };
            my $library = eval { Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id($client) };
            $library_transitions->observe($client->id, $library) if defined $library;
            my $transition_generation = $library_transitions->generation($client->id);
            my ($safe_callback, $fallback_timer);
            my $fallback_started = 0;
            $safe_callback = sub {
                my ($callback_client, $tracks) = @_;
                return unless ($dstm_active_requests{$key} || 0) == $token;
                Slim::Utils::Timers::killTimers($callback_client, $fallback_timer) if $fallback_timer;
                $fallback_timer = undef;
                my $current_queue = eval { _dstmQueueSnapshot($callback_client) };
                my $current_library = eval { Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id($callback_client) };
                my $current_handler = Slim::Plugin::DontStopTheMusic::Plugin->getHandler($callback_client);
                my $transfer_held = _queueTransferHeld($callback_client);
                $queue_transfer_waiting{$callback_client->id} = $handler
                    if $transfer_held && $generation == $dstm_generation && $current_handler && $current_handler == $handler;
                if ($generation != $dstm_generation || !$current_handler || $current_handler != $handler
                    || $transfer_held
                    || $library_transitions->generation($callback_client->id) != $transition_generation
                    || (defined $library && (!defined $current_library || $current_library ne $library))
                    || !_sameDstmQueue($queue, $current_queue)) {
                    delete $dstm_active_requests{$key};
                    $log->warn('DSTM request became stale; leaving the player queue unchanged');
                    # pluginData() uses the caller's namespace; this guard belongs to DSTM.
                    my $dstm_data = $callback_client->_pluginData->{DontStopTheMusic};
                    $dstm_data->{playlist} = 0;
                    $dstm_data->{active} = 0;
                    if (!$transfer_held && $generation == $dstm_generation && $current_handler && $current_handler == $handler) {
                        Slim::Utils::Timers::setTimer($callback_client, Time::HiRes::time() + 1,
                            \&Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic);
                    }
                    return;
                }
                $tracks = [] unless ref($tracks) eq 'ARRAY';
                my $new_tracks = Slim::Plugin::DontStopTheMusic::Plugin->deDupePlaylist($callback_client, $tracks);
                if ($fallback_started && $new_tracks && @$new_tracks) {
                    my $valid = eval { _validateLastMixCandidates($new_tracks, $library) };
                    if ($@ || ref($valid) ne 'ARRAY') {
                        $log->warn('Could not validate LastMix fallback candidates; leaving the player queue unchanged');
                        $valid = [];
                    }
                    $new_tracks = $valid;
                }
                if (!$new_tracks || !@$new_tracks) {
                    if (!$fallback_started && defined($library) && ref($queue) eq 'ARRAY'
                        && Slim::Utils::PluginManager->isEnabled('Plugins::LastMix::Plugin')
                        && $INC{'Plugins/LastMix/DontStopTheMusic.pm'}
                        && Plugins::LastMix::DontStopTheMusic->can('currentLibraryViewOnlyPlease')) {
                        $fallback_started = 1;
                        $log->info('No new Bliss tracks available; trying LastMix in the current player library');
                        $log->info('LastMix fallback uses LastMix selection rules, not Bliss genre or repeat filters');
                        my $callback = $safe_callback;
                        $fallback_timer = sub {
                            $log->warn('LastMix fallback timed out; leaving the player queue unchanged');
                            $callback->($callback_client, []);
                        };
                        Slim::Utils::Timers::setTimer($callback_client, Time::HiRes::time() + 30, $fallback_timer);
                        my $started = eval {
                            Plugins::LastMix::DontStopTheMusic::currentLibraryViewOnlyPlease($callback_client, $callback);
                            1;
                        };
                        unless ($started) {
                            $log->warn('LastMix fallback could not start; leaving the player queue unchanged');
                            $callback->($callback_client, []);
                        }
                        return;
                    }
                    delete $dstm_active_requests{$key};
                    $log->warn($fallback_started
                        ? 'LastMix fallback returned no usable tracks'
                        : 'LastMix fallback unavailable or player library could not be verified');
                    $log->warn('No new Bliss tracks available; leaving the player queue unchanged');
                    # pluginData() chooses its namespace from the caller. The
                    # in-flight guard belongs to DSTM, not BlissMixerLab.
                    my $dstm_data = $callback_client->_pluginData->{DontStopTheMusic};
                    $dstm_data->{playlist} = 0;
                    $dstm_data->{active} = 0;
                    return;
                }
                delete $dstm_active_requests{$key};
                $cb->($callback_client, $new_tracks);
                $library_transitions->success($callback_client->id, $library, $transition_generation)
                    if defined $library;
            };
            my $finish_callback = $safe_callback;
            weaken($safe_callback);
            my $filter_genres = $prefs->get('filter_genres') || 0;
            my $first_callback = sub {
                my ($callback_client, $tracks, $reason) = @_;
                my $current_library = eval { Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id($callback_client) };
                my $current_queue = eval { _dstmQueueSnapshot($callback_client) };
                main::DEBUGLOG && $log->debug(sprintf(
                    'DSTM genre retry check: player=%s reason=%s library=%s current=%s pending=%d enabled=%d genre_filter=%d generation=%d current_generation=%d queue_unchanged=%d',
                    $callback_client->id, $reason || 'none', defined($library) ? $library : 'unknown',
                    defined($current_library) ? $current_library : 'unknown',
                    $library_transitions->pending($callback_client->id, $library),
                    $labprefs->get('library_transition_genre_retry') ? 1 : 0, $filter_genres ? 1 : 0,
                    $transition_generation, $library_transitions->generation($callback_client->id),
                    _sameDstmQueue($queue, $current_queue) ? 1 : 0));
                if ($reason && $reason eq 'no_candidates' && defined($library)
                    && ($dstm_active_requests{$key} || 0) == $token
                    && $generation == $dstm_generation
                    && !_queueTransferHeld($callback_client)
                    && Slim::Plugin::DontStopTheMusic::Plugin->getHandler($callback_client)
                    && Slim::Plugin::DontStopTheMusic::Plugin->getHandler($callback_client) == $handler
                    && defined($current_library) && $current_library eq $library
                    && _sameDstmQueue($queue, $current_queue)
                    && $library_transitions->generation($callback_client->id) == $transition_generation
                    && $library_transitions->should_retry($callback_client->id, $library,
                        $labprefs->get('library_transition_genre_retry'), $filter_genres, 0)) {
                    $log->info('DSTM library changed; retrying empty mix without seed-derived genre filtering');
                    _dstmMix($callback_client, $finish_callback, 0, 0, 1);
                    return;
                }
                $finish_callback->($callback_client, $tracks);
            };
            _dstmMix($client, $first_callback, $filter_genres, 0, 1);
        };
        Slim::Plugin::DontStopTheMusic::Plugin->registerHandler('BLISSMIXERLAB_DSTM', $handler);
        weaken($handler);
        #Slim::Plugin::DontStopTheMusic::Plugin->registerHandler('BLISSMIXERLAB_DSTM_IGNORE_GENRES', sub {
        #    my ($client, $cb) = @_;
        #    _dstmMix($client, $cb, 0, 0);
        #});
    }
}

sub _initBinaries {
    my $dir = dirname(__FILE__);
    if (main::ISWINDOWS) {
        Slim::Utils::Misc::addFindBinPaths(catdir($dir, 'Bin', 'windows'));
    } elsif (main::ISMAC) {
        Slim::Utils::Misc::addFindBinPaths(catdir($dir, 'Bin', 'mac'));
    } else {
        my @linuxDirectories = _linuxBinaryDirectories();
        if (!@linuxDirectories) {
            my $architecture = $Config::Config{archname} || 'unknown';
            $log->warn("No BlissMixerLab binary is available for Linux architecture $architecture");
        }
        for my $linuxDirectory (@linuxDirectories) {
            my $p = catdir($dir, 'Bin', $linuxDirectory);
            Slim::Utils::Misc::addFindBinPaths($p);
        }
    }
    $mixerBinary = Slim::Utils::Misc::findbin('bliss-mixer-lab');
    main::INFOLOG && $log->info("Mixer: ${mixerBinary}");

    my $prefsDir = Slim::Utils::Prefs::dir();
    my $matrixPath = catfile($prefsDir, 'learned_matrix.json');
    my $tripletsPath = catfile($prefsDir, 'training_triplets.json');
    _migrateLearningFile(
        catfile($prefsDir, 'blissmixer-lab-matrix.json'), $matrixPath,
    );
    _migrateLearningFile(
        catfile($prefsDir, 'blissmixer-lab-triplets.json'), $tripletsPath,
    );
    Plugins::BlissMixerLab::Survey::init($dbPath, $matrixPath, $tripletsPath);
}

sub _linuxBinaryDirectories {
    my ($architecture) = @_;
    $architecture = lc($architecture // $Config::Config{archname} // '');

    return ('aarch64-linux') if $architecture =~ /\b(aarch64|arm64)\b/;
    return ('x86_64-linux') if $architecture =~ /\b(x86_64|amd64)\b/;
    return ('armhf-linux') if $architecture =~ /\barmv[5-8][[:alnum:]_]*/
        || $architecture =~ /\barmhf\b/
        || $architecture =~ /gnueabihf/;
    return;
}

sub _migrateLearningFile {
    my ($legacyPath, $canonicalPath) = @_;
    if (-e $canonicalPath) {
        if (-e $legacyPath) {
            $log->warn("Both canonical and legacy BlissMixerLab learning files exist; using $canonicalPath and leaving $legacyPath untouched");
            return 'conflict';
        }
        return 'canonical';
    }
    return 'absent' unless -e $legacyPath;
    if (rename $legacyPath, $canonicalPath) {
        main::INFOLOG && $log->info("Migrated BlissMixerLab learning file from $legacyPath to $canonicalPath");
        return 'migrated';
    }
    $log->warn("Could not migrate BlissMixerLab learning file from $legacyPath to $canonicalPath: $!");
    return 'failed';
}

sub _resetMixerTimeout {
    Slim::Utils::Timers::killTimers(undef, \&_stopMixer);
    Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + STOP_MIXER, \&_stopMixer);
}

sub _stopMixer {
    Slim::Utils::Timers::killTimers(undef, \&_stopMixer);
    if ($mixer && $mixer->alive) {
        $mixer->die;
    } else {
        main::DEBUGLOG && $log->debug("$mixerBinary not running");
    }
    $lastMixerStart = 0;
    $mixerPort = 0;
    $databaseRefreshDeferred = 0;
}

sub _guidanceProcessEnvironment {
    my $context = _legacyLastFmForGeneric(_lastfmGuidanceContext(), _genericGuidanceContexts());
    return {} unless $context->{enabled} && $context->{source} eq 'api_key'
        && ($context->{track_guidance} || $context->{artist_level});
    my $environment = eval {
        Plugins::BlissGuidance::Discovery::process_environment(
            $context->{provider}, $context->{resolved}{effective}, {},
        );
    };
    if ($@ || ref($environment) ne 'HASH') {
        $log->warn('Last.fm direct guidance environment is unavailable');
        return {};
    }
    return $environment;
}

sub _guidanceEnvironmentSignature {
    my $environment = shift;
    $environment = {} unless ref($environment) eq 'HASH';
    return sha256_hex(join("\0", map {
        $_ . "\0" . sha256_hex(defined $environment->{$_} ? $environment->{$_} : '')
    } sort keys %$environment));
}

sub _refreshMixerGuidanceEnvironment {
    return unless $mixer && $mixer->alive;
    my $signature = _guidanceEnvironmentSignature(_guidanceProcessEnvironment());
    return if $signature eq $mixerGuidanceEnvironmentSignature;
    main::INFOLOG && $log->info(
        'Guidance provider configuration changed; restarting bliss-mixer-lab'
    );
    _stopMixer();
}

sub _portAvailable {
    my $port = shift;
    my $socket = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1',
        LocalPort => $port,
        Proto => 'tcp',
        Listen => 1,
        ReuseAddr => 0,
    );
    return 0 unless $socket;
    close $socket;
    return 1;
}

sub _availableMixerPort {
    my $upstreamPort = int($prefs->get('mixer_port') || 0);
    for my $port (FIRST_MIXER_PORT .. LAST_MIXER_PORT) {
        next if $port == $upstreamPort;
        return $port if _portAvailable($port);
    }
    $log->warn('Could not find an available loopback port for bliss-mixer-lab');
    return 0;
}

# The Lab binary deliberately uses an auto-selected loopback-only port. The
# experimental binary reports dynamic ports to the upstream "blissmixer"
# command, which a sidecar must never replace or intercept.
sub _checkIfMixerReady {
    my ($attempts, $port) = @_;
    my $url = "http://localhost:$port/api/ready";
    my $http = LWP::UserAgent->new;

    $http->timeout(1);

    main::DEBUGLOG && $log->debug("Call $url");

    Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            main::DEBUGLOG && $log->debug("Mixer is ready");
            $mixerPort = int($port);
        },
        sub {
            if ($attempts < MAX_MIXER_START_CHECKS) {
                Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 1, sub {
                    _checkIfMixerReady($attempts + 1, $port);
                });
            } else {
                main::DEBUGLOG && $log->debug("Could not determine if mixer is ready, assume it is?");
                $mixerPort = int($port);
            }
        }
    )->get($url, 'Content-Type' => 'application/json;charset=utf-8');
}

sub _weightParam {
    my @weights = ();
    my $tempo = int($prefs->get('weight_tempo') || 4);
    my $timbre = int($prefs->get('weight_timbre') || 30);
    my $loudness = int($prefs->get('weight_loudness') || 9);
    my $chroma = int($prefs->get('weight_chroma') || 57);

    my $total = $tempo + $timbre + $loudness + $chroma;
    $tempo = (($tempo / $total) * 100.0) / 4.0;
    $timbre = (($timbre / $total) * 100.0) / 30.0;
    $loudness = (($loudness / $total) * 100.0) / 9.0;
    $chroma = (($chroma / $total) * 100.0) / 57.0;

    push @weights, $tempo;
    for (my $i = 0; $i < 7; $i++) {
        push @weights, $timbre;
    }
    for (my $i = 0; $i < 2; $i++) {
        push @weights, $loudness;
    }
    for (my $i = 0; $i < 13; $i++) {
        push @weights, $chroma;
    }

    my $str = join(",", @weights);
    return $str;
}

sub _databaseSignature {
    return '' unless -e $dbPath;
    my @stat = stat($dbPath);
    return join(':', $stat[7] || 0, $stat[9] || 0);
}

sub _originalAnalyserRunning {
    my $request = Slim::Control::Request::executeRequest(
        undef,
        ['blissmixer', 'analyser', 'act:status']
    );
    return 0 unless $request && $request->isStatusDone;
    return int($request->getResult('running') || 0);
}

sub _startMixer {

    my $guidanceEnvironment = _guidanceProcessEnvironment();
    my $guidanceEnvironmentSignature =
        _guidanceEnvironmentSignature($guidanceEnvironment);

    if ($mixer && $mixer->alive) {
        if ($guidanceEnvironmentSignature ne $mixerGuidanceEnvironmentSignature) {
            _stopMixer();
        }
        else {
            main::DEBUGLOG && $log->debug("$mixerBinary already running");
            return 1;
        }
    }
    if (!$mixerBinary) {
        $log->warn("No mixer binary");
        return 0;
    }

    # Check to see if we attempted to start bliss-mixer less that 'MAX_MIXER_START_CHECKS+1'
    # seconds ago. If so, then we are awaiting its start response so no need to try to start
    my $now = Time::HiRes::time();
    if ($lastMixerStart!=0 && ($now-$lastMixerStart)<(MAX_MIXER_START_CHECKS+1)) {
        return 1;
    }

    $lastMixerStart = 0;
    if (!-e $dbPath) {
        $log->warn("No database ($dbPath)");
        return 0;
    }
    $mixerPort = 0;
    my $cfgPort = _availableMixerPort();
    return 0 unless $cfgPort;
    my @params = ("--port", $cfgPort);
    push @params, "--db";
    push @params, $dbPath;
    push @params, "--address";
    push @params, "127.0.0.1";
    if ($prefs->get('mixerdebug')) {
        push @params, "--logging";
        push @params, "debug";
    }
    push @params, "--weights";
    $lastWeights = _weightParam();
    push @params, $lastWeights;
    # Auto-detect learned metric matrix
    my $matrixFile = Plugins::BlissMixerLab::Survey::matrixPath();
    if ($matrixFile && -e $matrixFile) {
        push @params, "--matrix";
        push @params, $matrixFile;
        main::INFOLOG && $log->info("Using learned matrix: $matrixFile");
    }
    main::DEBUGLOG && $log->debug("Start mixer: $mixerBinary @params");
    eval {
        local %ENV = (%ENV, %$guidanceEnvironment);
        $mixer = Proc::Background->new(
            { 'die_upon_destroy' => 1 }, $mixerBinary, @params,
        );
    };
    if ($@) {
        $log->warn($@);
    } else {
        $mixerGuidanceEnvironmentSignature = $guidanceEnvironmentSignature;
        $dbSignature = _databaseSignature();
        Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 1, sub {
            if ($mixer && $mixer->alive) {
                main::DEBUGLOG && $log->debug("$mixerBinary running");
                _checkIfMixerReady(0, $cfgPort);
            } else {
                main::DEBUGLOG && $log->debug("$mixerBinary NOT running");
            }
        });
    }

    # Store start time
    $lastMixerStart = $now;
    return 1;
}

sub _cliCommand {
    my $request = shift;

    if ($request->isNotCommand([['blissmixerlab']])) {
        $request->setStatusBadDispatch();
        return;
    }

    my $cmd = $request->getParam('_cmd');
    if ($request->paramUndefinedOrNotOneOf($cmd, ['port', 'stop', 'survey', 'mix', 'list', 'transfer-hold', 'transfer-release'])) {
        $request->setStatusBadParams();
        return;
    }

    if ($cmd eq 'transfer-hold' || $cmd eq 'transfer-release') {
        my ($from_id, $to_id, $token) = map { $request->getParam($_) } qw(from to token);
        if (($cmd eq 'transfer-hold' && !$labprefs->get('material_transfer_libraries'))
            || !defined($from_id) || !defined($to_id) || $from_id eq $to_id
            || !defined($token) || $token !~ /\A[a-zA-Z0-9_-]{8,80}\z/) {
            $request->setStatusBadParams();
            return;
        }
        my $from = Slim::Player::Client::getClient($from_id);
        my $to = Slim::Player::Client::getClient($to_id);
        if (!$from || !$to) {
            $request->setStatusBadParams();
            return;
        }
        if (main::DEBUGLOG && $log->is_debug) {
            my $mode = $request->getParam('mode') || 'unknown';
            $mode = 'unknown' unless $mode =~ /\A(?:copy|move|swap)\z/;
            my $from_library = eval { Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id($from) };
            my $to_library = eval { Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id($to) };
            $log->debug(_queueTransferLogLine($cmd eq 'transfer-hold' ? 'hold' : 'release', $mode,
                $from_id, defined($from_library) ? $from_library : '?', $to_id, defined($to_library) ? $to_library : '?'));
        }
        if ($cmd eq 'transfer-hold') {
            _holdQueueTransfer($_, $token) for ($from, $to);
        } else {
            _releaseQueueTransfer($_, $token) for ($from, $to);
        }
        $request->setStatusDone();
        return;
    }

    if ($cmd eq 'port') {
        my $number = $request->getParam('number');
        if (!$number) {
            $request->setStatusBadParams();
            return;
        }
        $mixerPort = int($number);
        $request->setStatusDone();
        return;
    }

    if ($cmd eq 'stop') {
        _stopMixer();
        $request->setStatusDone();
        return;
    }

    if ($cmd eq 'survey') {
        Plugins::BlissMixerLab::Survey::cliCommand($request);
        return;
    }

    my $count = $request->getParam('count') || -1;
    my @seedsToUse = ();
    if ($request->getParam('track_id')) {
        my ($trackObj) = Slim::Schema->find('Track', $request->getParam('track_id'));
        if ($trackObj) {
            main::DEBUGLOG && $log->debug("BlissMix Lab track seed " . $trackObj->path);
            push @seedsToUse, $trackObj;
        }
    } else {
        my $sql;
        my $col = 'track';
        my $param;
        my $dbh = Slim::Schema->dbh;
        my $useForest = $prefs->get('use_forest') || 0;
        my $useAdaptiveWeights = $prefs->get('use_adaptive_weights') || 0;
        my $numSeedTracks = $useAdaptiveWeights
            ? ($prefs->get('num_seed_tracks') || 3)
            : ($useForest ? NUM_FOREST_SEED_TRACKS : NUM_SEED_TRACKS);
        if ($request->getParam('artist_id')) {
            $sql = $dbh->prepare_cached( qq{SELECT track FROM contributor_track WHERE contributor = ?} );
            $param = $request->getParam('artist_id');
        } elsif ($request->getParam('album_id')) {
            $sql = $dbh->prepare_cached( qq{SELECT id FROM tracks WHERE album = ?} );
            $col = 'id';
            $param = $request->getParam('album_id');
        } elsif ($request->getParam('genre_id')) {
            $sql = $dbh->prepare_cached( qq{SELECT track FROM genre_track WHERE genre = ?} );
            $param = $request->getParam('genre_id');
        } else {
            $request->setStatusBadDispatch();
            return;
        }

        $sql->execute($param);
        if (my $result = $sql->fetchall_arrayref({})) {
            foreach my $res (@$result) {
                my ($trackObj) = Slim::Schema->find('Track', $res->{$col});
                push @seedsToUse, $trackObj if $trackObj;
            }
        }
        if (scalar @seedsToUse > $numSeedTracks) {
            Slim::Player::Playlist::fischer_yates_shuffle(\@seedsToUse);
            @seedsToUse = splice(@seedsToUse, 0, $numSeedTracks);
        }
    }

    main::DEBUGLOG && $log->debug("Number of tracks for BlissMix Lab: " . scalar(@seedsToUse));
    if (@seedsToUse) {
        if ($cmd eq 'mix') {
            my $numTracks = @seedsToUse > 2 ? NUM_MIX_TRACKS : NUM_MIX_TRACKS_FEW;
            $numTracks = $count if $count > 0 && $count < $numTracks;
            _logInteractiveRequest($request, $cmd, $numTracks, \@seedsToUse);
            my $jsonData = _getMixData(
                \@seedsToUse, undef, $numTracks, 1,
                $prefs->get('filter_genres') || 0,
            );
            Slim::Player::Playlist::fischer_yates_shuffle(\@seedsToUse);
            if (0 == _callApi(
                $request, $jsonData, $numTracks, $seedsToUse[0], 'mix', 0,
            )) {
                $request->setStatusProcessing();
            }
        } else {
            my $numTracks = NUM_LIST_TRACKS;
            $numTracks = $count if $count > 0 && $count < $numTracks;
            _logInteractiveRequest($request, $cmd, $numTracks, \@seedsToUse);
            my $jsonData = _getListData(
                $seedsToUse[0], $numTracks,
                $prefs->get('filter_genres') || 0,
                $request->getParam('byArtist') || 0,
            );
            if (0 == _callApi(
                $request, $jsonData, $numTracks, undef, 'list', 0,
            )) {
                $request->setStatusProcessing();
            }
        }
        return;
    }

    my $action = _interactiveActionName($request, $cmd);
    $log->warn("$action request has no usable seed tracks");
    $request->setStatusBadDispatch();
}

sub _interactiveActionName {
    my ($request, $api) = @_;
    if ($api eq 'list') {
        return ($request->getParam('byArtist') || 0)
            ? 'Similar tracks by artist (Lab)'
            : 'Similar tracks (Lab)';
    }
    return 'Create bliss mix (Lab)';
}

sub _interactiveStrategy {
    my ($request, $cmd, $seeds) = @_;
    my $seedCount = scalar @$seeds;
    my $sameArtist = ($request->getParam('byArtist') || 0)
        ? 'same artist only' : 'all artists';
    my $useAdaptive = $prefs->get('use_adaptive_weights') || 0;
    my $useForest = $prefs->get('use_forest') || 0;
    my $matrixFile = Plugins::BlissMixerLab::Survey::matrixPath();
    my $hasMatrix = $matrixFile && -e $matrixFile;

    if ($cmd eq 'list') {
        return ($hasMatrix
            ? "learned matrix ($sameArtist; single-seed adaptive selection)"
            : "static weights ($sameArtist; no learned matrix available)",
            $hasMatrix ? 0 : 1) if $useAdaptive;
        return ("static weights ($sameArtist; isolation forest requires multiple seeds)", 1)
            if $useForest;
        return ("static weights ($sameArtist)", 1);
    }

    if ($useAdaptive) {
        if ($seedCount == 1) {
            return ($hasMatrix
                ? 'learned matrix (single-seed adaptive selection)'
                : 'static weights (single adaptive seed and no learned matrix)',
                $hasMatrix ? 0 : 1);
        }
        my $blend = int($labprefs->get('learned_blend') // 50);
        my $description = !$hasMatrix || $blend == 0 ? 'pure variance-based adaptive weighting'
                        : $blend == 100              ? 'pure learned matrix'
                        :                              "adaptive weighting (${blend}% learned matrix)";
        return ($description, 0);
    }

    if ($useForest) {
        return $seedCount >= MIN_FOREST_SEEDS
            ? ('extended isolation forest', 0)
            : ('static weights (isolation forest requires at least four seeds)', 1);
    }
    return ('static weights', 1);
}

sub _logInteractiveRequest {
    my ($request, $cmd, $numTracks, $seeds) = @_;
    my $action = _interactiveActionName($request, $cmd);
    my ($strategy, $usesStaticWeights) = _interactiveStrategy(
        $request, $cmd, $seeds,
    );

    if (main::INFOLOG) {
        $log->info("User action: $action (requesting up to $numTracks tracks)");
        $log->info("Effective strategy: $strategy");
        if ($usesStaticWeights) {
            $log->info(sprintf(
                'Configured weights: Tempo=%d  Timbre=%d  Loudness=%d  Chroma=%d',
                int($prefs->get('weight_tempo') || 4),
                int($prefs->get('weight_timbre') || 30),
                int($prefs->get('weight_loudness') || 9),
                int($prefs->get('weight_chroma') || 57),
            ));
        }

        my $minDuration = int($prefs->get('min_duration') || 0);
        my $maxDuration = int($prefs->get('max_duration') || 0);
        my $maxBpmDiff = int($prefs->get('max_bpm_diff') || 0);
        my $duration = $minDuration && $maxDuration ? "$minDuration-$maxDuration seconds"
                     : $minDuration                 ? "at least $minDuration seconds"
                     : $maxDuration                 ? "at most $maxDuration seconds"
                     :                                'off';
        $log->info(sprintf(
            'Filters: genre=%s, Christmas=%s, duration=%s, max BPM difference=%s',
            ($prefs->get('filter_genres') || 0) ? 'on' : 'off',
            (defined $prefs->get('filter_xmas')
                ? $prefs->get('filter_xmas') : 1) ? 'on' : 'off',
            $duration,
            $maxBpmDiff ? $maxBpmDiff : 'off',
        ));
        if ($cmd eq 'mix') {
            $log->info(sprintf(
                'Repeat limits: artist=%d, album=%d',
                int($prefs->get('no_repeat_artist') || 0),
                int($prefs->get('no_repeat_album') || 0),
            ));
        }
        unless ($log->is_debug) {
            $log->info('Seed: ' . ($_->artistName // '') . ' - ' . ($_->title // ''))
                for @$seeds;
        }
    }

    if (main::DEBUGLOG) {
        $log->debug(sprintf(
            '%s request parameters: command=%s, seeds=%d, maximum results=%d',
            $action, $cmd, scalar(@$seeds), $numTracks,
        ));
        $log->debug(sprintf(
            '  Seed id=%s | path=%s', $_->id, $_->path,
        )) for @$seeds;
    }
}

sub _getMixableProperties {
    my ($client, $count, $strict) = @_;

    return unless $client;

    $client = $client->master;

    my ($trackId, $artist, $title, $duration);
    my $tracks = [];
    my $durationFilteredTracks = [];
    my $pos = 0;
    my $minDuration = int($prefs->get('min_duration') || 0);
    my $maxDuration = int($prefs->get('max_duration') || 0);
    my $minCount = $count && $count>4 ? $count-2 : $count;
    my $collectLimit = $strict ? $count : ($count * 2);

    # Get last tracks from queue (strict: exactly count, otherwise count*2)
    foreach (reverse @{ Slim::Player::Playlist::playList($client) } ) {
        ($artist, $title, $duration, $trackId) = Slim::Plugin::DontStopTheMusic::Plugin->getMixablePropertiesFromTrack($client, $_);

        # We reverse the queue (to get last N tracks) so need to check if 1st item in this list is radio
        if ($pos==0 && !$duration) {
            main::INFOLOG && $log->info("Found radio station last in the queue - don't start a mix.");
        }
        $pos++;

        next unless defined $artist && defined $title;

        if ((0!=$minDuration && $duration<$minDuration) || (0!=$maxDuration && $duration>$maxDuration)) {
            push @$durationFilteredTracks, $trackId;
            next;
        }

        push @$tracks, $trackId;
        if ($count && scalar @$tracks >= $collectLimit) {
            last;
        }
    }

    # Too few tracks? Add some that were filtered due to duration
    if ($minCount && scalar @$tracks < $minCount && scalar @$durationFilteredTracks) {
        foreach my $trackId (@$durationFilteredTracks) {
            push @$tracks, $trackId;
            if (scalar @$tracks >= $minCount) {
                last;
            }
        }
    }

    if (scalar @$tracks) {
        main::INFOLOG && $log->info($strict
            ? "Using last " . scalar(@$tracks) . " tracks from current playlist"
            : "Auto-mixing from random tracks in current playlist");

        if ($count && scalar @$tracks > $count) {
            Slim::Player::Playlist::fischer_yates_shuffle($tracks);
            splice(@$tracks, $count);
        }

        return $tracks;
    } elsif (main::INFOLOG && $log->is_info) {
        main::INFOLOG && $log->info("No mixable items found in current playlist!");
    }

    return;
}

sub _mixerNotAvailable {
    my ($client, $cb) = @_;
    my $numSpot = 0;
    my $seedTracks = _getMixableProperties($client, NUM_SEED_TRACKS); # Slim::Plugin::DontStopTheMusic::Plugin->getMixableProperties($client,
    if ($seedTracks && ref $seedTracks && scalar @$seedTracks) {
        foreach my $seedTrack (@$seedTracks) {
            my ($trackObj) = Slim::Schema->find('Track', $seedTrack);
            if ($trackObj) {
                if ( $trackObj->path =~ m/^spotify:/ ) {
                    $numSpot++;
                }
            }
        }
    }
    _mixFailed($client, $cb, $numSpot);
}

sub _startsWith {
    my $str = shift;
    my $needle = shift;
    return rindex($str, $needle, 0)!=-1 ? 1 : 0;
}

# Convert a track object into a path relative to music folder
sub _trackToPath {
    my $mediaDirs = shift;
    my $track = shift;

    # Is this a CUE track? If so encode <file>#<start>-<stop> as <file>.CUE_TRACK.<num>
    my @parts = split(/#/, $track->url);
    my $suffix = "";
    if (2==scalar(@parts)) {
        $suffix = ".CUE_TRACK." . $track->tracknum;
    }

    # Get track's path relative to mediaDir
    my $path = $track->path;
    if (main::ISWINDOWS) {
       $path =~ s#\\#/#g;
    }

    foreach my $mediaDir (@$mediaDirs) {
        my $mdLen = length($mediaDir);
        if ($mdLen<1) {
            next;
        }
        if (main::ISWINDOWS) {
            $mediaDir =~ s#\\#/#g;
        }
        if (_startsWith($path, $mediaDir)) {
            $path = substr($path, $mdLen);
            $path = Slim::Utils::Unicode::utf8decode_locale($path);
            last;
        }
    }

    # Remove any leading slash
    if (_startsWith($path, "/")) {
        $path = substr($path, 1);
    }

    return $path . $suffix;
}

# Convert a path relative to music folder to a track object
sub _pathToTrack {
    my $mediaDirs = shift;
    my $path = shift;
    my $allowed = shift;
    my $sep = "/";

    if (main::ISWINDOWS) {
        $path =~ s#/#\\#g;
        $sep = "\\";
    }

    # Decode <file>.CUE_TRACK.<num> to <file>#<start>-<stop>
    my $cueTrackNum = 0;
    my @parts = split(/\.CUE_TRACK\./, $path);
    if (2==scalar(@parts)) {
        $cueTrackNum = int($parts[1]);
        $path = @parts[0];
    }

    foreach my $mediaDir (@$mediaDirs) {
        my $mdLen = length($mediaDir);
        if ($mdLen<1) {
            next;
        }

        if (main::ISWINDOWS) {
           $mediaDir =~ s#/#\\#g;
        }
        my $md = substr($mediaDir, -1) eq $sep ? $mediaDir : "${mediaDir}${sep}";
        my $absPath = "${md}${path}";

        # Bug 4281 - need to convert from UTF-8 on Windows.
        if (main::ISWINDOWS && !-e $absPath && -e Win32::GetANSIPathName($absPath)) {
            $absPath = Win32::GetANSIPathName($absPath);
        }

        if (-e $absPath || -e Slim::Utils::Unicode::utf8encode_locale($absPath)) {
            my $url = Slim::Utils::Misc::fileURLFromPath($absPath);

            if ($cueTrackNum>0) {
                # Get URL of specific track in CUE file
                my $dbh = Slim::Schema->dbh;
                my $sql = $dbh->prepare("SELECT url FROM tracks WHERE url LIKE '$url#%' AND tracknum = $cueTrackNum LIMIT 1");
                $sql->execute();
                if ( my $result = $sql->fetchall_arrayref({}) ) {
                    my $trackUrl = $result->[0]->{'url'} if ref $result && scalar @$result;
                    if ($trackUrl) {
                        # Got URL now get object
                        my $trackObj = Slim::Schema->objectForUrl($trackUrl);
                        if (blessed($trackObj) && (!$allowed || $allowed->($trackObj))) {
                            return $trackObj;
                        }
                    }
                }
            } else {
                my $trackObj = Slim::Schema->objectForUrl($url);
                if (blessed($trackObj) && (!$allowed || $allowed->($trackObj))) {
                    return $trackObj;
                }
            }
        }
    }
}

sub _refreshMixerDatabase {
    _refreshMixerGuidanceEnvironment();
    my $analysisRunning = _originalAnalyserRunning();
    my $currentDbSignature = _databaseSignature();
    my $refreshAction = _databaseRefreshAction(
        $analysisRunning,
        $mixer && $mixer->alive,
        $dbSignature,
        $currentDbSignature,
        $databaseRefreshDeferred,
    );
    if ($refreshAction eq 'defer') {
        unless ($databaseRefreshDeferred) {
            main::INFOLOG && $log->info(
                'Upstream BlissMixer analysis is updating bliss.db; '
                . 'continuing mixes and deferring the database refresh'
            );
        }
        $databaseRefreshDeferred = 1;
    } elsif ($refreshAction eq 'restart') {
        main::INFOLOG && $log->info($databaseRefreshDeferred
            ? 'Upstream BlissMixer analysis finished; refreshing bliss-mixer-lab once'
            : 'Upstream bliss.db changed; restarting bliss-mixer-lab');
        _stopMixer();
    }
}

sub _callApi {
    my ($request, $jsonData, $maxTracks, $seedToAdd, $api, $callCount,
        $requestStarted) = @_;
    $requestStarted ||= Time::HiRes::time();

    _refreshMixerDatabase();
    if (_weightParam() ne $lastWeights) {
        _stopMixer();
    }

    if (!$mixer || !$mixer->alive || $mixerPort < 1) {
        if ($mixerBinary && $callCount < MAX_MIXER_START_CHECKS) {
            $callCount++;
            if (_startMixer(0) == 1) {
                Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 1, sub {
                    _callApi(
                        $request, $jsonData, $maxTracks, $seedToAdd,
                        $api, $callCount, $requestStarted,
                    );
                });
                return 0;
            }
        }
        my $action = _interactiveActionName($request, $api);
        $log->warn("$action request failed: bliss-mixer-lab is not available");
        $request->setStatusDone();
        $lastMixerStart = 0;
        return 1;
    }

    _resetMixerTimeout();
    my $url = "http://localhost:$mixerPort/api/$api";
    main::DEBUGLOG && $log->debug("Call $url");
    $request->setStatusProcessing();
    Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $response = shift;
            my $responseReceived = Time::HiRes::time();
            main::DEBUGLOG && $log->debug(
                'Received Lab API response: '
                . ($response->headers->header('X-Bliss-Debug') || $response->content)
            );

            my @songs = split(/\n/, $response->content);
            my $tags = $request->getParam('tags') || 'al';
            my $menuMode = defined $request->getParam('menu');
            my $loopname = $menuMode ? 'item_loop' : 'titles_loop';
            my $chunkCount = 0;
            my $useContextMenu = $request->getParam('useContextMenu');
            my @usableTracks = ();
            my @ids = ();
            my $returnedCount = scalar @songs;
            my $unresolved = 0;
            my $mediaDirs = Slim::Utils::Misc::getMediaDirs('audio');

            if ($seedToAdd) {
                push @usableTracks, $seedToAdd;
                push @ids, $seedToAdd->id;
            }

            foreach my $track (@songs) {
                my $trackObj = _pathToTrack($mediaDirs, $track);
                if (blessed $trackObj
                    && (!$seedToAdd || $trackObj->id != $seedToAdd->id)) {
                    push @usableTracks, $trackObj;
                    push @ids, $trackObj->id;
                    last if @ids >= $maxTracks;
                } elsif (!blessed $trackObj) {
                    $unresolved++;
                    $log->error("Lab API returned a song that LMS could not resolve: $track");
                }
            }

            if (main::INFOLOG) {
                my $action = _interactiveActionName($request, $api);
                $log->info(sprintf(
                    '%s results: %d returned by bliss-mixer-lab, %d selected for LMS, %d unresolved',
                    $action, $returnedCount, scalar(@usableTracks), $unresolved,
                ));
                $log->info('Selected tracks (' . scalar(@usableTracks) . '):');
                $log->info('  ' . ($_->artistName // '') . ' - ' . ($_->title // ''))
                    for @usableTracks;
            }
            if (main::DEBUGLOG) {
                my $position = 0;
                for my $trackObj (@usableTracks) {
                    $position++;
                    $log->debug(sprintf(
                        '  Result %d | id=%s | path=%s',
                        $position, $trackObj->id, $trackObj->path,
                    ));
                }
            }

            if ($menuMode) {
                my $idList = join(',', @ids);
                my $base = {
                    actions => {
                        go => {
                            cmd => ['trackinfo', 'items'],
                            params => {
                                menu => 'nowhere',
                                useContextMenu => '1',
                            },
                            itemsParams => 'params',
                        },
                        play => {
                            cmd => ['playlistcontrol'],
                            params => { cmd => 'load', menu => 'nowhere' },
                            nextWindow => 'nowPlaying',
                            itemsParams => 'params',
                        },
                        add => {
                            cmd => ['playlistcontrol'],
                            params => { cmd => 'add', menu => 'nowhere' },
                            itemsParams => 'params',
                        },
                        'add-hold' => {
                            cmd => ['playlistcontrol'],
                            params => { cmd => 'insert', menu => 'nowhere' },
                            itemsParams => 'params',
                        },
                    },
                };
                if ($useContextMenu) {
                    $base->{actions}->{more} = $base->{actions}->{go};
                    $base->{actions}->{go} = $base->{actions}->{play};
                }
                $request->addResult('base', $base);
                $request->addResult('offset', 0);
                $request->addResult('window', {
                    windowStyle => 'icon_list',
                    text => $request->string('BLISSMIXERLAB_DSTM'),
                });

                $request->addResultLoop(
                    $loopname, $chunkCount, 'nextWindow', 'nowPlaying',
                );
                $request->addResultLoop(
                    $loopname, $chunkCount, 'text',
                    $request->string('BLISSMIXER_PLAYTHISMIX'),
                );
                $request->addResultLoop(
                    $loopname, $chunkCount, 'icon-id', '/html/images/playall.png',
                );
                my $actions = {
                    go => {
                        cmd => ['playlistcontrol', 'cmd:load', 'menu:nowhere', "track_id:$idList"],
                    },
                    play => {
                        cmd => ['playlistcontrol', 'cmd:load', 'menu:nowhere', "track_id:$idList"],
                    },
                    add => {
                        cmd => ['playlistcontrol', 'cmd:add', 'menu:nowhere', "track_id:$idList"],
                    },
                    'add-hold' => {
                        cmd => ['playlistcontrol', 'cmd:insert', 'menu:nowhere', "track_id:$idList"],
                    },
                };
                $request->addResultLoop(
                    $loopname, $chunkCount, 'actions', $actions,
                );
                $chunkCount++;
            }

            foreach my $trackObj (@usableTracks) {
                if ($menuMode) {
                    Slim::Control::Queries::_addJiveSong(
                        $request, $loopname, $chunkCount, $chunkCount, $trackObj,
                    );
                } else {
                    Slim::Control::Queries::_addSong(
                        $request, $loopname, $chunkCount, $trackObj, $tags,
                    );
                }
                $chunkCount++;
            }
            if (main::DEBUGLOG) {
                my $finished = Time::HiRes::time();
                $log->debug(sprintf(
                    'Interactive Lab request timing: HTTP=%dms, result processing=%dms, total=%dms',
                    int(($responseReceived - $requestStarted) * 1000),
                    int(($finished - $responseReceived) * 1000),
                    int(($finished - $requestStarted) * 1000),
                ));
            }
            $request->addResult('count', $chunkCount);
            $request->setStatusDone();
        },
        sub {
            my $response = shift;
            my $action = _interactiveActionName($request, $api);
            $log->warn("$action request failed: " . $response->error);
            $request->setStatusDone();
        }
    )->post(
        $url,
        'Timeout' => ($prefs->get('timeout') || 30),
        'Content-Type' => 'application/json;charset=utf-8',
        $jsonData,
    );
    return 1;
}

sub trackInfoHandler {
    return _objectInfoHandler('track', @_);
}

sub albumInfoHandler {
    return _objectInfoHandler('album', @_);
}

sub artistInfoHandler {
    return _objectInfoHandler('artist', @_);
}

sub _objectInfoHandler {
    my ($objectType, $client, $url, $obj, $remoteMeta, $tags) = @_;
    my $actionParam = $objectType eq 'album' ? 'album_id'
                    : $objectType eq 'artist' ? 'artist_id'
                    : 'track_id';

    return {
        type => 'redirect',
        jive => {
            actions => {
                go => {
                    player => 0,
                    cmd => ['blissmixerlab', 'mix'],
                    params => {
                        menu => 1,
                        useContextMenu => 1,
                        $actionParam => $obj->id,
                    },
                },
            },
        },
        name => cstring($client, 'BLISSMIXERLAB_CREATE_MIX'),
        favorites => 0,
        player => {
            mode => 'blissmixerlab_mix',
            modeParams => { $actionParam => $obj->id },
        },
    };
}

sub _trackSimilarityHandler {
    my ($byArtist, $client, $url, $obj, $remoteMeta, $tags) = @_;
    return {
        type => 'redirect',
        jive => {
            actions => {
                go => {
                    player => 0,
                    cmd => ['blissmixerlab', 'list'],
                    params => {
                        menu => 1,
                        useContextMenu => 1,
                        track_id => $obj->id,
                        byArtist => $byArtist,
                    },
                },
            },
        },
        name => cstring(
            $client,
            $byArtist
                ? 'BLISSMIXERLAB_SIMILAR_TRACKS_BY_ARTIST'
                : 'BLISSMIXERLAB_SIMILAR_TRACKS',
        ),
        favorites => 0,
        player => {
            mode => 'blissmixerlab_list',
            modeParams => {
                track_id => $obj->id,
                byArtist => $byArtist,
            },
        },
    };
}

sub similarTracksHandler {
    return _trackSimilarityHandler(0, @_);
}

sub similarTracksByArtistHandler {
    return _trackSimilarityHandler(1, @_);
}

sub _candidateTimingLogMessage {
    my ($raw) = @_;
    return unless defined $raw && length $raw;
    my $timing = eval { from_json($raw) };
    return unless ref($timing) eq 'HASH';
    for my $field (qw(snapshot_read_ms resolve_ids_ms)) {
        return unless defined $timing->{$field} && !ref($timing->{$field}) && $timing->{$field} =~ /\A[0-9]+\z/;
    }
    return sprintf('Candidate library timing: snapshot read and parse=%sms, resolve track IDs=%sms',
        $timing->{snapshot_read_ms}, $timing->{resolve_ids_ms});
}

sub _newDstmHttpRequest {
    my ($success, $failure, $restricted) = @_;
    return Slim::Networking::SimpleAsyncHTTP->new(
        $success, $failure, $restricted ? { timeout => 90 } : {},
    );
}

sub _mixerFailureForSnapshot {
    my ($client, $callback, $num_spot, $snapshot) = @_;
    return $callback->($client, []) if $snapshot;
    return _guardedMixFailed($client, $callback, $num_spot);
}

sub _libraryBlocksFallback {
    my ($client, $callback) = @_;
    require Slim::Music::VirtualLibraries;
    return 0 unless Slim::Music::VirtualLibraries->getLibraryIdForClient($client);
    $log->warn('Cannot fall back to another mixer while a virtual library is active');
    $callback->($client, []);
    return 1;
}

sub _guardedMixFailed {
    my ($client, $callback, $num_spot) = @_;
    return if _libraryBlocksFallback($client, $callback);
    return _mixFailed($client, $callback, $num_spot);
}

sub _guardedMixerNotAvailable {
    my ($client, $callback) = @_;
    return if _libraryBlocksFallback($client, $callback);
    return _mixerNotAvailable($client, $callback);
}

sub _prepareCandidateLibraryForMix {
    my ($client, $database, $callback) = @_;
    my $id;
    my $ok = eval {
        $id = Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id($client);
        Plugins::BlissMixerLab::CandidateLibrarySnapshot::prepare_async($client, $id, $database, sub {
            my ($snapshot, $error) = @_;
            $callback->($snapshot, $id, $error);
        });
        1;
    };
    $callback->(undef, $id, $@ || 'Could not capture candidate library') unless $ok;
}

sub _dstmMix {
    my ($client, $cb, $filterGenres, $callCount, $no_random_fallback) = @_;

    _refreshMixerDatabase();

    if (_weightParam() ne $lastWeights) {
        _stopMixer();
    }

    # If mixer is not running, or not yet informed us of its port, then start mixer
    if (!$mixer || !$mixer->alive || $mixerPort<1) {
        if ($mixerBinary && $callCount < MAX_MIXER_START_CHECKS) {
            $callCount++;
            my $ok = _startMixer(0);
            if ($ok == 1) {
                Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 1, sub {
                    _dstmMix($client, $cb, $filterGenres, $callCount, $no_random_fallback);
                });
                return;
            }
        }

        $lastMixerStart = 0;
        $no_random_fallback ? $cb->($client, []) : _guardedMixerNotAvailable($client, $cb);
        return;
    }

    _resetMixerTimeout();

    main::DEBUGLOG && $log->debug("Get tracks");
    my $useForest = $prefs->get('use_forest') || 0;
    my $useAdaptiveWeights = $prefs->get('use_adaptive_weights') || 0;
    my $numSeedTracks = $useAdaptiveWeights
        ? ($prefs->get('num_seed_tracks') || 3)
        : ($useForest ? NUM_FOREST_SEED_TRACKS : NUM_SEED_TRACKS);
    my $strictSeeds = $useAdaptiveWeights && ($prefs->get('seed_strict_order') // 1);
    my $seedTracks = _getMixableProperties($client, $numSeedTracks, $strictSeeds);

    # don't seed from radio stations - only do if we're playing from some track based source
    # Get list of valid seeds...
    if ($seedTracks && ref $seedTracks && scalar @$seedTracks) {
        my @seedIds = ();
        my @seedsToUse = ();
        my $numSpot = 0;
        foreach my $seedTrack (@$seedTracks) {
            my ($trackObj) = Slim::Schema->find('Track', $seedTrack);
            if ($trackObj) {
                main::DEBUGLOG && $log->debug("Seed " . $trackObj->path . " id:" . $seedTrack);
                if ( $trackObj->path =~ m/^spotify:/ ) {
                    $numSpot++;
                } elsif (! ($trackObj->path =~ m/^deezer:/ || $trackObj->path =~ m/^qobuz:/ || $trackObj->path =~ m/^wimp:/) ) {
                    push @seedsToUse, $trackObj;
                    push @seedIds, $seedTrack;
                }
            }
        }

        if (scalar @seedsToUse > 0) {
            my $strategy;
            my $singleSeedLearnedOverride = 0;
            my $configuredBlend;
            if ($useAdaptiveWeights) {
                my $blend = int($labprefs->get('learned_blend') // 50);
                $configuredBlend = $blend;
                my $matrixFile = Plugins::BlissMixerLab::Survey::matrixPath();
                my $hasMatrix = $matrixFile && -e $matrixFile;
                $singleSeedLearnedOverride = $hasMatrix && scalar(@seedsToUse) == 1;
                my $blendDesc = !$hasMatrix || $blend == 0 ? 'pure variance-based'
                              : $blend == 100              ? 'pure learned matrix'
                              :                              "${blend}% learned matrix";
                $strategy = "adaptive weights ($blendDesc)";
            } elsif ($useForest) {
                $strategy = 'extended isolation forest';
            } else {
                $strategy = 'static weights';
            }
            if (main::INFOLOG) {
                $log->info("Mixing strategy: $strategy");
                if ($singleSeedLearnedOverride && defined $configuredBlend && $configuredBlend < 100) {
                    $log->info("Single-seed override: using pure learned matrix.");
                }
                # At debug level the upstream "Seed /path id:X" messages already list seeds
                unless ($log->is_debug) {
                    $log->info("Seed: " . $_->artistName . " - " . $_->title) for @seedsToUse;
                }
            }

            my $dstm_tracks = $prefs->get('dstm_tracks') || DEF_NUM_DSTM_TRACKS;
            my $lastfmLogContext = _lastfmGuidanceContext();
            my $genericContexts = _genericGuidanceContexts();
            my $lastfmContext = _legacyLastFmForGeneric($lastfmLogContext, $genericContexts);
            my $genericLastFm = $lastfmLogContext->{enabled} && !$lastfmContext->{enabled};
            my ($targetConflict, $genericTargetConflict);
            ($lastfmContext, undef, $targetConflict, $genericContexts, $genericTargetConflict) =
                _resolveTargetShareConflict($lastfmContext, {}, $genericContexts);
            if ($targetConflict) {
                $log->warn($genericTargetConflict
                    ? 'Multiple target-share guidance policies are active; their target-share adjustments are disabled for this mix. Select target share for only one provider.'
                    : 'Multiple target-share guidance policies are active; their artist adjustments are disabled for this mix. Select target share for only one provider.');
            }
            $lastfmLogContext = $genericLastFm ? {%$lastfmLogContext} : $lastfmContext;
            if ($genericLastFm) {
                my ($context) = grep { ref($_) eq 'HASH' && ref($_->{provider}) eq 'HASH'
                    && ($_->{provider}{provider_id} || '') eq 'lastfm' } @$genericContexts;
                if (!$context || ($context->{mode} || '') eq 'observe') {
                    $log->warn('Last.fm guidance has no supported active channel; continuing without its selection adjustment')
                        if !$context && ($lastfmLogContext->{artist_level} || $lastfmLogContext->{track_guidance});
                    $lastfmLogContext->{artist_level} = 0;
                    $lastfmLogContext->{track_guidance} = 0;
                }
            }
            $lastfmLogContext->{artist_level} = 0
                if $genericLastFm && $targetConflict && $lastfmLogContext->{artist_strategy} eq 'target_share';
            my $hasActiveGenericGuidance = _hasActiveGenericGuidance($genericContexts);
            my $lastfmAvailable = $lastfmContext->{enabled} ? 1 : 0;
            my $lastfmProbability = $lastfmContext->{artist_strategy} eq 'target_share'
                ? $lastfmContext->{artist_level} : 0;
            my $lastfmArtistStrategy = $lastfmContext->{artist_strategy};
            my $lastfmArtistInfluence = $lastfmContext->{artist_strategy} eq 'bounded_influence'
                ? $lastfmContext->{artist_level} : 0;
            my $lastfmArtistWeighting = $lastfmAvailable && (
                ($lastfmArtistStrategy eq 'target_share' && $lastfmProbability > 0)
                || ($lastfmArtistStrategy eq 'bounded_influence' && $lastfmArtistInfluence > 0)
            );
            my $lastfmWeighting = $lastfmArtistWeighting;
            my $lastfmTrackGuidance = $lastfmAvailable
                ? $lastfmContext->{track_guidance} : 0;
            my $playCountInfluence = _upstreamPlayCountInfluence();
            my $playCountWeighting = $playCountInfluence != 0;
            my $lastPlayedInfluence = _lastPlayedInfluence();
            my $libraryAgeInfluence = _libraryAgeInfluence();
            my $lastPlayedHorizonDays = _lastPlayedHorizonDays();
            my $libraryAgeHorizonDays = _libraryAgeHorizonDays();
            my $providerGuidance = _librarySignalsGuidanceContext();
            my $providerLocalSignals = $providerGuidance->{enabled} ? 1 : 0;
            if ($providerLocalSignals) {
                my $effective = $providerGuidance->{resolved}{effective} || {};
                $playCountInfluence = int($effective->{playcount_influence} || 0);
                $lastPlayedInfluence = int($effective->{last_played_influence} || 0);
                $libraryAgeInfluence = int($effective->{library_age_influence} || 0);
                $lastPlayedHorizonDays = int($effective->{last_played_horizon_days} || 180);
                $libraryAgeHorizonDays = int($effective->{library_age_horizon_days} || 365);
                $playCountWeighting = $playCountInfluence != 0;
            }
            my $localLibraryWeighting = $lastPlayedInfluence
                || $libraryAgeInfluence;
            my $providerRefinements = $providerLocalSignals
                && Plugins::BlissMixerLab::GuidanceProviderAdapter::has_active_influence(
                    $providerGuidance->{resolved}{effective});
            my $poolMultiplier =
                Plugins::BlissMixer::CandidateSelection::candidatePoolMultiplier(
                $lastfmWeighting, $playCountInfluence
            );
            $poolMultiplier = 10
                if ($lastfmTrackGuidance || $localLibraryWeighting || $providerRefinements || $hasActiveGenericGuidance)
                && $poolMultiplier < 10;
            my $requestCount = $dstm_tracks * $poolMultiplier;
            my $expandedSelection = $lastfmWeighting || $playCountWeighting
                || $lastfmTrackGuidance || $localLibraryWeighting || $providerRefinements || $hasActiveGenericGuidance;
            my $shuffle = $expandedSelection ? 0 : 1;
            main::DEBUGLOG && $log->debug(sprintf(
                'Candidate generation: strategy=%s, seeds=%d, requested=%d, selecting=%d, pool multiplier=%d, shuffle=%d, Last.fm artist mode=%s, artist probability=%d%%, artist influence=%d%%, play-count influence=%+d, Last.fm track influence=%d%%, last-played influence=%+d (horizon=%dd), library-age influence=%+d (horizon=%dd)',
                $strategy, scalar(@seedsToUse), $requestCount, $dstm_tracks,
                $poolMultiplier, $shuffle,
                $lastfmLogContext->{artist_strategy},
                $lastfmLogContext->{artist_strategy} eq 'target_share' ? $lastfmLogContext->{artist_level} : 0,
                $lastfmLogContext->{artist_strategy} eq 'bounded_influence' ? $lastfmLogContext->{artist_level} : 0,
                $playCountInfluence, $lastfmLogContext->{track_guidance},
                $lastPlayedInfluence, $lastPlayedHorizonDays,
                $libraryAgeInfluence, $libraryAgeHorizonDays,
            ));
            # Inflate norepart/norepalb to cover the full pool so the sliding window
            # in bliss-mixer never scrolls past a recently-played artist/album as the
            # large output list is built up (formula: user_setting + requestCount - 1)
            my ($noRepArtOverride, $noRepAlbOverride);
            if ($expandedSelection) {
                my $noRepArt = int($prefs->get('no_repeat_artist') || 0);
                my $noRepAlb = int($prefs->get('no_repeat_album') || 0);
                $noRepArtOverride = $noRepArt > 0 ? $noRepArt + $requestCount - 1 : undef;
                $noRepAlbOverride = $noRepAlb > 0 ? $noRepAlb + $requestCount - 1 : undef;
            }

            my $maxNumPrevTracks = $prefs->get('no_repeat_track');
            if ($maxNumPrevTracks<0 || $maxNumPrevTracks>MAX_PREVIOUS_TRACKS) {
                $maxNumPrevTracks = DEF_MAX_PREVIOUS_TRACKS;
            }
            # When candidate selection inflates norepart, ensure we fetch enough previous
            # tracks to populate that window — otherwise bliss-mixer receives an empty
            # previous list and artist-repeat filtering has no context to work from.
            my $prevFetchCount = $maxNumPrevTracks;
            $prevFetchCount = $noRepArtOverride if defined $noRepArtOverride && $noRepArtOverride > $prevFetchCount;
            $prevFetchCount = $noRepAlbOverride if defined $noRepAlbOverride && $noRepAlbOverride > $prevFetchCount;
            my $previousTracks = _getPreviousTracks($client, $prevFetchCount);
            main::DEBUGLOG && $log->debug("Num tracks to previous: " . ($previousTracks ? scalar(@$previousTracks) : 0));

            # Collect comparison seeds for "what-if" logging (debug only, adaptive weights only)
            my @staticCompSeeds = ();
            my @eifCompSeeds = ();
            if ($log->is_debug && $useAdaptiveWeights) {
                my $staticSeedTracks = _getMixableProperties($client, NUM_SEED_TRACKS, 0);
                if ($staticSeedTracks && ref $staticSeedTracks) {
                    foreach my $st (@$staticSeedTracks) {
                        my ($obj) = Slim::Schema->find('Track', $st);
                        if ($obj && !($obj->path =~ m/^spotify:/ || $obj->path =~ m/^deezer:/ || $obj->path =~ m/^qobuz:/ || $obj->path =~ m/^wimp:/)) {
                            push @staticCompSeeds, $obj;
                        }
                    }
                }
                my $eifSeedTracks = _getMixableProperties($client, NUM_FOREST_SEED_TRACKS, 0);
                if ($eifSeedTracks && ref $eifSeedTracks) {
                    foreach my $st (@$eifSeedTracks) {
                        my ($obj) = Slim::Schema->find('Track', $st);
                        if ($obj && !($obj->path =~ m/^spotify:/ || $obj->path =~ m/^deezer:/ || $obj->path =~ m/^qobuz:/ || $obj->path =~ m/^wimp:/)) {
                            push @eifCompSeeds, $obj;
                        }
                    }
                }
            }

            my $queue_stamp = $client->currentPlaylistUpdateTime();
            _prepareCandidateLibraryForMix($client, $dbPath, sub {
            my ($candidate_snapshot, $candidate_library_id, $prepare_error) = @_;
            if ($prepare_error) {
                $log->warn('Could not capture candidate library: ' . $prepare_error);
                $cb->($client, []);
                return;
            }
            $log->info(Plugins::BlissMixerLab::CandidateLibrarySnapshot::library_log_message($candidate_library_id, $client));
            my $jsonData = _getMixData(\@seedsToUse, $previousTracks ? \@$previousTracks : undef, $requestCount, $shuffle, $filterGenres, $noRepArtOverride, $noRepAlbOverride, $candidate_snapshot, $candidate_library_id);
            my $port = $mixerPort;
            unless ($port) {
                $no_random_fallback ? $cb->($client, []) : _mixerFailureForSnapshot($client, $cb, $numSpot, $candidate_snapshot);
                return;
            }
            my $url = "http://localhost:$port/api/mix";
            main::DEBUGLOG && $log->debug("URL: ${url}");
            _newDstmHttpRequest(
                sub {
                    my $response = shift;
                    if ($candidate_snapshot && ($response->headers->header('X-Bliss-Candidate-Library') || '') ne 'enforced') {
                        $log->warn('Mixer did not confirm candidate library enforcement');
                        $cb->($client, []);
                        return;
                    }
                    main::DEBUGLOG && $log->debug("Received API response: " . ($response->headers->header('X-Bliss-Debug') || $response->content));
                    if (main::DEBUGLOG) {
                        my $timing = _candidateTimingLogMessage($response->headers->header('X-Bliss-Candidate-Timing'));
                        $log->debug($timing) if defined $timing;
                    }

                    # Analyse and log dynamic weights debug info if returned by bliss-mixer
                    if (main::INFOLOG) {
                        my $debugHeader = $response->headers->header('X-Bliss-Debug');
                        if ($debugHeader) {
                            eval {
                                my $dbg = from_json($debugHeader);
                                if ($dbg->{weights} && ref($dbg->{weights}) eq 'ARRAY') {
                                    my %w = map { $_->{feature} => $_->{weight} } @{$dbg->{weights}};

                                    # Sum per-feature weights within each metric group
                                    my $tempo_sum  = $w{Tempo} // 0;
                                    my $timbre_sum = 0;
                                    $timbre_sum += ($w{$_} // 0) for qw(Zcr MeanSpectralCentroid StdDeviationSpectralCentroid MeanSpectralRolloff StdDeviationSpectralRolloff MeanSpectralFlatness StdDeviationSpectralFlatness);
                                    my $loudness_sum = ($w{MeanLoudness} // 0) + ($w{StdDeviationLoudness} // 0);
                                    my $chroma_sum = 0;
                                    $chroma_sum += ($w{"Chroma$_"} // 0) for 1..13;

                                    # Compute equivalent static slider values.
                                    # Static pipeline: slider s -> per-feature w = (s/total*100)/ref -> effective weight w²
                                    # Dynamic pipeline: per-feature weight W_i -> effective weight W_i
                                    # Equivalent: w² = avg(W_i for group) -> w = √avg -> s = w * ref
                                    # Then normalize so sliders sum to 100.
                                    my $eq_tempo    = sqrt($tempo_sum / 1)  * 4;    # 1 feature,  ref=4
                                    my $eq_timbre   = sqrt($timbre_sum / 7) * 30;   # 7 features, ref=30
                                    my $eq_loudness = sqrt($loudness_sum / 2) * 9;  # 2 features, ref=9
                                    my $eq_chroma   = sqrt($chroma_sum / 13) * 57;  # 13 features, ref=57
                                    my $eq_total = $eq_tempo + $eq_timbre + $eq_loudness + $eq_chroma;
                                    if ($eq_total > 0) {
                                        # Scale to sum=96, then +1 each → sum=100, all values in 1..97
                                        my $eq_scale = 96.0 / $eq_total;
                                        $eq_tempo    = 1 + $eq_tempo    * $eq_scale;
                                        $eq_timbre   = 1 + $eq_timbre   * $eq_scale;
                                        $eq_loudness = 1 + $eq_loudness * $eq_scale;
                                        $eq_chroma   = 1 + $eq_chroma   * $eq_scale;
                                        $log->info(sprintf("Equivalent static sliders: Tempo=%.0f  Timbre=%.0f  Loudness=%.0f  Chroma=%.0f  (configured: %d/%d/%d/%d)",
                                            $eq_tempo, $eq_timbre, $eq_loudness, $eq_chroma,
                                            int($prefs->get('weight_tempo') || 4), int($prefs->get('weight_timbre') || 30),
                                            int($prefs->get('weight_loudness') || 9), int($prefs->get('weight_chroma') || 57)));
                                    }

                                    # Sort features by weight to find strongest/weakest seed similarities
                                    my @sorted = sort { $b->{weight} <=> $a->{weight} } @{$dbg->{weights}};
                                    my @top3    = @sorted[0..2];
                                    my @bottom3 = @sorted[-3..-1];

                                    $log->info("Strongest seed similarities (highest weight): "
                                        . join(", ", map { sprintf("%s=%.2f", $_->{feature}, $_->{weight}) } @top3));
                                    $log->info("Weakest seed similarities (lowest weight): "
                                        . join(", ", map { sprintf("%s=%.2f", $_->{feature}, $_->{weight}) } @bottom3));
                                }

                                if ($dbg->{stats}) {
                                    my $s = $dbg->{stats};
                                    $log->info(sprintf("Stats: %d tracks in DB, %d scored, %d usable (discarded: dur=%d bpm=%d genre=%d xmas=%d album=%d; filtered: artist=%d album=%d title=%d)",
                                        $s->{db_total}, $s->{scored}, $s->{usable},
                                        $s->{discarded_duration}, $s->{discarded_bpm}, $s->{discarded_genre}, $s->{discarded_xmas}, $s->{discarded_album},
                                        $s->{filtered_artist}, $s->{filtered_album}, $s->{filtered_title}));
                                }

                                if ($dbg->{timing_ms}) {
                                    my $t = $dbg->{timing_ms};
                                    $log->debug(sprintf("Timing: %dms total (db=%dms calc=%dms sort=%dms filter=%dms)",
                                        $t->{total}, $t->{db_load}, $t->{distance_calc}, $t->{sort}, $t->{filter}));
                                }
                            };
                            if ($@) {
                                $log->debug("Failed to parse debug header: $@");
                            }
                        }
                    }

                    my @songs = split(/\n/, $response->content);
                    my $count = scalar @songs;
                    my $tracks = ();
                    my @trackObjs = ();
                    my $mediaDirs = Slim::Utils::Misc::getMediaDirs('audio');
                    my ($membership_sth, $membership_error, $allowed);
                    if ($candidate_snapshot) {
                        eval {
                            die 'Captured library is unavailable' unless defined($candidate_library_id) && length($candidate_library_id);
                            $membership_sth = Slim::Schema->dbh->prepare('SELECT 1 FROM library_track WHERE library = ? AND track = ? LIMIT 1');
                            $allowed = sub {
                                my ($track) = @_;
                                my $found = eval {
                                    $membership_sth->execute($candidate_library_id, $track->id);
                                    my ($member) = $membership_sth->fetchrow_array;
                                    $membership_sth->finish;
                                    $member ? 1 : 0;
                                };
                                $membership_error = $@ if $@;
                                return $found || 0;
                            };
                            1;
                        } or $membership_error = $@ || 'Could not verify candidate library membership';
                    }

                    for (my $j = 0; $j < $count; $j++) {
                        last if $membership_error;
                        my $trackObj = _pathToTrack($mediaDirs, $songs[$j], $allowed);
                        if (blessed $trackObj) {
                            push @$tracks, $trackObj->url;
                            push @trackObjs, $trackObj;
                            main::DEBUGLOG && $log->debug("  " . $trackObj->path);
                        } else {
                            $log->error('API attempted to mix in a song at ' . $songs[$j] . ' that can\'t be found at that location');
                        }
                    }
                    if ($membership_error) {
                        $log->warn('Could not verify candidate library membership: ' . $membership_error);
                        $cb->($client, []);
                        return;
                    }

                    if (!defined $tracks) {
                        ($candidate_snapshot || $no_random_fallback) ? $cb->($client, [], $count == 0 ? 'no_candidates' : undef)
                            : _mixerFailureForSnapshot($client, $cb, $numSpot, $candidate_snapshot);
                    } else {
                        main::DEBUGLOG && $log->debug("Num tracks to use:" . scalar(@$tracks));
                        if (scalar @$tracks > 0) {
                            my $still_current = sub {
                                return Plugins::BlissMixerLab::GuidanceProviderAdapter::mix_context_is_current(
                                    $queue_stamp, $candidate_library_id,
                                    sub { $client->currentPlaylistUpdateTime() },
                                    sub { Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id($client) },
                                );
                            };
                            my $finish_selection = sub {
                            my ($localSignals, $listenbrainzProfile, $genericProfiles) = @_;
                            unless ($still_current->()) { $cb->($client, []); return }
                            if ($lastfmWeighting || $lastfmTrackGuidance) {
                                my @lastfmArgs = (
                                    \@seedsToUse, \@trackObjs, $dstm_tracks, sub {
                                        my $weightedUrls = shift;
                                        $cb->($client, $still_current->() ? $weightedUrls : []);
                                    }, $lastfmWeighting,
                                    $lastfmArtistStrategy eq 'target_share'
                                        ? $lastfmProbability : 0,
                                    $playCountInfluence, $lastfmTrackGuidance,
                                    $strategy, $localSignals,
                                    $lastfmArtistStrategy eq 'bounded_influence'
                                        ? $lastfmArtistInfluence : 0,
                                    $providerLocalSignals, $listenbrainzProfile, $genericProfiles,
                                );
                                if ($lastfmContext->{source} eq 'api_key') {
                                    _selectViaNativeLastFm(
                                        @lastfmArgs, $lastfmContext,
                                    );
                                }
                                else {
                                    _selectViaLastFm(@lastfmArgs);
                                }
                            } elsif ($playCountWeighting || $localLibraryWeighting || $providerLocalSignals || $hasActiveGenericGuidance) {
                                my $weightedUrls = _selectWeightedCandidates(
                                    \@trackObjs, $dstm_tracks, $playCountInfluence,
                                    undef, 0, undef, undef, 0, $strategy,
                                    $localSignals, 0, $providerLocalSignals, $listenbrainzProfile, $genericProfiles,
                                );
                                $cb->($client, $weightedUrls);
                            } else {
                                if (main::INFOLOG) {
                                    $log->info("Selected tracks (" . scalar(@trackObjs) . "):");
                                    $log->info("  " . $_->artistName . " - " . $_->title) for @trackObjs;
                                }
                                $cb->($client, $tracks);
                            }
                            };
                            my $with_generic = sub {
                                my ($localSignals, $listenbrainzProfile) = @_;
                                my $trusted = Plugins::BlissMixerLab::GuidanceProviderAdapter::trusted_context_from_mix_request($jsonData);
                                my $run = sub {
                                    my $capabilities = shift;
                                    $trusted->{bounded_signal_families_v1} = $capabilities->{bounded_signal_families_v1} ? 1 : 0
                                        if ref($capabilities) eq 'HASH';
                                    _runGenericGuidance($port, $genericContexts, \@seedsToUse, \@trackObjs,
                                        $trusted, $still_current,
                                        sub { $finish_selection->($localSignals, $listenbrainzProfile, $_[0]) });
                                };
                                if (_genericGuidanceNeedsFamilyCapabilities($genericContexts)) {
                                    _guidanceHostCapabilitiesAsync($port, $run);
                                } else {
                                    $run->({});
                                }
                            };
                            my $complete_selection = sub {
                                my $localSignals = shift;
                                $with_generic->($localSignals, undef);
                            };
                            if ($providerLocalSignals && _genericContainsProvider($genericContexts, $providerGuidance->{provider})) {
                                $complete_selection->(undef);
                            } elsif ($providerLocalSignals) {
                                Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_provider_async(
                                    \@trackObjs, $providerGuidance->{provider}, $providerGuidance->{resolved}, int(time()), {
                                        trusted_context => Plugins::BlissMixerLab::GuidanceProviderAdapter::trusted_context_from_mix_request($jsonData),
                                        host_capabilities_async => sub { _guidanceHostCapabilitiesAsync($port, $_[0]) },
                                        native_config => sub { Plugins::BlissGuidance::Discovery::native_spi_config(@_) },
                                        score_batch_async => sub {
                                            my ($config, $request, $done) = @_;
                                            _scoreGuidanceThroughMixerAsync($port, $config, $request,
                                                $providerGuidance->{resolved}{effective}, $providerGuidance->{provider}, $done);
                                        },
                                    }, $complete_selection,
                                );
                            } else {
                                my $signals = $localLibraryWeighting
                                    ? Plugins::BlissMixerLab::LocalLibrarySignals::prepare(\@trackObjs,
                                        $lastPlayedInfluence, $libraryAgeInfluence, undef, undef,
                                        $lastPlayedHorizonDays, $libraryAgeHorizonDays) : undef;
                                $complete_selection->($signals);
                            }

                            # Fire "what-if" comparison requests (debug only, adaptive weights only)
                            # Queued and fired sequentially to avoid overwhelming bliss-mixer
                            if (main::DEBUGLOG && $useAdaptiveWeights) {
                                my $prevRef = $previousTracks ? \@$previousTracks : undef;
                                my @compQueue = ();
                                if (scalar @staticCompSeeds > 0) {
                                    my $staticJson = _buildComparisonJson(\@staticCompSeeds, $prevRef, $dstm_tracks, $filterGenres, 0, 0, 0);
                                    my $staticDesc = sprintf("static weights (Tempo=%d/Timbre=%d/Loudness=%d/Chroma=%d)",
                                        int($prefs->get('weight_tempo') || 4), int($prefs->get('weight_timbre') || 30),
                                        int($prefs->get('weight_loudness') || 9), int($prefs->get('weight_chroma') || 57));
                                    push @compQueue, [$url, $staticDesc, $staticJson];
                                }
                                if (scalar @eifCompSeeds >= 4) {
                                    my $eifJson = _buildComparisonJson(\@eifCompSeeds, $prevRef, $dstm_tracks, $filterGenres, 1, 0, 0);
                                    push @compQueue, [$url, "extended isolation forest", $eifJson];
                                } else {
                                    $log->debug('Comparison for "extended isolation forest" skipped (needs >= 4 seeds, have ' . scalar(@eifCompSeeds) . ')');
                                }
                                # Pure variance-based (no learned matrix influence) — skip if already at blend=0%
                                my $currentBlend = int($labprefs->get('learned_blend') // 50);
                                if ($currentBlend != 0) {
                                    my $varianceJson = _buildComparisonJson(\@seedsToUse, $prevRef, $dstm_tracks, $filterGenres, 0, 1, 0);
                                    push @compQueue, [$url, "adaptive weighting (pure variance, blend=0%)", $varianceJson];
                                }
                                # Pure learned-matrix (full learned matrix influence) — skip if already at blend=100%
                                if ($currentBlend != 100) {
                                    my $learnedJson = _buildComparisonJson(\@seedsToUse, $prevRef, $dstm_tracks, $filterGenres, 0, 1, 100);
                                    push @compQueue, [$url, "adaptive weighting (pure learned, blend=100%)", $learnedJson];
                                }
                                _fireComparisonQueue(\@compQueue) if @compQueue;
                            }
                        } else {
                            ($candidate_snapshot || $no_random_fallback) ? $cb->($client, [], $count == 0 ? 'no_candidates' : undef) : _guardedMixFailed($client, $cb, $numSpot);
                        }
                    }
                },
                sub {
                    my $response = shift;
                    my $error  = $response->error;
                    main::DEBUGLOG && $log->debug("Failed to fetch URL: $error");
                    $log->warn("Candidate-library mixer request failed: $error") if $candidate_snapshot;
                    $no_random_fallback ? $cb->($client, []) : _mixerFailureForSnapshot($client, $cb, $numSpot, $candidate_snapshot);
                }, $candidate_snapshot
            )->post($url, 'Content-Type' => 'application/json;charset=utf-8', $jsonData);
            });
        } else {
            $no_random_fallback ? $cb->($client, []) : _guardedMixFailed($client, $cb, $numSpot);
        }
    } else {
        # Complete the DSTM request even when no queue entry can seed a mix.
        # The guarded callback releases the player's in-flight DSTM state
        # without invoking the unrelated Random Play fallback.
        $cb->($client, []);
    }
}

sub _guidanceHostCapabilitiesAsync {
    my ($port, $cb) = @_;
    return $cb->({}) unless defined $port && $port =~ /^\d+$/ && $port > 0;
    Slim::Networking::SimpleAsyncHTTP->new(
        sub { my $v = eval { from_json($_[0]->content) }; $cb->(ref($v) eq 'HASH' ? $v : {}) },
        sub { $cb->({}) },
        { timeout => 2 },
    )->get("http://localhost:$port/api/guidance/capabilities");
}

sub _scoreGuidanceThroughMixerAsync {
    my ($port, $config, $request, $policy, $provider, $cb, $lease_id, $is_live) = @_;
    # No HTTP request (and therefore no native reader) can have started here.
    # Preserve that local proof so an already-held snapshot lease can settle.
    return $cb->({response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'not_started',
        valid=>0, signals=>[], diagnostic=>'native mixer port is unavailable'})
        unless defined $port && $port =~ /^\d+$/ && $port > 0;
    my $resources = ref($config->{resources_v3}) eq 'ARRAY' ? $config->{resources_v3} : [];
    my $immutable = grep { ref($_) eq 'HASH' && ref($_->{consistency}) eq 'HASH'
        && ($_->{consistency}{kind} || '') =~ /^(?:snapshot|generation_guard)$/ } @$resources;
    if (($lease_id || $immutable) && !$resourceLeases->matches($lease_id, $resources, $config->{artifacts})) {
        return $cb->({valid=>0, signals=>[], diagnostic=>'immutable resource lease lifecycle is not yet supported'});
    }
    my $payload = _guidanceHostPayload($config, $request, $policy, $provider);
    # Serialize before constructing or sending the HTTP request. Only this
    # local failure proves that the native reader could not have started.
    my $json = eval { to_json($payload) };
    return $cb->({response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'not_started',
        valid=>0, signals=>[], diagnostic=>'native guidance request could not be serialized'})
        unless defined $json && !$@;
    # A leased reader needs a durable completion proof if the HTTP caller
    # disappears. Run it in the private one-shot worker, whose output lock
    # and journal survive the Lyrion process; ordinary requests keep HTTP.
    return _scoreGuidanceThroughOneShotAsync($config, $request, $policy, $provider, {}, $cb, $lease_id)
        if $lease_id;
    my $timeout = ($payload->{deadline_ms} / 1000) + 1;
    my ($attempts, $finished, $send) = (0, 0);
    $send = sub {
    $attempts++;
    Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            return if $finished++;
            undef $send;
            my $result = eval { from_json($_[0]->content) };
            $result = {valid=>0, signals=>[], diagnostic=>'native mixer returned invalid guidance JSON'}
                unless ref($result) eq 'HASH';
            _dispatchGuidanceDiagnostics($provider, $result);
            $cb->($result);
        },
        sub {
            return if $finished;
            main::DEBUGLOG && $log->debug('Native guidance: local mixer HTTP connection timed out')
                if defined($_[1]) && $_[1] =~ /^Connect timed out/;
            # Lyrion emits this only from its connect stage, before onConnect
            # writes the request. Never retry an ambiguous post-connect error.
            if (defined($_[1]) && $_[1] =~ /^Connect timed out:/ && $attempts == 1
                    && ref($is_live) eq 'CODE' && eval { $is_live->() }) {
                return $send->();
            }
            $finished = 1;
            undef $send;
            $cb->({valid=>0, signals=>[], diagnostic=>$_[1] || 'native guidance request failed'});
        },
        {timeout=>$timeout},
    )->post("http://localhost:$port/api/guidance/score", 'Content-Type'=>'application/json;charset=utf-8', $json);
    };
    $send->();
}

sub _scoreGuidanceThroughOneShotAsync {
    my ($config, $request, $policy, $provider, $environment, $cb, $lease_id) = @_;
    unless ($mixerBinary && -f $mixerBinary) {
        return $cb->({response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'not_started',
            valid=>0, signals=>[], diagnostic=>'native mixer is unavailable'});
    }
    my $resources = ref($config->{resources_v3}) eq 'ARRAY' ? $config->{resources_v3} : [];
    my $immutable = grep { ref($_) eq 'HASH' && ref($_->{consistency}) eq 'HASH'
        && ($_->{consistency}{kind} || '') =~ /^(?:snapshot|generation_guard)$/ } @$resources;
    if (($lease_id || $immutable) && !$resourceLeases->matches($lease_id, $resources, $config->{artifacts})) {
        return $cb->({valid=>0, signals=>[], diagnostic=>'immutable resource lease lifecycle is not yet supported'});
    }
    my $journal;
    my $spawn_attempted = 0;
    my $private_directory;
    my $payload = _guidanceHostPayload($config, $request, $policy, $provider);
    my $job = eval {
        my $cache_dir = Slim::Utils::Prefs::preferences('server')->get('cachedir');
        Plugins::BlissMixerLab::GuidanceOneShot->start(
            work_dir=>$cache_dir, program=>$mixerBinary, environment=>$environment,
            retain_files=>($lease_id ? 1 : 0),
            on_directory_created=>sub { $private_directory = shift },
            on_spawn_attempt=>sub { $spawn_attempted = 1 },
            ($lease_id ? (before_spawn=>sub {
                my $created = shift;
                my $root = File::Spec->catdir($created->{directory}, 'leases');
                mkdir($root, 0700) or die 'Cannot create private guidance lease journal';
                $journal = Plugins::BlissGuidance::LeaseJournal->new($root) or return 0;
                return $journal->create('lease', {
                    provider_id=>$provider->{provider_id}, native_provider_id=>$payload->{provider}{provider_id},
                    resources=>$resources, artifacts=>$config->{artifacts},
                    binding=>{job_id=>$payload->{job_id}, provider_id=>$payload->{provider}{provider_id},
                        request_sha256=>$created->{request_sha256}},
                });
            }) : ()),
            request=>$payload);
    };
    unless ($job) {
        my $cleanup = !$spawn_attempted && $private_directory ? sub {
            $log->warn('Could not remove unstarted native guidance worker files')
                unless Plugins::BlissMixerLab::GuidanceOneShot->cleanup_unstarted($private_directory, $journal);
        } : undef;
        my $result = $cb->({valid=>0, signals=>[], diagnostic=>'could not start isolated guidance worker',
            (!$spawn_attempted ? (response_version=>'guidance_host_response_v1',
                reader_lifecycle_v1=>'not_started') : ())}, $cleanup);
        $cleanup->() if !$lease_id && $cleanup;
        return $result;
    }
    # Keep polling even if the caller's deadline expires: a late native
    # response may be the only proof that the leased reader has been reaped.
    my $poll;
    $poll = sub {
        my $state = eval { $job->poll };
        if ($state && (($state->{state} || '') eq 'running' || ($state->{state} || '') eq 'cancelling')) {
            Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 0.05, $poll);
            return;
        }
        undef $poll;
        my $response = $state && ref($state->{response}) eq 'HASH' ? $state->{response}
            : {valid=>0, signals=>[], diagnostic=>'isolated guidance worker failed'};
        _dispatchGuidanceDiagnostics($provider, $response);
        my $cleanup = $lease_id ? sub {
            my $root = File::Spec->catdir($job->{directory}, 'leases');
            my $removed = $journal && $journal->remove('lease') && rmdir($root) && $job->cleanup;
            $log->warn('Could not remove settled native guidance worker files') unless $removed;
        } : undef;
        $cb->($response, $cleanup);
    };
    Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 0.01, $poll);
}

sub _runGenericGuidance {
    my ($port, $contexts, $seeds, $tracks, $trusted, $still_current, $callback) = @_;
    unless (ref($contexts) eq 'ARRAY' && @$contexts) { $callback->([]); return }
    $trusted = {} unless ref($trusted) eq 'HASH';
    my $job = eval { Plugins::BlissMixerLab::GuidanceProviderAdapter::build_job_context($seeds, $tracks, [], {strict=>1}) };
    unless ($job) {
        $log->warn('Cannot prepare generic guidance: incomplete or ambiguous track identities');
        $callback->([]); return;
    }
    my $as_of = int(time());
    my @ids = map { $_->{candidate_id} } @{$job->{candidates}};
    Plugins::BlissMixerLab::GenericGuidanceRunner::run($contexts, \@ids, {
        is_current=>$still_current,
        history_profile=>sub {
            my ($context, $result) = @_;
            my $descriptor = $context->{provider}{descriptor};
            my $presentation = ref($descriptor) eq 'HASH' ? $descriptor->{presentation} : undef;
            my $metadata = ref($presentation) eq 'HASH' ? $presentation->{listening_history_logging} : undef;
            return unless ref($metadata) eq 'HASH';
            return Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_generic_history(
                $metadata, $tracks, $context->{resolved}{effective}, $result, $as_of);
        },
        start_deadline=>sub {
            my ($timeout, $context) = @_;
            my $owner = {};
            my $timer = sub {
                my $id = $context->{provider}{provider_id} || 'provider';
                $id =~ s/[^A-Za-z0-9._-]/_/g;
                $log->warn("Guidance provider $id timed out; continuing without its guidance");
                $timeout->();
            };
            my $budget = Plugins::BlissMixerLab::GenericGuidanceRunner::deadline_ms($context);
            Slim::Utils::Timers::setTimer($owner, Time::HiRes::time() + $budget / 1000, $timer);
            return sub { Slim::Utils::Timers::killTimers($owner, $timer) };
        },
        score=>sub {
            my ($context, $done, $is_live) = @_;
            my $provider = $context->{provider};
            my $effective = $context->{resolved}{effective} || {};
            my $native_budget = Plugins::BlissMixerLab::GenericGuidanceRunner::native_deadline_ms($context);
            my $host_budget = Plugins::BlissMixerLab::GenericGuidanceRunner::deadline_ms($context);
            $native_budget = $host_budget if defined($native_budget) && $native_budget > $host_budget;
            my %realtime = defined($native_budget) ? (realtime_budget_ms=>$native_budget) : ();
            my $id = $provider->{provider_id} || 'provider';
            $id =~ s/[^A-Za-z0-9._-]/_/g;
            my $environment = eval { Plugins::BlissGuidance::Discovery::process_environment($provider, $effective,
                {%$trusted, %realtime, as_of_unix_seconds=>$as_of,
                    %{Plugins::BlissMixerLab::GuidanceProviderAdapter::provider_job_context($job, $context->{policies})}}) };
            if ($@ || ref($environment) ne 'HASH') {
                $log->warn("Guidance provider $id has an invalid process environment");
                $done->({valid=>0}); return;
            }
            my $received = 0;
            Plugins::BlissGuidance::Discovery::acquire_artifacts($provider, $effective,
                {%$trusted, %realtime, as_of_unix_seconds=>$as_of, source_tracks=>$seeds,
                    %{Plugins::BlissMixerLab::GuidanceProviderAdapter::provider_job_context($job, $context->{policies})}}, sub {
                    return if $received++;
                    my $acquisition = shift;
                    my $artifact_lease = ref($acquisition) eq 'HASH' ? $acquisition->{artifact_lease_v1} : undef;
                    my $defer_artifact_release = 0;
                    if (ref($artifact_lease) eq 'HASH' && ref($artifact_lease->{release}) eq 'CODE') {
                        my $release = $artifact_lease->{release};
                        $artifact_lease = {%$artifact_lease, release=>sub {
                            return 1 if $defer_artifact_release;
                            return $release->();
                        }};
                    }
                    my $release_unconsumed = sub {
                        return unless ref($artifact_lease) eq 'HASH' && ref($artifact_lease->{release}) eq 'CODE';
                        eval { $artifact_lease->{release}->(); 1 }
                            or $log->warn("Guidance provider $id could not release an unused artifact");
                        undef $artifact_lease;
                    };
                    unless ($is_live->()) { $release_unconsumed->(); return }
                    unless (ref($acquisition) eq 'HASH' && $acquisition->{available} && $still_current->()) {
                        $release_unconsumed->();
                        $log->warn("Guidance provider $id could not prepare its data") if $still_current->();
                        $done->({valid=>0}); return;
                    }
                    my %allowed = map { $_->{channel} => 1 } @{$context->{policies}};
                    my %wire = %$effective;
                    for my $control (@{$provider->{descriptor}{controls} || []}) {
                        delete $wire{$control->{key}}
                            if $control->{guidance_channel} && !$allowed{$control->{guidance_channel}};
                    }
                    my $attempt;
                    $attempt = sub {
                        my ($fallback) = @_;
                        my ($registered_lease, $lease_id, $freshness_lease, $reader_started, $reader_settled);
                        Plugins::BlissMixerLab::GuidanceProviderAdapter::score_from_provider_async(
                        $seeds, $tracks, $provider, $context->{resolved}, {
                            job_context=>$job, selected_channels=>$context->{policies},
                            observe=>($context->{mode} || '') eq 'observe' ? 1 : 0,
                            trusted_context=>{%$trusted, %realtime, as_of_unix_seconds=>$as_of,
                                ($fallback ? (omit_optional_resource_v1=>1) : ()),
                                provider_artifacts=>$acquisition->{artifacts},
                                (defined($artifact_lease) ? (provider_artifact_lease_v1=>$artifact_lease) : ()),
                                register_freshness_lease_v1=>sub {
                                    my $lease = shift;
                                    die 'invalid or duplicate freshness lease' if $freshness_lease || ref($lease) ne 'HASH'
                                        || !ref($lease->{guard}) || ref($lease->{is_current}) ne 'CODE';
                                    $freshness_lease = $lease;
                                    return 1;
                                },
                                register_resource_lease_v1=>sub {
                                    die 'duplicate resource lease registration' if $registered_lease;
                                    $registered_lease = shift;
                                    return 1;
                                }},
                            native_config=>sub {
                                my $config = Plugins::BlissGuidance::Discovery::native_spi_config(@_);
                                die 'guidance source changed before scoring'
                                    if $freshness_lease && !eval { $freshness_lease->{is_current}->() };
                                die 'provider artifact lease was not registered' if $artifact_lease && !$registered_lease;
                                if ($registered_lease || grep { ref($_) eq 'HASH' && ref($_->{consistency}) eq 'HASH'
                                        && ($_->{consistency}{kind} || '') =~ /^(?:snapshot|generation_guard)$/ }
                                        @{ref($config->{resources_v3}) eq 'ARRAY' ? $config->{resources_v3} : []}) {
                                    my $token = 'lab-' . ++$resourceLeaseSerial;
                                    unless ($resourceLeases->hold($token, $registered_lease,
                                            ref($config->{resources_v3}) eq 'ARRAY' ? $config->{resources_v3} : [],
                                            $config->{artifacts})) {
                                        $log->warn("Guidance provider $id unavailable: a durable resource lease is required");
                                        die 'a durable resource lease is required';
                                    }
                                    $lease_id = $token;
                                }
                                return $config;
                            },
                            score_batch_async=>sub { my ($config, $request, $complete) = @_;
                                $reader_started = 1;
                                $request->{deadline_ms} = $native_budget if defined $native_budget;
                                my $complete_with_lease = sub {
                                    my ($result, $cleanup) = @_;
                                    my $stale = $freshness_lease && !eval { $freshness_lease->{is_current}->() };
                                    my $retry = !$fallback && $freshness_lease
                                        && $freshness_lease->{retry_without_optional_resource_v1}
                                        && $is_live->() && $still_current->()
                                        && (ref($result) ne 'HASH' || !$result->{valid} || $stale);
                                    $defer_artifact_release = $retry ? 1 : 0;
                                    if ($lease_id && ref($result) eq 'HASH'
                                            && ($result->{response_version} || '') eq 'guidance_host_response_v1') {
                                        $reader_settled = $resourceLeases->settle($lease_id, $result->{reader_lifecycle_v1});
                                        if ($reader_settled) {
                                            $cleanup->() if ref($cleanup) eq 'CODE';
                                        } elsif ($resourceLeases->matches($lease_id,
                                                ref($config->{resources_v3}) eq 'ARRAY' ? $config->{resources_v3} : [],
                                                $config->{artifacts})) {
                                            _scheduleGuidanceLeaseRetry($lease_id,
                                                ref($config->{resources_v3}) eq 'ARRAY' ? $config->{resources_v3} : [],
                                                $config->{artifacts}, $result->{reader_lifecycle_v1}, $cleanup,
                                                $dstm_generation, 10);
                                        }
                                    }
                                    $result = {%$result, valid=>0, diagnostic=>'guidance source changed during scoring'}
                                        if ref($result) eq 'HASH' && $stale;
                                    $complete->($result);
                                };
                                if (keys %$environment) {
                                    _scoreGuidanceThroughOneShotAsync($config, $request, \%wire, $provider,
                                        $environment, $complete_with_lease, $lease_id);
                                } else {
                                    _scoreGuidanceThroughMixerAsync($port, $config, $request, \%wire, $provider,
                                        $complete_with_lease, $lease_id, $is_live);
                                }
                            },
                        }, sub {
                            my $result = shift;
                            my $retry = !$fallback && $freshness_lease
                                && $freshness_lease->{retry_without_optional_resource_v1}
                                && $is_live->() && $still_current->()
                                && (ref($result) ne 'HASH' || !$result->{valid})
                                && (!$reader_started || ($lease_id && $reader_settled));
                            if ($retry) {
                                $defer_artifact_release = 0;
                                $attempt->(1);
                                return;
                            }
                            $defer_artifact_release = 0;
                            $release_unconsumed->() if !$lease_id;
                            $log->warn("Guidance provider $id failed; continuing without its guidance")
                                unless ref($result) eq 'HASH' && $result->{valid};
                            undef $attempt;
                            $done->($result);
                        });
                    };
                    $attempt->(0);
                });
        },
    }, sub {
        my ($profiles, $observations) = @_;
        if (main::DEBUGLOG && ref($observations) eq 'ARRAY') {
            for my $observation (@$observations) {
                my $provider = $observation->{provider_id} || 'provider';
                $provider =~ s/[^A-Za-z0-9._-]/_/g;
                for my $candidate (sort keys %{$observation->{by_candidate} || {}}) {
                    my $label = substr($candidate, 0, 240);
                    $label =~ s/[\x00-\x1f\x7f]/_/g;
                    for my $signal (@{$observation->{by_candidate}{$candidate}{contributions} || []}) {
                        my $channel = $signal->{channel};
                        $channel =~ s/[^A-Za-z0-9._-]/_/g;
                        $log->debug(sprintf('Guidance observation: provider=%s candidate=%s channel=%s score=%.3f confidence=%.3f',
                            $provider, $label, $channel, $signal->{score}, $signal->{confidence}));
                    }
                }
            }
        }
        $callback->($profiles);
    });
}

sub _dispatchGuidanceDiagnostics {
    my ($provider, $result) = @_;
    my $events = ref($result) eq 'HASH'
        && ref($result->{diagnostics}) eq 'HASH'
        && ref($result->{diagnostics}->{details}) eq 'HASH'
        ? $result->{diagnostics}->{details}->{log_events_v1} : [];
    Plugins::BlissGuidance::Discovery::dispatch_log_events(
        $provider,
        $events,
        { host => 'bliss-mixer-lab' },
    );
    return 1;
}

sub _guidanceJsonCompatible {
    my $value = shift;
    return $value ? JSON::XS::true : JSON::XS::false
        if blessed($value) && blessed($value) eq 'JSON::PP::Boolean';
    return [map { _guidanceJsonCompatible($_) } @$value] if ref($value) eq 'ARRAY';
    return {map { $_ => _guidanceJsonCompatible($value->{$_}) } keys %$value}
        if ref($value) eq 'HASH';
    return $value;
}

sub _guidanceHostPayload {
    my ($config, $request, $policy, $provider) = @_;
    $config = {} unless ref($config) eq 'HASH';
    $request = {} unless ref($request) eq 'HASH';
    $policy = {} unless ref($policy) eq 'HASH';
    # LMS preferences can be string-valued even after validation. The native
    # host consumes influence settings as JSON numbers, not numeric strings.
    my %wirePolicy = %$policy;
    for my $key (keys %wirePolicy) {
        next unless $key =~ /_influence\z/ && defined $wirePolicy{$key}
            && $wirePolicy{$key} =~ /^-?\d+\z/;
        $wirePolicy{$key} = 0 + $wirePolicy{$key};
    }
    if (($config->{spi_version} || 0) == 3) {
        $wirePolicy{observation_only} = JSON::XS::true
            if ref($request->{observation_channels}) eq 'ARRAY';
        my $controls = ref($provider) eq 'HASH' && ref($provider->{descriptor}) eq 'HASH'
            && ref($provider->{descriptor}{controls}) eq 'ARRAY' ? $provider->{descriptor}{controls} : [];
        $wirePolicy{selected_channels} = ref($request->{selected_channels}) eq 'ARRAY'
            ? $request->{selected_channels}
            : ref($request->{observation_channels}) eq 'ARRAY'
            ? $request->{observation_channels} : [map {
            +{ channel => $_->{guidance_channel}, policy => 'bounded_influence',
                weight => (0 + $wirePolicy{$_->{key}}) / 100 }
        } grep {
            ref($_) eq 'HASH' && $_->{guidance_channel} && $_->{key}
                && defined($wirePolicy{$_->{key}}) && $wirePolicy{$_->{key}} =~ /^-?\d+$/
                && $wirePolicy{$_->{key}} != 0
        } @$controls];
    }
    return _guidanceJsonCompatible({
        request_version => 'guidance_host_request_v1',
        job_id => $request->{job_id} || 'blissmixerlab',
        request_id => $request->{request_id} || 'dstm-candidate-pool',
        deadline_ms => int($request->{deadline_ms} || $config->{timeout_ms} || 500),
        provider => {
            provider_id => $config->{id} || '',
            program => $config->{program} || '',
            argv => ref($config->{argv}) eq 'ARRAY' ? $config->{argv} : [],
            options => ref($config->{options}) eq 'HASH' ? $config->{options} : {},
            artifacts => ref($config->{artifacts}) eq 'ARRAY' ? $config->{artifacts} : [],
            resources => ref($config->{resources}) eq 'ARRAY' ? $config->{resources} : [],
            (exists($config->{resources_v3}) ? (resources_v3 => $config->{resources_v3}) : ()),
        },
        policy => \%wirePolicy,
        anchors => ref($request->{anchors}) eq 'ARRAY' ? $request->{anchors} : [],
        context => ref($request->{context}) eq 'HASH' ? $request->{context} : {
            scope => 'global', left_anchor_id => undef,
            right_anchor_id => undef, context_track_ids => [],
        },
        candidates => ref($request->{candidates}) eq 'ARRAY' ? $request->{candidates} : [],
    });
}

sub _selectViaNativeLastFm {
    my ($seeds, $trackObjs, $finalCount, $cb, $artistWeighting,
        $targetPercent, $playCountInfluence, $trackGuidance, $strategy,
        $localSignals, $artistInfluence, $providerSignals, $listenbrainzProfile, $genericProfiles, $context) = @_;
    $artistWeighting ||= 0;
    $targetPercent ||= 0;
    $playCountInfluence ||= 0;
    $trackGuidance ||= 0;
    $artistInfluence ||= 0;
    $providerSignals ||= 0;

    main::DEBUGLOG && $log->debug(sprintf(
        'Last.fm evidence: %d seeds, %d Bliss candidates, artist mode=%s, artist probability=%d%%, artist influence=%d%%, track influence=%d%%, selecting=%d',
        scalar(@$seeds), scalar(@$trackObjs),
        $artistInfluence ? 'bounded-influence' : ($artistWeighting ? 'target-share' : 'disabled'),
        $artistWeighting && !$artistInfluence ? $targetPercent : 0,
        $artistInfluence,
        $trackGuidance, $finalCount,
    ));

    Plugins::BlissMixerLab::GuidanceProviderAdapter::lastfm_evidence_from_provider_async(
        $seeds, $trackObjs, $context->{provider}, $context->{resolved},
        {
            trusted_context => {},
            native_config => sub {
                return Plugins::BlissGuidance::Discovery::native_spi_config(@_);
            },
            score_batch_async => sub {
                my ($config, $request, $done) = @_;
                _scoreGuidanceThroughMixerAsync($mixerPort, $config, $request,
                    $context->{resolved}{effective}, $context->{provider}, $done);
            },
        },
    sub {
    my $evidence = shift;

    my %byUrl = map { $_->url => $_ } @$trackObjs;
    my %lastfmArtists;
    if ($artistWeighting) {
        for my $seed (@$seeds) {
            my $key = Plugins::BlissMixer::Plugin::_lastfmNormalizeArtist(
                $seed->artistName
            );
            $lastfmArtists{$key} = 1 if length $key;
        }
    }
    my $trackMatches = { mbid => {}, name => {} };
    if ($evidence->{valid}) {
        for my $url (keys %{$evidence->{artist_candidates} || {}}) {
            my $track = $byUrl{$url} || next;
            my $key = Plugins::BlissMixer::Plugin::_lastfmNormalizeArtist(
                $track->artistName
            );
            $lastfmArtists{$key} = 1 if length $key;
        }
        for my $url (keys %{$evidence->{track_candidates} || {}}) {
            my $track = $byUrl{$url} || next;
            my $support = $evidence->{track_candidates}{$url};
            my $mbid = lc(eval { $track->musicbrainz_id } || '');
            $trackMatches->{mbid}{$mbid} = $support
                if $mbid =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
            my $nameKey = _lastfmTrackNameKey(
                eval { $track->artistName }, eval { $track->title },
            );
            $trackMatches->{name}{$nameKey} = $support if length $nameKey;
        }
    }
    else {
        main::INFOLOG && $log->info(
            'Last.fm unavailable: continuing without Last.fm evidence'
        );
    }

    if ($evidence->{valid} && $artistWeighting) {
        main::INFOLOG && $log->info(
            'Last.fm: ' . scalar(keys %lastfmArtists)
            . ' endorsed artists (incl. seed artists)'
        );
    }
    my $weightedUrls = _selectWeightedCandidates(
        $trackObjs,
        $finalCount,
        $playCountInfluence,
        $evidence->{valid} && $artistWeighting ? \%lastfmArtists : undef,
        $artistWeighting ? $targetPercent : 0,
        undef,
        $evidence->{valid} ? $trackMatches : undef,
        $trackGuidance,
        $strategy,
        $localSignals,
        $artistInfluence,
        $providerSignals,
        $listenbrainzProfile,
        $genericProfiles,
    );
    $cb->($weightedUrls);
    });
}

sub _lastfmTrackNameKey {
    my ($artist, $title) = @_;
    for ($artist, $title) {
        $_ = lc($_ || '');
        s/^\s+|\s+$//g;
        s/\s+/ /g;
    }
    return '' unless length $artist && length $title;
    return $artist . '|' . $title;
}

sub _selectViaLastFm {
    my ($seeds, $trackObjs, $finalCount, $cb, $artistWeighting,
        $targetPercent, $playCountInfluence, $trackGuidance, $strategy,
    $localSignals, $artistInfluence, $providerSignals, $listenbrainzProfile, $genericProfiles) = @_;
    $artistWeighting ||= 0;
    $targetPercent ||= 0;
    $playCountInfluence ||= 0;
    $trackGuidance ||= 0;
    $artistInfluence ||= 0;
    $providerSignals ||= 0;

    my @seedInfo;
    my %lastfmArtists;
    my %seenArtists;

    main::DEBUGLOG && $log->debug(sprintf(
        'Last.fm evidence: %d seeds, %d Bliss candidates, artist mode=%s, artist probability=%d%%, artist influence=%d%%, track influence=%d%%, selecting=%d',
        scalar(@$seeds), scalar(@$trackObjs),
        $artistInfluence ? 'bounded-influence' : ($artistWeighting ? 'target-share' : 'disabled'),
        $artistWeighting && !$artistInfluence ? $targetPercent : 0,
        $artistInfluence,
        $trackGuidance, $finalCount,
    ));

    if ($artistWeighting) {
        foreach my $seed (@$seeds) {
            my $key = Plugins::BlissMixer::Plugin::_lastfmNormalizeArtist(
                $seed->artistName
            );
            $lastfmArtists{$key} = 1;
            unless ($seenArtists{$key}++) {
                push @seedInfo, {
                    artist      => $seed->artistName,
                    artist_mbid => eval {
                        $seed->artist ? $seed->artist->musicbrainz_id : undef
                    },
                };
            }
        }
    }

    my $artistStats = {succeeded => 0, failed => 0};
    my $trackStats = {succeeded => 0, failed => 0, error_codes => []};
    my $trackMatches = {mbid => {}, name => {}};
    my $artistDone = $artistWeighting ? 0 : 1;
    my $trackDone = $trackGuidance ? 0 : 1;
    my $completed = 0;
    my $timedOut = 0;
    my $timerOwner = {};
    my ($finish, $deadline);

    $finish = sub {
        return if $completed || !$artistDone || !$trackDone;
        $completed = 1;
        Slim::Utils::Timers::killTimers($timerOwner, $deadline);

        if ($timedOut) {
            $log->warn('Last.fm evidence deadline reached; using the available partial result');
        }
        if (main::INFOLOG && (($artistStats->{failed} || 0) + ($trackStats->{failed} || 0)) > 0) {
            $log->info(sprintf(
                'Last.fm partial result: artist lookups %d succeeded/%d failed, track lookups %d succeeded/%d failed',
                $artistStats->{succeeded} || 0, $artistStats->{failed} || 0,
                $trackStats->{succeeded} || 0, $trackStats->{failed} || 0,
            ));
        }

        my $hadSuccess = ($artistStats->{succeeded} || 0)
            + ($trackStats->{succeeded} || 0);
        unless ($hadSuccess) {
            main::INFOLOG && $log->info(
                'Last.fm unavailable: continuing without Last.fm evidence'
            );
            $cb->(_selectWeightedCandidates(
                $trackObjs, $finalCount, $playCountInfluence,
                undef, 0, undef, undef, 0, $strategy, $localSignals,
                $artistInfluence, $providerSignals, $listenbrainzProfile, $genericProfiles
            ));
            return;
        }

        if ($artistWeighting) {
            main::INFOLOG && $log->info(
                'Last.fm: ' . scalar(keys %lastfmArtists)
                . ' endorsed artists (incl. seed artists)'
            );
        }
        $cb->(_selectWeightedCandidates(
            $trackObjs,
            $finalCount,
            $playCountInfluence,
            $artistWeighting ? \%lastfmArtists : undef,
            $artistWeighting ? $targetPercent : 0,
            undef,
            $trackMatches,
            $trackGuidance,
            $strategy,
            $localSignals,
            $artistInfluence,
            $providerSignals,
            $listenbrainzProfile,
            $genericProfiles,
        ));
    };

    $deadline = sub {
        return if $completed;
        $timedOut = 1;
        $artistDone = 1;
        $trackDone = 1;
        $finish->();
    };
    Slim::Utils::Timers::setTimer(
        $timerOwner,
        Time::HiRes::time() + LASTFM_EVIDENCE_TIMEOUT,
        $deadline,
    );

    if ($artistWeighting) {
        Plugins::BlissMixer::Plugin::_fetchSimilarArtistsForSeeds(
            [@seedInfo], \%lastfmArtists, sub {
                $artistDone = 1;
                $finish->();
            }, $artistStats
        );
    }

    if ($trackGuidance) {
        Plugins::BlissMixerLab::LastFmTrackSimilarity::collect(
            $seeds,
            sub {
                $trackDone = 1;
                $finish->();
            },
            $trackMatches,
            $trackStats,
        );
    }
}

sub _databaseRefreshAction {
    my ($analysisRunning, $mixerAlive, $knownSignature, $currentSignature,
        $refreshDeferred) = @_;
    return 'none' unless $mixerAlive;
    return 'defer'
        if $analysisRunning && $knownSignature ne $currentSignature;
    return 'restart'
        if !$analysisRunning
        && ($refreshDeferred || $knownSignature ne $currentSignature);
    return 'none';
}

sub _resolveTargetShareConflict {
    my ($left, $right, $generic) = @_;
    $left = {} unless ref($left) eq 'HASH';
    $right = {} unless ref($right) eq 'HASH';
    $generic = [] unless ref($generic) eq 'ARRAY';
    my $is_legacy_target = sub { $_[0]{enabled} && ($_[0]{artist_strategy} || '') eq 'target_share'
        && ($_[0]{artist_level} || 0) > 0 ? 1 : 0 };
    my ($generic_count, $generic_non_artist) = (0, 0);
    for my $context (@$generic) {
        next unless ref($context) eq 'HASH' && ($context->{mode} || '') ne 'observe'
            && ref($context->{policies}) eq 'ARRAY';
        my $provider = $context->{provider};
        my $descriptor = ref($provider) eq 'HASH' ? $provider->{descriptor} : undef;
        my $presentation = ref($descriptor) eq 'HASH' ? $descriptor->{presentation} : undef;
        my $logging = ref($presentation) eq 'HASH' ? $presentation->{similarity_logging} : undef;
        my $roles = ref($logging) eq 'HASH' && ref($logging->{channel_roles}) eq 'HASH'
            ? $logging->{channel_roles} : {};
        for my $policy (@{$context->{policies}}) {
            next unless ref($policy) eq 'HASH' && ($policy->{policy} || '') eq 'target_share'
                && ($policy->{target_percent} || 0) > 0;
            $generic_count++;
            $generic_non_artist++ unless ($roles->{$policy->{channel} || ''} || '') eq 'artist';
        }
    }
    my $conflict = $is_legacy_target->($left) + $is_legacy_target->($right) + $generic_count > 1;
    return ($left, $right, 0, $generic, 0) unless $conflict;
    my @filtered;
    for my $context (@$generic) {
        if (ref($context) ne 'HASH' || ($context->{mode} || '') eq 'observe'
                || ref($context->{policies}) ne 'ARRAY') { push @filtered, $context; next }
        my @policies = grep { ref($_) ne 'HASH' || ($_->{policy} || '') ne 'target_share' } @{$context->{policies}};
        push @filtered, {%$context, policies=>\@policies} if @policies;
    }
    return ($is_legacy_target->($left) ? {%$left, artist_level=>0} : $left,
        $is_legacy_target->($right) ? {%$right, artist_level=>0} : $right,
        1, \@filtered, $generic_non_artist ? 1 : 0);
}

sub _lastfmGuidanceContext {
    my $neutral = {
        enabled => 0,
        source => '',
        track_guidance => 0,
        artist_strategy => 'disabled',
        artist_level => 0,
    };
    my $all_state = $labprefs->get('guidance_provider_state');
    $all_state = { schema_version => 1, providers => {} }
        unless ref($all_state) eq 'HASH';
    my $host_state = Plugins::BlissGuidance::Policy::host_state(
        $all_state, 'lastfm',
    );
    return $neutral unless $host_state->{enabled};

    my $discovery = Plugins::BlissGuidance::Discovery::discover();
    my ($provider) = grep {
        ($_->{provider_id} || '') eq 'lastfm'
    } @{$discovery->{providers} || []};
    return $neutral unless $provider && $provider->{available};

    my $resolved = Plugins::BlissGuidance::Policy::resolve(
        $provider, $host_state, {},
    );
    return $neutral unless $resolved->{valid} && $resolved->{enabled};

    my $effective = $resolved->{effective} || {};
    my $source = $effective->{source} || 'lastmix';

    my $track = int($effective->{lastfm_track_influence} || 0);
    $track = 0 if $track < 0;
    $track = 100 if $track > 100;
    my $mode = ($effective->{lastfm_artist_mode} || '') eq 'bounded_influence'
        ? 'bounded_influence' : 'target_share';
    my $level = int($effective->{lastfm_artist_level} || 0);
    $level = 0 if $level < 0;
    $level = 100 if $level > 100;
    return {
        enabled => 1,
        source => $source,
        track_guidance => $track,
        artist_strategy => $mode,
        artist_level => $level,
        provider => $provider,
        resolved => $resolved,
    };
}

sub _legacyLastFmForGeneric {
    my ($legacy, $contexts) = @_;
    return $legacy unless ref($legacy) eq 'HASH' && $legacy->{enabled} && ref($contexts) eq 'ARRAY';
    my $native = ref($legacy->{provider}) eq 'HASH' && ref($legacy->{provider}{descriptor}) eq 'HASH'
        ? $legacy->{provider}{descriptor}{native_spi} : undef;
    my $v3 = ref($native) eq 'HASH' && ($native->{spi_version} || 0) == 3;
    return $legacy unless $v3 || grep { ref($_) eq 'HASH' && ref($_->{provider}) eq 'HASH'
        && ($_->{provider}{provider_id} || '') eq 'lastfm' } @$contexts;
    return {%$legacy, enabled=>0, track_guidance=>0, artist_strategy=>'disabled', artist_level=>0};
}

sub _listenbrainzGuidanceContext {
    my $neutral = { enabled => 0, track_guidance => 0, artist_strategy => 'disabled', artist_level => 0 };
    my $state = $labprefs->get('guidance_provider_state');
    $state = { schema_version => 1, providers => {} } unless ref($state) eq 'HASH';
    my $host = Plugins::BlissGuidance::Policy::host_state($state, 'listenbrainz');
    return $neutral unless $host->{enabled};
    my $discovery = Plugins::BlissGuidance::Discovery::discover();
    my ($provider) = grep { ($_->{provider_id} || '') eq 'listenbrainz' } @{$discovery->{providers} || []};
    return $neutral unless $provider && $provider->{available};
    my $resolved = Plugins::BlissGuidance::Policy::resolve($provider, $host, {});
    return $neutral unless $resolved->{valid} && $resolved->{enabled};
    my $effective = $resolved->{effective} || {};
    my $track = int($effective->{listenbrainz_track_influence} || 0);
    my $level = int($effective->{listenbrainz_artist_level} || 0);
    $track = $track < 0 ? 0 : $track > 100 ? 100 : $track;
    $level = $level < 0 ? 0 : $level > 100 ? 100 : $level;
    return { enabled => 1, track_guidance => $track, artist_level => $level,
        artist_strategy => ($effective->{listenbrainz_artist_mode} || '') eq 'bounded_influence'
            ? 'bounded_influence' : 'target_share', provider => $provider, resolved => $resolved };
}

sub _hasActiveGenericGuidance {
    my $contexts = shift;
    return 0 unless ref($contexts) eq 'ARRAY';
    return scalar grep { ref($_) eq 'HASH' && ($_->{mode} || '') ne 'observe' } @$contexts;
}

sub _genericGuidanceNeedsFamilyCapabilities {
    my $contexts = shift;
    return 0 unless ref($contexts) eq 'ARRAY';
    for my $context (@$contexts) {
        next unless ref($context) eq 'HASH' && ref($context->{scoring_options}) eq 'HASH';
        for my $options (values %{$context->{scoring_options}}) {
            return 1 if ref($options) eq 'HASH' && ($options->{combination} || '') eq 'bounded_family';
        }
    }
    return 0;
}

sub _genericContainsProvider {
    my ($contexts, $provider) = @_;
    return 0 unless ref($contexts) eq 'ARRAY' && ref($provider) eq 'HASH'
        && defined($provider->{provider_id});
    return scalar grep { ref($_) eq 'HASH' && ref($_->{provider}) eq 'HASH'
        && ($_->{provider}{provider_id} || '') eq $provider->{provider_id} } @$contexts;
}

sub _genericGuidanceContexts {
    my $state = $labprefs->get('guidance_provider_state');
    $state = {schema_version=>1, providers=>{}} unless ref($state) eq 'HASH';
    my $observers = $labprefs->get('guidance_observation_providers');
    $observers = {} unless ref($observers) eq 'HASH';
    my $discovery = Plugins::BlissGuidance::Discovery::discover();
    my @contexts;
    for my $provider (@{$discovery->{providers} || []}) {
        my $id = $provider->{provider_id} || next;
        next unless $provider->{available} && ref($provider->{descriptor}) eq 'HASH';
        my $descriptor = $provider->{descriptor};
        next unless ref($descriptor->{native_spi}) eq 'HASH'
            && ($descriptor->{native_spi}{spi_version} || 0) == 3;
        my $host = Plugins::BlissGuidance::Policy::host_state($state, $id);
        next unless $host->{enabled};
        my $resolved = Plugins::BlissGuidance::Policy::resolve($provider, $host, {});
        next unless $resolved->{valid} && $resolved->{enabled};
        my $effective = $resolved->{effective} || {};
        my $observe = $observers->{$id} ? 1 : 0;
        my (@policies, %scoring_options);
        for my $control (@{$descriptor->{controls} || []}) {
            next unless ref($control) eq 'HASH' && $control->{key} && $control->{guidance_channel};
            my $policy = $control->{guidance_policy} || 'bounded_influence';
            if ($policy eq 'target_share_or_bounded') {
                my $mode = $effective->{$control->{guidance_mode_key} || ''} || 'target_share';
                $policy = $mode;
            }
            my $selection;
            if ($policy eq 'target_share') {
                my $value = $effective->{$control->{key}};
                next unless defined($value) && !ref($value) && $value =~ /^\d+$/
                    && $value <= 100 && ($value != 0 || $observe);
                $selection = {channel=>$control->{guidance_channel}, policy=>'target_share',
                    weight=>$observe ? 0 : $value / 100, target_percent=>0 + $value};
            } elsif ($policy eq 'bounded_influence') {
                my $value = $effective->{$control->{key}};
                next unless defined($value) && !ref($value) && $value =~ /^-?\d+$/
                    && $value >= -100 && $value <= 100 && ($value != 0 || $observe);
                $selection = {channel=>$control->{guidance_channel}, policy=>'bounded_influence',
                    weight=>$observe ? 0 : $value / 100};
            } else {
                $log->warn("Guidance provider $id: unsupported Lab policy $policy");
                next;
            }
            push @policies, $selection;
            my %options;
            for my $key (qw(signal_interpretation confidence_handling combination)) {
                my $descriptor_key = 'guidance_' . $key;
                $options{$key} = $control->{$descriptor_key} if exists $control->{$descriptor_key};
            }
            $scoring_options{$control->{guidance_channel}} = \%options if keys %options;
        }
        push @contexts, {provider=>$provider, resolved=>$resolved, policies=>\@policies,
            (keys(%scoring_options) ? (scoring_options=>\%scoring_options) : ()),
            ($observe ? (mode=>'observe') : ())} if @policies;
    }
    return \@contexts;
}

sub _lastfmArtistWeightForDiagnostics {
    my ($entry, $artistInfluence) = @_;
    return 1 unless $entry;
    my $field = $artistInfluence
        ? 'lastfm_artist_weight' : 'lastfm_weight';
    my $weight = $entry->{$field};
    return defined $weight && $weight > 0 ? $weight : 1;
}

sub _candidateSelectionSummaryDetails {
    my (
        $entries, $result, $poolSize, $lastfmArtists,
        $artistInfluence, $lastfmTarget,
        $trackMatchCount, $trackGuidance,
        $playCountInfluence, $localSignals, $listenbrainzProfile, $genericProfiles,
    ) = @_;

    my @details;
    if ($lastfmArtists) {
        my $artistMatches = $artistInfluence
            ? scalar(grep { $_->{lastfm_artist_match} } @$entries)
            : ($result->{endorsed_count} || 0);
        my $modeDetail = $artistInfluence
            ? sprintf('bounded-influence=%d%%', $artistInfluence)
            : sprintf('target-share=%d%%', $lastfmTarget);
        push @details, sprintf(
            'Last.fm artists=%d/%d (%s)',
            $artistMatches, $poolSize, $modeDetail,
        );
    }
    push @details, sprintf(
        'Last.fm tracks=%d/%d (influence=%d%%)',
        $trackMatchCount, $poolSize, $trackGuidance,
    ) if $trackGuidance;

    if ($listenbrainzProfile && $listenbrainzProfile->{artist}) {
        if ($listenbrainzProfile->{artist_level}) {
            my $mode = ($listenbrainzProfile->{artist_strategy} || '') eq 'target_share'
                ? 'target-share' : 'bounded-influence';
            push @details, sprintf('ListenBrainz artists=%d/%d (%s=%d%%)',
                scalar(grep { $_->{listenbrainz_artist_match} } @$entries),
                $poolSize, $mode, $listenbrainzProfile->{artist_level});
        }
        if ($listenbrainzProfile->{track_level}) {
            push @details, sprintf('ListenBrainz tracks=%d/%d (influence=%d%%)',
                scalar(grep { $_->{listenbrainz_track_match} } @$entries),
                $poolSize, $listenbrainzProfile->{track_level});
        }
    }

    for my $profile (@{ref($genericProfiles) eq 'ARRAY' ? $genericProfiles : []}) {
        next unless ref($profile) eq 'HASH' && $profile->{similarity_report};
        push @details, @{Plugins::BlissMixerLab::GenericSimilarityPresentation::summary(
            $profile->{similarity_report}, $poolSize)};
    }

    if ($playCountInfluence) {
        my @counts = sort { $a <=> $b } map { $_->{playcount} } @$entries;
        my $middle = int(@counts / 2);
        my $median = @counts % 2
            ? $counts[$middle]
            : (($counts[$middle - 1] + $counts[$middle]) / 2);
        push @details, sprintf(
            'play-count (influence=%+d, min/median/max=%d/%.1f/%d, unknown=%d)',
            $playCountInfluence,
            $counts[0], $median, $counts[-1],
            $result->{unknown_playcounts},
        );
    }
    if ($localSignals && $localSignals->{active}) {
        push @details, sprintf(
            'last-played (influence=%+d, horizon=%dd, known=%d)',
            $localSignals->{last_played_influence},
            $localSignals->{last_played_horizon_days} || 180,
            $localSignals->{known_last_played},
        ) if $localSignals->{last_played_influence};
        push @details, sprintf(
            'library-age (influence=%+d, horizon=%dd, known=%d)',
            $localSignals->{library_age_influence},
            $localSignals->{library_age_horizon_days} || 365,
            $localSignals->{known_library_age},
        ) if $localSignals->{library_age_influence};
    }
    return \@details;
}

sub _guidanceSourceDebugLine {
    my $profile = shift;
    return undef unless ref($profile) eq 'HASH';
    my $provenance = $profile->{guidance_source_provenance};
    return undef unless ref($provenance) eq 'HASH';
    my $provider_id = $provenance->{provider_id} || '';
    my $sources = $provenance->{source_by_channel};
    return undef unless $provider_id =~ /^[A-Za-z0-9._-]+$/
        && ref($sources) eq 'HASH';
    my %labels = (
        lyrion => 'Lyrion',
        alternative_play_count => 'Alternative Play Count',
    );
    return undef unless $labels{$sources->{playcount} || ''}
        && $labels{$sources->{last_played} || ''}
        && $labels{$sources->{library_age} || ''};
    return sprintf(
        'Guidance sources: provider=%s, play-count=%s, last-played=%s, library-age=%s.',
        $provider_id,
        $labels{$sources->{playcount}},
        $labels{$sources->{last_played}},
        $labels{$sources->{library_age}},
    );
}

sub _librarySignalsGuidanceContext {
    my $all_state = $labprefs->get('guidance_provider_state');
    $all_state = { schema_version => 1, providers => {} }
        unless ref($all_state) eq 'HASH';
    my $host_state = Plugins::BlissGuidance::Policy::host_state(
        $all_state, 'library-signals',
    );
    return { enabled => 0 } unless $host_state->{enabled};

    my $discovery = Plugins::BlissGuidance::Discovery::discover();
    my ($provider) = grep {
        ($_->{provider_id} || '') eq 'library-signals'
    } @{$discovery->{providers} || []};
    # Once the user enables the coherent provider layer, it must either score
    # through that layer or remain neutral.  It must not quietly restore the
    # legacy direct SQLite path merely because discovery/runtime failed.
    return { enabled => 1, provider => undef, resolved => { effective => {} } }
        unless $provider && $provider->{available};
    my $resolved = Plugins::BlissGuidance::Policy::resolve(
        $provider, $host_state, {},
    );
    return { enabled => 1, provider => undef, resolved => { effective => {} } }
        unless $resolved->{valid} && $resolved->{enabled};
    return {
        enabled => 1,
        provider => $provider,
        resolved => $resolved,
    };
}

sub _upstreamPlayCountInfluence {
    return 0 unless main::STATISTICS;
    my $influence = int($prefs->get('playcount_influence') || 0);
    $influence = -100 if $influence < -100;
    $influence = 100 if $influence > 100;
    return $influence;
}

sub _lastPlayedInfluence {
    my $influence = int($labprefs->get('last_played_influence') || 0);
    $influence = -100 if $influence < -100;
    $influence = 100 if $influence > 100;
    return $influence;
}

sub _lastPlayedHorizonDays {
    my $horizon = int($labprefs->get('last_played_horizon_days') || 180);
    $horizon = 30 if $horizon < 30;
    $horizon = 1825 if $horizon > 1825;
    return $horizon;
}

sub _libraryAgeInfluence {
    my $influence = int($labprefs->get('library_age_influence') || 0);
    $influence = -100 if $influence < -100;
    $influence = 100 if $influence > 100;
    return $influence;
}

sub _libraryAgeHorizonDays {
    my $horizon = int($labprefs->get('library_age_horizon_days') || 365);
    $horizon = 30 if $horizon < 30;
    $horizon = 3650 if $horizon > 3650;
    return $horizon;
}

sub _selectWeightedCandidates {
    my ($trackObjs, $finalCount, $playCountInfluence, $lastfmArtists,
        $lastfmTarget, $random, $lastfmTracks, $trackGuidance, $strategy,
        $localSignals, $artistInfluence, $providerSignals, $listenbrainzProfile, $genericProfiles) = @_;
    $genericProfiles = [] unless ref($genericProfiles) eq 'ARRAY';
    my $historyProfile;
    unless ($localSignals) {
        ($historyProfile) = grep { ref($_) eq 'HASH' && ref($_->{history_report}) eq 'HASH' } @$genericProfiles;
        if ($historyProfile) {
            $localSignals = {%{$historyProfile->{history_report}}, presentation_only=>1};
            $playCountInfluence = $localSignals->{playcount_influence} || 0;
            $providerSignals = 1;
        }
    }
    my @similarityReports = map { $_->{similarity_report} }
        grep { ref($_) eq 'HASH' && ref($_->{similarity_report}) eq 'HASH' } @$genericProfiles;
    $trackGuidance ||= 0;
    $strategy ||= 'unknown';
    $artistInfluence ||= 0;
    $providerSignals ||= 0;
    # Bounded artist influence is a per-candidate multiplier.  Do not also
    # pass the upstream target-share percentage, or the same evidence would
    # be applied twice by CandidateSelection.
    $lastfmTarget = 0 if $artistInfluence;

    my $trackWeightCallback = $trackGuidance || $artistInfluence
        || ($localSignals && $localSignals->{active}) || $listenbrainzProfile || @$genericProfiles ? sub {
        my ($track, $entry) = @_;
        my $weight = 1;
        my $url = eval { $track->url } || '';
        for my $profile (@$genericProfiles) {
            next unless ref($profile) eq 'HASH' && ref($profile->{by_candidate}) eq 'HASH';
            my $candidate = $profile->{by_candidate}{$url};
            next unless ref($candidate) eq 'HASH' && defined($candidate->{weight});
            my $isHistory = $historyProfile && refaddr($profile) == refaddr($historyProfile);
            $weight *= $candidate->{weight} unless $isHistory && !$localSignals->{active};
            next if $isHistory;
            push @{$entry->{generic_guidance}}, {provider_id=>$profile->{provider_id},
                presentation=>$profile->{presentation}, similarity_report=>$profile->{similarity_report}, %$candidate};
        }
        $weight *= Plugins::BlissMixerLab::ListenBrainzSelection::weight(
            $listenbrainzProfile, $track, $entry,
        ) if $listenbrainzProfile;
        if ($artistInfluence && $lastfmArtists) {
            my $artistKey = Plugins::BlissMixer::Plugin::_lastfmNormalizeArtist(
                eval { $track->artistName } || ''
            );
            my $artistMatch = exists $lastfmArtists->{$artistKey} ? 1 : 0;
            my $artistWeight = _lastfmTrackWeight($artistMatch, $artistInfluence);
            $entry->{endorsed} = $artistMatch;
            $entry->{lastfm_artist_match} = $artistMatch;
            $entry->{lastfm_artist_weight} = $artistWeight;
            $entry->{lastfm_weight} = $artistWeight;
            $weight *= $artistWeight;
        }
        if ($trackGuidance) {
            my $trackSupport =
                Plugins::BlissMixerLab::LastFmTrackSimilarity::candidateSupport(
                    $track, $lastfmTracks
                );
            my $trackWeight = _lastfmTrackWeight(
                $trackSupport, $trackGuidance
            );
            $entry->{track_support} = $trackSupport;
            $entry->{track_weight} = $trackWeight;
            $weight *= $trackWeight;
        }
        if ($localSignals && $localSignals->{active}) {
            my $signals = $providerSignals
                ? Plugins::BlissMixerLab::GuidanceProviderAdapter::for_track(
                    $localSignals, $track
                )
                : Plugins::BlissMixerLab::LocalLibrarySignals::forTrack(
                    $localSignals, $track
                );
            for my $field (qw(playcount playcount_signal playcount_weight last_played added last_played_signal last_played_weight library_age_signal library_age_weight aggregate_guidance)) {
                $entry->{$field} = $signals->{$field}
                    if exists $signals->{$field};
            }
            $weight *= $signals->{combined_weight} || 1 unless $localSignals->{presentation_only};
        }
        return $weight;
    } : undef;

    my $result = Plugins::BlissMixer::CandidateSelection::selectCandidates(
        $trackObjs, $finalCount, $providerSignals ? 0 : $playCountInfluence, $lastfmArtists,
        $lastfmTarget, $random, $trackWeightCallback
    );
    my $entries = $result->{entries};
    if ($providerSignals && $localSignals) {
        for my $entry (@$entries) {
            my $signals = Plugins::BlissMixerLab::GuidanceProviderAdapter::for_track(
                $localSignals, $entry->{track},
            );
            for my $field (qw(playcount playcount_signal playcount_weight last_played added last_played_signal last_played_weight library_age_signal library_age_weight)) {
                $entry->{$field} = $signals->{$field}
                    if exists $signals->{$field};
            }
        }
    }
    my $selected = $result->{selected};
    my $poolSize = $result->{pool_size};
    my $trackMatchCount = scalar grep {
        ($_->{track_support} || 0) > 0
    } @$entries;

    if (main::DEBUGLOG && $providerSignals && $localSignals) {
        my $sourceLine = _guidanceSourceDebugLine($localSignals);
        $log->debug($sourceLine) if defined $sourceLine;
    }

    if (main::INFOLOG) {
        my $details = _candidateSelectionSummaryDetails(
            $entries, $result, $poolSize, $lastfmArtists,
            $artistInfluence, $lastfmTarget,
            $trackMatchCount, $trackGuidance,
            $playCountInfluence, $localSignals, $listenbrainzProfile, $genericProfiles,
        );
        for my $profile (@$genericProfiles) {
            next unless ref($profile) eq 'HASH' && ref($profile->{by_candidate}) eq 'HASH';
            next if $historyProfile && refaddr($profile) == refaddr($historyProfile);
            next if $profile->{similarity_report};
            my $id = $profile->{provider_id} || 'provider';
            $id =~ s/[^A-Za-z0-9._-]/_/g;
            push @$details, sprintf('%s=%d/%d (bounded-influence)',
                $id, scalar(keys %{$profile->{by_candidate}}), $poolSize);
        }
        my $suffix = @$details ? ', ' . join(', ', @$details) : '';
        $log->info(sprintf(
            'Candidate selection: strategy=%s, pool=%d, selecting=%d%s',
            $strategy, $poolSize, scalar(@$selected), $suffix,
        ));
        $log->info('Candidate refinements have no usable variation; keeping Bliss candidate order')
            unless $result->{reranked};
    }

    if (main::INFOLOG || main::DEBUGLOG) {
        my $selectionLines = _selectionLogLines(
            $selected, $poolSize, $playCountInfluence != 0,
            $localSignals && $localSignals->{last_played_influence},
            $localSignals && $localSignals->{library_age_influence},
        );

        for my $index (0 .. $#$selected) {
            my $entry = $selected->[$index];

            if (main::INFOLOG) {
                $log->info($selectionLines->[$index * 2]);
                $log->info($selectionLines->[$index * 2 + 1]);
            }

            if (main::DEBUGLOG) {
                if (ref($entry->{aggregate_guidance}) eq 'HASH') {
                    my @aggregate = map {
                        sprintf('%s=%+.3f', $_, $entry->{aggregate_guidance}->{$_}->{contribution})
                    } sort keys %{$entry->{aggregate_guidance}};
                    $log->debug('    Aggregate guidance contributions: ' . join(', ', @aggregate)) if @aggregate;
                }
                for my $generic (@{ref($entry->{generic_guidance}) eq 'ARRAY' ? $entry->{generic_guidance} : []}) {
                    next if $generic->{similarity_report};
                    my $id = $generic->{provider_id} || 'provider';
                    $id =~ s/[^A-Za-z0-9._-]/_/g;
                    my $metadata = $generic->{presentation};
                    my $translate = sub { Slim::Utils::Strings::string($_[0]) };
                    my @contributions = map {
                        my $channel = Plugins::BlissGuidance::Presentation::channel_label(
                            $metadata, $_->{channel} || 'channel', $translate);
                        my @explanations = grep { length $_ } map {
                            Plugins::BlissGuidance::Presentation::explanation($metadata, $_, $translate)
                        } @{ref($_->{explanations}) eq 'ARRAY' ? $_->{explanations} : []};
                        sprintf('%s=%+.3f%s', $channel, $_->{contribution},
                            @explanations ? ' (' . join('; ', @explanations) . ')' : '');
                    } @{$generic->{contributions} || []};
                    $log->debug(sprintf('    Guidance %s: %s; weight=%.3f',
                        $id, join(', ', @contributions), $generic->{weight}));
                }
                my $similarityWeight = $entry->{similarity_weight} || 1;
                my $playCountWeight = $entry->{playcount_weight} || 1;
                my $trackWeight = $entry->{track_weight} || 1;
                my $lastPlayedWeight = $entry->{last_played_weight} || 1;
                my $libraryAgeWeight = $entry->{library_age_weight} || 1;
                my $artistWeight = _lastfmArtistWeightForDiagnostics(
                    $entry, $artistInfluence
                );
                my $otherFactors = $similarityWeight * $playCountWeight
                    * $trackWeight * $lastPlayedWeight * $libraryAgeWeight
                    * ($entry->{listenbrainz_artist_weight} || 1)
                    * ($entry->{listenbrainz_track_weight} || 1);
                $otherFactors *= $_->{weight} for @{ref($entry->{generic_guidance}) eq 'ARRAY' ? $entry->{generic_guidance} : []};
                my $totalWeight = $entry->{weight} || 1;
                my $key = defined $entry->{key} ? $entry->{key} : 0;
                my $cutoff = @$selected && defined $selected->[-1]->{key}
                    ? $selected->[-1]->{key} : 0;

                my $candidateUrl = eval { $entry->{track}->url } || '';
                my @similarityBoosts;
                for my $report (@similarityReports) {
                    my $factors = Plugins::BlissMixerLab::GenericSimilarityPresentation::factors($report, $candidateUrl);
                    push @similarityBoosts, [$report->{source} . ' artist', $factors->{artist_weight}],
                        [$report->{source} . ' track', $factors->{track_weight}];
                }
                my @boosts = sort { $b->[1] <=> $a->[1] } (
                    ['playcount', $playCountWeight],
                    ['Last.fm artist', $artistWeight],
                    ['Last.fm track', $trackWeight],
                    ['ListenBrainz artist', $entry->{listenbrainz_artist_weight} || 1],
                    ['ListenBrainz track', $entry->{listenbrainz_track_weight} || 1],
                    ['last-played', $lastPlayedWeight],
                    ['library-age', $libraryAgeWeight],
                    @similarityBoosts,
                    (map { my $id = $_->{provider_id} || 'guidance'; $id =~ s/[^A-Za-z0-9._-]/_/g; [$id, $_->{weight}] }
                        grep { !$_->{similarity_report} }
                        @{ref($entry->{generic_guidance}) eq 'ARRAY' ? $entry->{generic_guidance} : []}),
                );
                my $dominantBoost = $boosts[0]->[1] > 1.000001
                    ? $boosts[0]->[0] : 'none';
                my $artistMode = $artistInfluence ? 'bounded-influence'
                    : ($lastfmTarget ? 'target-share' : 'disabled');
                my $diagnosticScoreLabel = $artistInfluence
                    ? 'final score'
                    : ($lastfmTarget
                        ? 'score before Last.fm artist share'
                        : 'combined score');
                my $diagnosticScore = $artistInfluence
                    ? $totalWeight : $otherFactors;

                my $providerFactors = '';
                my $listenbrainzActive = $listenbrainzProfile && $listenbrainzProfile->{artist};
                if ((!$listenbrainzActive && !@similarityReports) || $trackGuidance || $artistInfluence || $lastfmTarget) {
                    $providerFactors .= sprintf(', Last.fm-track=%.3f, Last.fm-artist=%.3f', $trackWeight, $artistWeight);
                }
                if ($listenbrainzActive) {
                    $providerFactors .= sprintf(', ListenBrainz-track=%.3f, ListenBrainz-artist=%.3f',
                        $entry->{listenbrainz_track_weight} || 1, $entry->{listenbrainz_artist_weight} || 1);
                }
                for my $report (@similarityReports) {
                    my $factors = Plugins::BlissMixerLab::GenericSimilarityPresentation::factors($report, $candidateUrl);
                    $providerFactors .= sprintf(', %s-track=%.3f, %s-artist=%.3f',
                        $report->{source}, $factors->{track_weight}, $report->{source}, $factors->{artist_weight});
                }
                $log->debug(sprintf(
                    '    Diagnostics: similarity=%.3f, playcount=%.3f%s, last-played=%.3f (signal=%s), library-age=%.3f (signal=%s) => %s=%.3f',
                    $similarityWeight, $playCountWeight, $providerFactors,
                    $lastPlayedWeight,
                    defined $entry->{last_played_signal}
                        ? sprintf('%.3f', $entry->{last_played_signal}) : 'n/a',
                    $libraryAgeWeight,
                    defined $entry->{library_age_signal}
                        ? sprintf('%.3f', $entry->{library_age_signal}) : 'n/a',
                    $diagnosticScoreLabel, $diagnosticScore,
                ));
                if ($result->{reranked}) {
                    if ($artistInfluence) {
                        $log->debug(sprintf(
                            '    Selection: dominant boost=%s; Last.fm artist mode=%s; Last.fm artist boost=%.3f => final score=%.3f; key=%.6f >= cutoff=%.6f',
                            $dominantBoost, $artistMode, $artistWeight, $totalWeight,
                            $key, $cutoff,
                        ));
                    } elsif ($lastfmTarget) {
                        $log->debug(sprintf(
                            '    Selection: dominant boost=%s; Last.fm artist mode=%s; score before Last.fm artist share=%.3f x Last.fm artist share multiplier=%.3f => final score=%.3f; key=%.6f >= cutoff=%.6f',
                            $dominantBoost, $artistMode, $otherFactors, $artistWeight,
                            $totalWeight, $key, $cutoff,
                        ));
                    } elsif ($listenbrainzActive || @similarityReports) {
                        $log->debug(sprintf(
                            '    Selection: dominant boost=%s; final score=%.3f; key=%.6f >= cutoff=%.6f',
                            $dominantBoost, $totalWeight, $key, $cutoff,
                        ));
                    } else {
                        $log->debug(sprintf(
                            '    Selection: dominant boost=%s; no Last.fm artist adjustment; final score=%.3f; key=%.6f >= cutoff=%.6f',
                            $dominantBoost, $totalWeight, $key, $cutoff,
                        ));
                    }
                } else {
                    $log->debug(
                        '    Selection: no effective reranking => kept Bliss candidate order'
                    );
                }
            }
        }
    }

    return [map { $_->{track}->url } @$selected];
}

sub _selectionLogLines {
    my ($selected, $poolSize, $showPlayCount, $showLastPlayed, $showAdded) = @_;
    my $rankWidth = length("$poolSize");
    my $tierWidth = 0;
    my $playCountWidth = 1;

    for my $entry (@{$selected || []}) {
        my $length = length(_selectionEvidenceTier($entry));
        $tierWidth = $length if $length > $tierWidth;
        my $playLength = length('' . ($entry->{playcount} || 0));
        $playCountWidth = $playLength if $playLength > $playCountWidth;
    }
    $tierWidth += 2;

    my @lines;
    for my $entry (@{$selected || []}) {
        my $tier = _selectionEvidenceTier($entry);
        my $padding = $tierWidth - length($tier);
        my $leftPadding = ' ' x int($padding / 2);
        my $rightPadding = ' ' x ($padding - int($padding / 2));
        my $playCount = $showPlayCount
            ? sprintf('playcount=%*d', $playCountWidth, $entry->{playcount} || 0)
            : '';
        my $added = $showAdded && defined $entry->{added}
            ? 'added=' . _selectionDate($entry->{added})
            : '';
        my $lastPlayed = '';
        if ($showLastPlayed) {
            my $lastPlayedValue = defined $entry->{last_played}
                ? _selectionDate($entry->{last_played})
                : (($entry->{playcount} || 0) == 0 ? 'never' : 'unknown');
            $lastPlayed = sprintf('last-played=%-10s', $lastPlayedValue);
        }
        my @metadata = (
            sprintf('similarity-rank %*d/%d', $rankWidth, $entry->{rank}, $poolSize),
            $leftPadding . $tier . $rightPadding,
        );
        push @metadata, $added if length $added;
        push @metadata, $lastPlayed if length $lastPlayed;
        push @metadata, $playCount if length $playCount;

        push @lines, sprintf(
            '  %s - %s',
            $entry->{track}->artistName, $entry->{track}->title,
        );
        push @lines, '    [ ' . join(' | ', @metadata) . ' ]';
    }
    return \@lines;
}

sub _selectionDate {
    my $epoch = int($_[0] || 0);
    return 'never' unless $epoch > 0;
    my @parts = localtime($epoch);
    return sprintf('%04d-%02d-%02d', $parts[5] + 1900, $parts[4] + 1, $parts[3]);
}

sub _selectionEvidenceTier {
    my $entry = shift;
    my $hasTrackMatch = ($entry->{track_support} || 0) > 0;
    my $listenbrainz = $entry->{listenbrainz_artist_match}
        ? ($entry->{listenbrainz_track_match} ? 'listenbrainz (a+t)' : 'listenbrainz (a)')
        : ($entry->{listenbrainz_track_match} ? 'listenbrainz (t)' : '');
    my $lastfm = $entry->{endorsed}
        ? ($hasTrackMatch ? 'last.fm (a+t)' : 'last.fm (a)')
        : ($hasTrackMatch ? 'last.fm (t)' : '');
    my $url = eval { $entry->{track}->url } || '';
    my @generic = map { Plugins::BlissMixerLab::GenericSimilarityPresentation::tier($_->{similarity_report}, $url) }
        grep { ref($_) eq 'HASH' && $_->{similarity_report} }
        @{ref($entry->{generic_guidance}) eq 'ARRAY' ? $entry->{generic_guidance} : []};
    return join(' + ', grep { length $_ } ($lastfm, $listenbrainz, @generic)) || 'bliss-only';
}

sub _lastfmTrackWeight {
    my ($support, $guidance) = @_;
    $support = 0 unless defined $support;
    $support = 0 if $support < 0;
    $support = 1 if $support > 1;
    $guidance = 0 unless defined $guidance;
    $guidance = 0 if $guidance < 0;
    $guidance = 100 if $guidance > 100;
    return exp(log(10) * ($guidance / 100) * $support);
}

sub prefName {
    my $class = shift;
    return lc($class->title);
}

sub title {
    my $class = shift;
    return 'BlissMixerLab';
}

sub _mixFailed {
    my ($client, $cb, $numSpot) = @_;

    if ($numSpot > 0 && exists $INC{'Plugins/Spotty/DontStopTheMusic.pm'}) {
        main::DEBUGLOG && $log->debug("Call through to Spotty");
        Plugins::Spotty::DontStopTheMusic::dontStopTheMusic($client, $cb);
    } elsif (exists $INC{'Plugins/LastMix/DontStopTheMusic.pm'}) {
        main::DEBUGLOG && $log->debug("Call through to LastMix");
        Plugins::LastMix::DontStopTheMusic::please($client, $cb);
    } else {
        main::DEBUGLOG && $log->debug("Return empty list");
        $cb->($client, []);
    }
}

sub _getPreviousTracks {
    my ($client, $count) = @_;
    main::DEBUGLOG && $log->debug("Get last " . $count . " tracks");
    return unless $client;

    $client = $client->master;

    my $tracks = ();
    if ($count>0) {
        for my $track (reverse @{ Slim::Player::Playlist::playList($client) } ) {
            if (!blessed $track) {
                $track = Slim::Schema->objectForUrl($track);
            }

            next unless blessed $track;

            push @$tracks, $track;
            if (scalar @$tracks >= $count) {
                return $tracks;
            }
        }
    }
    return $tracks;
}

sub _getMixData {
    my $seedTracks = shift;
    my $previousTracks = shift;
    my $trackCount = shift;
    my $shuffle = shift;
    my $filterGenres = shift;
    my $noRepArtOverride = shift;
    my $noRepAlbOverride = shift;
    my $candidateSnapshot = shift;
    my $candidateLibraryId = shift;
    my @tracks = ref $seedTracks ? @$seedTracks : ($seedTracks);
    my @previous = ref $previousTracks ? @$previousTracks : ($previousTracks);
    my @mix = ();
    my @track_paths = ();
    my @previous_paths = ();
    my $mediaDirs = Slim::Utils::Misc::getMediaDirs('audio');

    foreach my $track (@tracks) {
        push @track_paths, _trackToPath($mediaDirs, $track);
    }

    if ($previousTracks and scalar @previous > 0) {
        foreach my $track (@previous) {
            push @previous_paths, _trackToPath($mediaDirs, $track);
        }
    }

    my $filterXmas = 1;
    my $filterXmpsPref = $prefs->get('filter_xmas');
    if (defined $filterXmpsPref) {
        $filterXmas = int($filterXmpsPref);
    }
    my $effectiveFilterXmas = Plugins::BlissMixerLab::LibraryPolicy::effective_christmas_filter(
        $filterXmas, $candidateLibraryId, $labprefs->get('christmas_exception_libraries')
    );
    if ($filterXmas && !$effectiveFilterXmas) {
        $log->info('Christmas exclusion overridden for the selected DSTM virtual library');
    }
    $filterXmas = $effectiveFilterXmas;

    my $identitySnapshot = eval {
        Plugins::BlissMixerLab::RepeatIdentitySnapshot::prepare();
    };
    if ($@) {
        $log->warn('Could not prepare artist repeat identity snapshot: ' . $@);
        $identitySnapshot = undef;
    }
    my $artistRepeatMode = $labprefs->get('artist_repeat_mode') || 'shared_artist';
    $artistRepeatMode = 'shared_artist'
        unless $artistRepeatMode =~ /^(?:shared_artist|primary_artist|exact_bliss_credit)$/;

    my $jsonData = to_json({
                        count       => int($trackCount),
                        filtergenre => int($filterGenres),
                        filterxmas  => $filterXmas,
                        min         => int($prefs->get('min_duration') || 0),
                        max         => int($prefs->get('max_duration') || 0),
                        maxbpmdiff  => int($prefs->get('max_bpm_diff') || 0),
                        tracks      => [@track_paths],
                        previous    => [@previous_paths],
                        shuffle     => int($shuffle),
                        norepart    => int($noRepArtOverride // $prefs->get('no_repeat_artist')),
                        norepalb    => int($noRepAlbOverride // $prefs->get('no_repeat_album')),
                        artist_repeat_mode => $artistRepeatMode,
                        defined $candidateSnapshot
                            ? (candidate_library_snapshot => $candidateSnapshot->filename) : (),
                        defined $identitySnapshot
                            ? (artist_identity_snapshot => $identitySnapshot) : (),
                        forest      => int($prefs->get('use_forest') || 0),
                        adaptiveweights => int($prefs->get('use_adaptive_weights') || 0),
                        learnedblend => int($labprefs->get('learned_blend') // 50),
                        genregroups => _genreGroups(),
                        allgenres   => int($prefs->get('match_all_genres') || 0),
                        main::DEBUGLOG ? (debug => 1) : ()
                    });
    main::DEBUGLOG && $log->debug("Request $jsonData");
    return $jsonData;
}

sub _getListData {
    my ($seedTrack, $trackCount, $filterGenres, $byArtist) = @_;
    my $mediaDirs = Slim::Utils::Misc::getMediaDirs('audio');

    my $filterXmas = 1;
    my $filterXmasPref = $prefs->get('filter_xmas');
    $filterXmas = int($filterXmasPref) if defined $filterXmasPref;

    my $jsonData = to_json({
        count => int($trackCount),
        filtergenre => int($filterGenres),
        filterxmas => $filterXmas,
        min => int($prefs->get('min_duration') || 0),
        max => int($prefs->get('max_duration') || 0),
        maxbpmdiff => int($prefs->get('max_bpm_diff') || 0),
        track => _trackToPath($mediaDirs, $seedTrack),
        genregroups => _genreGroups(),
        allgenres => int($prefs->get('match_all_genres') || 0),
        byartist => int($byArtist),
        adaptiveweights => int($prefs->get('use_adaptive_weights') || 0),
        learnedblend => int($labprefs->get('learned_blend') // 50),
    });

    main::DEBUGLOG && $log->debug("Request $jsonData");
    return $jsonData;
}

sub _buildComparisonJson {
    my ($seedTracks, $previousTracks, $trackCount, $filterGenres, $forest, $adaptiveweights, $learnedblend) = @_;
    my @tracks = ref $seedTracks ? @$seedTracks : ($seedTracks);
    my @track_paths = ();
    my @previous_paths = ();
    my $mediaDirs = Slim::Utils::Misc::getMediaDirs('audio');

    foreach my $track (@tracks) {
        push @track_paths, _trackToPath($mediaDirs, $track);
    }

    if ($previousTracks and ref $previousTracks eq 'ARRAY' and scalar @$previousTracks > 0) {
        foreach my $track (@$previousTracks) {
            push @previous_paths, _trackToPath($mediaDirs, $track);
        }
    }

    my $filterXmas = 1;
    my $filterXmpsPref = $prefs->get('filter_xmas');
    if (defined $filterXmpsPref) {
        $filterXmas = int($filterXmpsPref);
    }

    return to_json({
                        count       => int($trackCount),
                        filtergenre => int($filterGenres),
                        filterxmas  => $filterXmas,
                        min         => int($prefs->get('min_duration') || 0),
                        max         => int($prefs->get('max_duration') || 0),
                        maxbpmdiff  => int($prefs->get('max_bpm_diff') || 0),
                        tracks      => [@track_paths],
                        previous    => [@previous_paths],
                        shuffle     => 1,
                        norepart    => int($prefs->get('no_repeat_artist')),
                        norepalb    => int($prefs->get('no_repeat_album')),
                        forest      => int($forest),
                        adaptiveweights => int($adaptiveweights),
                        learnedblend => int($learnedblend // 0),
                        genregroups => _genreGroups(),
                        allgenres   => int($prefs->get('match_all_genres') || 0),
                    });
}

# Fire comparison requests sequentially (each waits for the previous to finish)
sub _fireComparisonQueue {
    my $queue = shift;
    return unless @$queue;

    my $entry = shift @$queue;
    my ($url, $strategyName, $jsonData) = @$entry;

    Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $response = shift;
            my @songs = split(/\n/, $response->content);
            $log->debug("Mixing strategy \"${strategyName}\" would have chosen:");
            my $mediaDirs = Slim::Utils::Misc::getMediaDirs('audio');
            foreach my $song (@songs) {
                my $trackObj = _pathToTrack($mediaDirs, $song);
                if (blessed $trackObj) {
                    $log->debug("  " . $trackObj->path);
                }
            }
            # Fire next comparison in queue
            _fireComparisonQueue($queue);
        },
        sub {
            my $response = shift;
            $log->debug("Comparison request for \"${strategyName}\" failed: " . $response->error);
            # Continue with next even on failure
            _fireComparisonQueue($queue);
        }
    )->post($url, 'Content-Type' => 'application/json;charset=utf-8', $jsonData);
}

my $genreGroups = [];
my $genreGroupsTs = 0;
my $useTrackGenreTs = 0;

sub _genreGroups {
    # Check to see if config has changed, saves having to read and process each time
    my $ggTs = $prefs->get('_ts_genre_groups');
    my $utgTs = $prefs->get('_ts_use_track_genre');
    if ($ggTs==$genreGroupsTs && $utgTs==$useTrackGenreTs) {
        return $genreGroups;
    }
    $genreGroupsTs = $ggTs;
    $useTrackGenreTs = $utgTs;

    $genreGroups = [];
    my %genresInGroups=();
    my $ggpref = $prefs->get('genre_groups');
    if ($ggpref) {
        my @lines = split(/\n/, $ggpref);
        foreach my $line (@lines) {
            my @genreGroup = split(/\;/, $line);
            my $grp = ();
            foreach my $genre (@genreGroup) {
                # left trim
                $genre=~ s/^\s+//;
                # right trim
                $genre=~ s/\s+$//;
                if (length $genre > 0) {
                    push(@$grp, $genre);
                    $genresInGroups{$genre}=1;
                }
            }
            if (scalar $grp > 0) {
                push(@$genreGroups, $grp);
            }
        }
    }
    if ($prefs->get('use_track_genre')) {
        my $request = Slim::Control::Request::executeRequest(undef, ["genres", 0, 5000] );
        foreach my $genre ( @{ $request->getResult('genres_loop') || [] } ) {
            my $name = $genre->{genre};
            if ($name && (not exists($genresInGroups{$name}))) {
                $genresInGroups{$name}=1;
                my $grp = ();
                push(@$grp, $name);
                push(@$genreGroups, $grp);
            }
        }
    }
    return $genreGroups;
}

1;

__END__
