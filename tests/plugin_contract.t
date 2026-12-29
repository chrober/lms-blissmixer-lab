use strict;
use warnings;
use FindBin;
use File::Spec;
use File::Temp qw(tempdir);
use Test::More;
use JSON::PP ();

BEGIN {
    # Source checkouts keep plugin modules directly below the repository root,
    # while LMS loads them through the Plugins:: namespace. Make the contract
    # test use the same namespace without requiring an installed copy.
    my $source_root = "$FindBin::Bin/..";
    unshift @INC, sub {
        my (undef, $filename) = @_;
        return unless $filename =~ m{^Plugins/(.+)$};
        my $relative = $1;
        my $path = $filename =~ m{^Plugins/BlissGuidance/}
            ? "$source_root/BlissMixerLab/Plugins/$relative"
            : "$source_root/$relative";
        open my $fh, '<', $path or return;
        return $fh;
    };

    package main;
    sub INFOLOG () { 0 }
    sub DEBUGLOG () { $TestLog::DEBUG_ENABLED || 0 }
    sub WEBUI () { 0 }
    sub ISWINDOWS () { 0 }
    sub ISMAC () { 0 }
    sub STATISTICS () { 1 }

    package TestPrefs;
    our %values = (
        'plugin.blissmixer' => {
            mixer_port => 12000,
            weight_tempo => 4,
            weight_timbre => 30,
            weight_loudness => 9,
            weight_chroma => 57,
            _ts_genre_groups => 1,
            _ts_use_track_genre => 1,
            genre_groups => " Rock ; Hard Rock \n Jazz* ; \n ; Ambient ",
            use_track_genre => 0,
            use_adaptive_weights => 1,
            num_seed_tracks => 3,
            filter_xmas => 1,
            filter_genres => 1,
            min_duration => 30,
            max_duration => 600,
            max_bpm_diff => 20,
            match_all_genres => 0,
            lastfm_weighting_weight => 25,
            playcount_influence => -40,
        },
        'plugin.blissmixerlab' => {
            learned_blend => 50,
            artist_repeat_mode => 'shared_artist',
            last_played_influence => 0,
            last_played_horizon_days => 180,
            library_age_influence => 0,
            library_age_horizon_days => 365,
            guidance_provider_state => {
                schema_version => 1,
                providers => {},
            },
        },
        'server' => {
            cachedir => '/tmp',
        },
    );
    sub get { return $values{$_[0]->{name}}{$_[1]} }
    sub init { return }
    sub setChange { return }

    package Slim::Utils::Prefs;
    sub preferences { return bless {name => $_[0]}, 'TestPrefs' }
    sub dir { return '/tmp' }
    sub import {
        no strict 'refs';
        *{caller() . '::preferences'} = \&preferences;
    }
    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;

    package TestLog;
    our ($DEBUG_ENABLED, @DEBUG_LINES);
    sub warn { return }
    sub info { return }
    sub debug { push @DEBUG_LINES, $_[1] }
    sub error { return }
    sub is_info { return 0 }
    sub is_debug { return 0 }

    package Slim::Utils::Log;
    sub addLogCategory { return bless {}, 'TestLog' }
    sub logger { return bless {}, 'TestLog' }
    $INC{'Slim/Utils/Log.pm'} = __FILE__;

    package Slim::Utils::Misc;
    sub addFindBinPaths { return }
    sub findbin { return undef }
    sub getMediaDirs { return ['/music'] }
    $INC{'Slim/Utils/Misc.pm'} = __FILE__;

    package Slim::Utils::OSDetect;
    sub dirsFor { return '/tmp' }
    $INC{'Slim/Utils/OSDetect.pm'} = __FILE__;

    package Slim::Utils::PluginManager;
    our $manifest;
    our $dstm_enabled = 1;
    our @enabled;
    sub dataForPlugin { return $manifest }
    sub isEnabled { return $dstm_enabled }
    sub enabledPlugins { return @enabled }
    $INC{'Slim/Utils/PluginManager.pm'} = __FILE__;

    package Slim::Utils::Versions;
    sub compareVersions {
        my ($class, $left, $right) = @_;
        my @left = split /\./, $left;
        my @right = split /\./, $right;
        my $last = @left > @right ? $#left : $#right;
        for my $index (0 .. $last) {
            my $comparison = ($left[$index] || 0) <=> ($right[$index] || 0);
            return $comparison if $comparison;
        }
        return 0;
    }
    $INC{'Slim/Utils/Versions.pm'} = __FILE__;

    package Slim::Utils::Strings;
    sub cstring { return $_[1] }
    sub import {
        no strict 'refs';
        *{caller() . '::cstring'} = \&cstring;
    }
    $INC{'Slim/Utils/Strings.pm'} = __FILE__;

    package Slim::Utils::Unicode;
    sub utf8decode_locale { return $_[0] }
    $INC{'Slim/Utils/Unicode.pm'} = __FILE__;

    package LWP::UserAgent;
    sub new { return bless {}, $_[0] }
    sub timeout { return }
    $INC{'LWP/UserAgent.pm'} = __FILE__;

    package Proc::Background;
    sub new { return bless {}, $_[0] }
    sub alive { return 0 }
    sub die { return }
    $INC{'Proc/Background.pm'} = __FILE__;

    package JSON::XS::VersionOneAndTwo;
    sub import {
        no strict 'refs';
        my $caller = caller();
        *{"${caller}::to_json"} = sub { JSON::PP::encode_json($_[0]) };
        *{"${caller}::from_json"} = sub { JSON::PP::decode_json($_[0]) };
    }
    $INC{'JSON/XS/VersionOneAndTwo.pm'} = __FILE__;

    package Plugins::BlissMixer::CandidateSelection;
    our @calls;
    sub candidatePoolMultiplier {
        my ($lastfm, $playcount) = @_;
        return 10 if $lastfm || $playcount;
        return 1;
    }
    sub selectCandidates {
        my ($tracks, $finalCount, $playcount, $artists, $target, $random,
            $extraWeight) = @_;
        push @calls, [@_];
        my @entries;
        my $unknown = 0;
        for my $index (0 .. $#$tracks) {
            my $track = $tracks->[$index];
            my $raw = $track->playcount;
            $unknown++ unless defined $raw;
            my $artist = lc($track->artistName || '');
            $artist =~ s/^\s+|\s+$//g;
            my $entry = {
                track => $track,
                rank => $index + 1,
                playcount => defined $raw ? $raw : 0,
                endorsed => $artists && $artists->{$artist} ? 1 : 0,
                similarity_weight => 1,
                playcount_weight => 1,
                lastfm_weight => 1,
            };
            my $weight = $extraWeight ? $extraWeight->($track, $entry) : 1;
            $entry->{weight} = $weight;
            push @entries, $entry;
        }
        my @selected = sort {
            $b->{weight} <=> $a->{weight} || $a->{rank} <=> $b->{rank}
        } @entries;
        splice(@selected, $finalCount) if @selected > $finalCount;
        return {
            entries => \@entries,
            selected => \@selected,
            pool_size => scalar(@entries),
            reranked => scalar(grep { $_->{weight} != 1 } @entries) ? 1 : 0,
            effective_playcount_influence => $playcount,
            unknown_playcounts => $unknown,
            endorsed_count => scalar(grep { $_->{endorsed} } @entries),
        };
    }
    $INC{'Plugins/BlissMixer/CandidateSelection.pm'} = __FILE__;

    package Plugins::BlissMixer::Plugin;
    sub _lastfmNormalizeArtist {
        my $artist = shift;
        my $normalized = lc($artist || '');
        $normalized =~ s/^\s+|\s+$//g;
        return $normalized;
    }
    sub _fetchSimilarArtistsForSeeds {
        my ($seedInfo, $resultHash, $cb, $stats) = @_;
        $cb->(0, $stats || {succeeded => 1, failed => 0});
    }

    package Plugins::LastFmGuidance::Plugin;
    our $source = 'lastmix';
    our $api_key = 'test-secret';
    our @log_events;
    sub guidance_provider_descriptor_v1 {
        return {
            protocol_version => 1,
            provider_id => 'lastfm',
            display_name => 'Bliss Guidance: Last.fm',
            settings_uri => 'plugins/LastFmGuidance/settings/lastfmguidance.html',
            capabilities => [qw(lastfm_similarity)],
            scopes => [qw(global_candidate edge_candidate)],
            settings_schema_version => 1,
            controls => [
                { key => 'source', type => 'enum', values => [qw(lastmix api_key)], factory_default => 'lastmix', host_overridable => 0 },
                { key => 'lastfm_track_influence', type => 'integer', minimum => 0, maximum => 100, factory_default => 25, host_overridable => 1 },
                { key => 'lastfm_artist_mode', type => 'enum', values => [qw(target_share bounded_influence)], factory_default => 'target_share', host_overridable => 1 },
                { key => 'lastfm_artist_level', type => 'integer', minimum => 0, maximum => 100, factory_default => 75, host_overridable => 1 },
            ],
            native_spi => {
                provider_id => 'lastfm-guidance', spi_version => 2,
                protocol => 'bliss-guidance-jsonl-v2',
                channels => { similar_track => 'lastfm_track', similar_artist => 'lastfm_artist' },
                artifact_kinds => [], resource_kinds => [],
            },
        };
    }
    sub guidance_provider_defaults_v1 {
        return {
            source => $source, lastfm_track_influence => 25,
            lastfm_artist_mode => 'target_share', lastfm_artist_level => 75,
            settings_revision => 1,
        };
    }
    sub guidance_provider_status_v1 { return { available => 1 } }
    sub guidance_provider_process_environment_v1 {
        return $source eq 'api_key'
            ? { BLISS_GUIDANCE_LASTFM_API_KEY => $api_key } : {};
    }
    sub guidance_provider_native_spi_config_v1 {
        my ($class, $effective, $trusted) = @_;
        return {
            id => 'lastfm-guidance', program => '/trusted/provider',
            options => {
                acquisition_mode => $source eq 'api_key' ? 'direct' : 'artifact',
            },
            artifacts => [], resources => [], timeout_ms => 5000,
        };
    }
    sub guidance_provider_log_events_v1 {
        my ($class, $events, $context) = @_;
        @log_events = (@$events, $context);
        return 1;
    }

    package Plugins::BlissMixerLab::Settings;
    sub new { return bless {}, $_[0] }
    $INC{'Plugins/BlissMixerLab/Settings.pm'} = __FILE__;

    package Plugins::BlissMixerLab::Survey;
    our $matrix_path;
    sub init { return }
    sub shutdown { return }
    sub cliCommand { return }
    sub matrixPath { return $matrix_path }
    $INC{'Plugins/BlissMixerLab/Survey.pm'} = __FILE__;

    package Slim::Plugin::DontStopTheMusic::Plugin;
    our @registered;
    sub registerHandler { push @registered, [$_[1], $_[2]] }
    sub unregisterHandler { return }
    sub getHandler { return $registered[0][1] }
    sub dontStopTheMusic { }
    $INC{'Slim/Plugin/DontStopTheMusic/Plugin.pm'} = __FILE__;

    package Slim::Player::Playlist;
    our @tracks;
    sub playList { return \@tracks }
    $INC{'Slim/Player/Playlist.pm'} = __FILE__;

    package TestTrack;
    sub new {
        my ($class, $url, $playcount, $artist, $title, $mbid) = @_;
        return bless {
            url => $url,
            playcount => $playcount,
            artist => $artist || 'Artist',
            title => $title || $url,
            mbid => $mbid,
        }, $class;
    }
    sub url { return $_[0]->{url} }
    sub urlmd5 { require Digest::MD5; return Digest::MD5::md5_hex($_[0]->{url}) }
    sub playcount { return $_[0]->{playcount} }
    sub artistName { return $_[0]->{artist} }
    sub title { return $_[0]->{title} }
    sub musicbrainz_id { return $_[0]->{mbid} }
    sub id { return $_[0]->{id} // 42 }
    sub path { return $_[0]->{path} // ('/music/' . $_[0]->{url}) }
    sub tracknum { return 0 }

    package TestRequest;
    sub new { return bless {params => $_[1] || {}}, $_[0] }
    sub getParam { return $_[0]->{params}{$_[1]} }
}

use lib "$FindBin::Bin/..";
require Plugins::BlissMixerLab::Plugin;

{
    my $format = Plugins::BlissMixerLab::Plugin->can('_candidateTimingLogMessage');
    ok($format, 'candidate snapshot stage timings have a separate debug message');
    if ($format) {
        is($format->('{"snapshot_read_ms":12,"resolve_ids_ms":34}'),
            'Candidate library timing: snapshot read and parse=12ms, resolve track IDs=34ms',
            'reports both snapshot stages without altering the existing response message');
        ok(!defined $format->('not json'), 'ignores malformed timing headers');
        ok(!defined $format->('{"snapshot_read_ms":12}'), 'ignores incomplete timing headers');
    }
}

is_deeply(
    [Plugins::BlissMixerLab::Plugin::_linuxBinaryDirectories('aarch64-linux-gnu')],
    ['aarch64-linux'],
    'ARM64 hosts register only the ARM64 Lab binary directory',
);
is_deeply(
    [Plugins::BlissMixerLab::Plugin::_linuxBinaryDirectories('x86_64-linux-thread-multi')],
    ['x86_64-linux'],
    'x86_64 hosts register only the x86_64 Lab binary directory',
);
is_deeply(
    [Plugins::BlissMixerLab::Plugin::_linuxBinaryDirectories('armv7l')],
    ['armhf-linux'],
    '32-bit ARM hosts register only the ARMHF Lab binary directory',
);
is_deeply(
    [Plugins::BlissMixerLab::Plugin::_linuxBinaryDirectories('linux-gnueabihf-thread-multi')],
    ['armhf-linux'],
    'GNU EABI hard-float Perl builds register only the ARMHF Lab binary directory',
);
is_deeply(
    [Plugins::BlissMixerLab::Plugin::_linuxBinaryDirectories('riscv64')],
    [],
    'unknown Linux architectures never fall back to a foreign Lab binary',
);

$Slim::Utils::PluginManager::manifest = undef;
ok(!Plugins::BlissMixerLab::Plugin::_upstreamCompatible(),
    'missing upstream BlissMixer is rejected');

$Slim::Utils::PluginManager::manifest = {version => '0.9.9'};
ok(!Plugins::BlissMixerLab::Plugin::_upstreamCompatible(),
    'older upstream BlissMixer is rejected');

$Slim::Utils::PluginManager::manifest = {version => '0.10.0'};
ok(Plugins::BlissMixerLab::Plugin::_upstreamCompatible(),
    'minimum supported upstream BlissMixer is accepted');

@Slim::Plugin::DontStopTheMusic::Plugin::registered = ();
Plugins::BlissMixerLab::Plugin->postinitPlugin();
is(scalar @Slim::Plugin::DontStopTheMusic::Plugin::registered, 1,
    'one sidecar DSTM provider is registered');
is($Slim::Plugin::DontStopTheMusic::Plugin::registered[0][0], 'BLISSMIXERLAB_DSTM',
    'the sidecar uses its distinct DSTM provider id');
is(ref $Slim::Plugin::DontStopTheMusic::Plugin::registered[0][1], 'CODE',
    'the sidecar DSTM provider has a callback');

{
    package TestDstmClient;
    sub new { bless {data => {DontStopTheMusic => {active => 1, playlist => {}}, BlissMixerLab => {active => 7}}}, shift }
    sub id { return $_[0]->{id} || 'test-player' }
    sub _pluginData { $_[0]->{data} }
    sub pluginData {
        my ($self, $key, @value) = @_;
        my ($namespace) = caller =~ /^(?:Slim::Plugin|Plugins)::(\w+)/;
        return $self->{data} unless $namespace;
        $self->{data}{$namespace}{$key} = $value[0] if @value;
        return $self->{data}{$namespace}{$key};
    }
}
SKIP: {
    my $endpoint = $ENV{BLISS_LAB_V3_FIXTURE_URL};
    my $binary = $ENV{BLISS_LAB_V3_LIBRARY_SIGNALS};
    my $provider_root = $ENV{BLISS_LAB_V3_LIBRARY_SIGNALS_LYRION};
    my $persist = $ENV{BLISS_LAB_V3_PERSIST_DB};
    skip 'set the real mixer, Library Signals provider and synthetic persist database', 10
        unless $endpoint && $binary && $provider_root && $persist;
    require HTTP::Tiny;
    require "$provider_root/LibrarySignals/Provider.pm";
    my $descriptor = Plugins::LibrarySignals::Provider::guidance_provider_descriptor_v1();
    my $cache_dir = tempdir(CLEANUP=>1);
    no warnings 'redefine';
    local *Plugins::LibrarySignals::Provider::_job_artifact_root = sub { $cache_dir };
    local *Plugins::LibrarySignals::Provider::guidance_provider_status_v1 = sub {
        {available=>1, program=>$binary, persist_db=>$persist, alternative_play_count_available=>0};
    };
    my $artifact_path;
    local *TestRealLibrarySignals::guidance_provider_acquire_artifacts_v1 = sub {
        my ($class, $policy, $context, $done) = @_;
        Plugins::LibrarySignals::Provider::guidance_provider_acquire_artifacts_v1($policy, $context, sub {
            my $result = shift;
            $artifact_path = $result->{artifacts}[0]{path} if @{$result->{artifacts} || []};
            $done->($result);
        });
    };
    local *TestRealLibrarySignals::guidance_provider_native_spi_config_v1 = sub {
        shift; Plugins::LibrarySignals::Provider::guidance_provider_native_spi_config_v1(@_);
    };
    my $provider = {provider_id=>'library-signals', module=>'TestRealLibrarySignals', available=>1, descriptor=>$descriptor};
    local *Plugins::BlissGuidance::Discovery::discover = sub { {providers=>[$provider]} };
    local *Plugins::BlissGuidance::Policy::resolve = sub { {valid=>1, enabled=>1, effective=>{
        playcount_influence=>-80, last_played_influence=>-40, library_age_influence=>30}} };
    local $TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state} = {
        schema_version=>1, providers=>{'library-signals'=>{enabled=>1}}};
    my $contexts = Plugins::BlissMixerLab::Plugin::_genericGuidanceContexts();
    is(scalar(@$contexts), 1, 'real Library Signals descriptor enters generic provider discovery');
    ok(Plugins::BlissMixerLab::Plugin::_genericContainsProvider($contexts, $provider),
        'real Library Signals generic scoring replaces its legacy adapter');
    my @candidates = (TestTrack->new('unmatched',12,'Artist','Unmatched'),
        TestTrack->new('track-match',1,'Artist','Matched'));
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    my ($native_result, $existed_during_read);
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        my ($port, $config, $request, $effective, $source, $done) = @_;
        $existed_during_read = -f $artifact_path;
        my $wire = Plugins::BlissMixerLab::Plugin::_guidanceHostPayload($config, $request, $effective, $source);
        my $response = HTTP::Tiny->new(timeout=>15, no_proxy=>['127.0.0.1'])->post($endpoint, {
            headers=>{'content-type'=>'application/json'}, content=>JSON::XS->new->encode($wire),
        });
        $native_result = $response->{success} ? eval { JSON::PP::decode_json($response->{content}) } : undef;
        $done->($native_result || {valid=>0});
    };
    my $profiles;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, $contexts, [], \@candidates,
        {bounded_signal_families_v1=>1}, sub { 1 }, sub { $profiles = shift });
    my $entry = $profiles && @$profiles ? $profiles->[0]{by_candidate}{'track-match'} : undef;
    ok($entry && $entry->{weight} > 1, 'real Library Signals affects generic selection from the frozen cohort');
    my ($count) = $entry ? grep { $_->{channel} eq 'playcount' } @{$entry->{contributions}} : ();
    is($count && $count->{observation}{playcount}, 1, 'raw play-count survives generic scoring for diagnostics');
    my ($native_candidate) = $native_result && ref($native_result->{selection_trace}{candidates}) eq 'ARRAY'
        ? grep { $_->{candidate_id} eq 'track-match' } @{$native_result->{selection_trace}{candidates}} : ();
    my $native_sum = 0;
    if ($native_candidate) { $native_sum += $_->{contribution} for @{$native_candidate->{guidance} || []} }
    cmp_ok(abs(($entry->{weight} || 0) - 10 ** $native_sum), '<', 1e-8,
        'generic family weighting agrees with the native selection trace');
    my $legacy = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_native_result(
        \@candidates, {playcount_influence=>-80, last_played_influence=>-40, library_age_influence=>30},
        $native_result, int(time()));
    cmp_ok(abs(($entry->{weight} || 0) - ($legacy->{by_url}{'track-match'}{combined_weight} || 0)), '<', 1e-8,
        'generic Library Signals weight matches the existing Lab adapter');
    is($legacy->{by_url}{'track-match'}{added}, 1790000000, 'legacy presentation retains the original added date');
    my $history = $profiles && @$profiles ? $profiles->[0]{history_report} : undef;
    is($history && $history->{by_url}{'track-match'}{playcount}, 1,
        'provider-owned history presentation maps the real native observation');
    ok($existed_during_read, 'identity artifact remains available during the native read');
    ok($artifact_path && !-e $artifact_path, 'identity artifact is released after native reader completion');
}
{
    no warnings qw(redefine once);
    my $library = 'christmas';
    my ($unavailable, @results) = (0);
    my $client = TestDstmClient->new;
    local $INC{'Slim/Music/VirtualLibraries.pm'} = __FILE__;
    local *Slim::Music::VirtualLibraries::getLibraryIdForClient = sub { $library };
    local *Plugins::BlissMixerLab::Plugin::_refreshMixerDatabase = sub {};
    local *Plugins::BlissMixerLab::Plugin::_weightParam = sub { '' };
    local *Plugins::BlissMixerLab::Plugin::_stopMixer = sub {};
    local *Plugins::BlissMixerLab::Plugin::_mixerNotAvailable = sub { $unavailable++ };
    my $cb = sub { push @results, [@_] };
    Plugins::BlissMixerLab::Plugin::_dstmMix($client, $cb, 0, 100000);
    is($unavailable, 0, 'DSTM blocks unavailable-mixer fallback with a virtual library');
    is_deeply($results[-1], [$client, []], 'DSTM completes the restricted unavailable-mixer request');
    $library = '';
    Plugins::BlissMixerLab::Plugin::_dstmMix($client, $cb, 0, 100000);
    is($unavailable, 1, 'DSTM retains unavailable-mixer fallback without a virtual library');
}
{
    no warnings 'redefine';
    my $handler = $Slim::Plugin::DontStopTheMusic::Plugin::registered[0][1];
    my $result;
    local *Plugins::BlissMixerLab::Plugin::_dstmMix = sub { $_[1]->($_[0], $result) };
    local *Slim::Plugin::DontStopTheMusic::Plugin::deDupePlaylist = sub {
        my ($class, $client, $tracks) = @_;
        return [] unless $tracks;
        return [grep { $_ ne 'already-queued' } @$tracks];
    };
    my $client = TestDstmClient->new;
    my @delivered;
    my $lms_callback = sub { push @delivered, $_[1] };
    $result = [];
    $handler->($client, $lms_callback);
    is(scalar @delivered, 0, 'empty Lab result cannot trigger LMS Random Play fallback');
    is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'empty result releases the DSTM active flag');
    is($client->_pluginData->{BlissMixerLab}{active}, 7, 'empty result leaves Lab namespace untouched');
    $client->_pluginData->{DontStopTheMusic}{active} = 1;
    $result = ['already-queued'];
    $handler->($client, $lms_callback);
    is(scalar @delivered, 0, 'duplicate-only result cannot trigger Random Play fallback');
    is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'duplicate-only result releases the DSTM active flag');
    $result = ['new-track'];
    $handler->($client, $lms_callback);
    is_deeply($delivered[0], ['new-track'], 'valid new tracks reach the LMS callback');
}

{
    no warnings 'redefine';
    my $handler = $Slim::Plugin::DontStopTheMusic::Plugin::registered[0][1];
    my ($pending, $starts, @delivered);
    local *Plugins::BlissMixerLab::Plugin::_dstmMix = sub { $starts++; $pending = $_[1] };
    local *Slim::Plugin::DontStopTheMusic::Plugin::deDupePlaylist = sub { $_[2] };
    local *Slim::Utils::Timers::setTimer = sub {};
    my $client = TestDstmClient->new;
    @Slim::Player::Playlist::tracks = ('original');
    $handler->($client, sub { push @delivered, $_[1] });
    Plugins::BlissMixerLab::Plugin::_holdQueueTransfer($client, 'transfer-one');
    $pending->($client, ['during-transfer']);
    is(scalar @delivered, 0, 'an in-flight DSTM result is discarded while a transfer is held');
    $client->_pluginData->{DontStopTheMusic}{active} = 1;
    $handler->($client, sub { push @delivered, $_[1] });
    is($starts, 1, 'a transfer hold prevents a new DSTM calculation');
    is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'held DSTM releases its active guard');
    Plugins::BlissMixerLab::Plugin::_releaseQueueTransfer($client, 'transfer-one');
    $handler->($client, sub { push @delivered, $_[1] });
    is($starts, 2, 'DSTM can start again after the transfer is released');
}

{
    no warnings qw(redefine once);
    my $handler = $Slim::Plugin::DontStopTheMusic::Plugin::registered[0][1];
    my ($library, $pending, @delivered, @timers) = ('christmas');
    my $client = TestDstmClient->new;
    $client->{id} = 'fallback-test-player';
    @Slim::Player::Playlist::tracks = ('bandcamp-stream');
    local $INC{'Plugins/LastMix/DontStopTheMusic.pm'} = __FILE__;
    local *Slim::Utils::PluginManager::isEnabled = sub { 1 };
    local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id = sub { $library };
    local *Plugins::BlissMixerLab::Plugin::_dstmMix = sub { $_[1]->($_[0], [], 'no_candidates') };
    local *Slim::Plugin::DontStopTheMusic::Plugin::deDupePlaylist = sub { $_[2] };
    local *Slim::Utils::Timers::setTimer = sub { push @timers, [@_] };
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::LastMix::DontStopTheMusic::currentLibraryViewOnlyPlease = sub { $pending = $_[1] };
    local *Plugins::BlissMixerLab::Plugin::_validateLastMixCandidates = sub {
        my ($tracks, $scope) = @_;
        return [grep { $_ eq 'in-library' && $scope eq 'christmas' } @$tracks];
    };
    $handler->($client, sub { push @delivered, $_[1] });
    ok($pending, 'an empty Bliss mix starts LastMix current-library fallback');
    if ($pending) {
        $pending->($client, ['in-library', 'outside-library']);
        is_deeply($delivered[0], ['in-library'], 'only validated fallback candidates reach DSTM');
        $pending->($client, ['in-library']);
        is(scalar @delivered, 1, 'a duplicate fallback callback cannot add tracks twice');
    } else {
        fail('only validated fallback candidates reach DSTM');
        fail('a duplicate fallback callback cannot add tracks twice');
    }
    $pending = undef; @delivered = (); @timers = ();
    $client->_pluginData->{DontStopTheMusic}{active} = 1;
    $handler->($client, sub { push @delivered, $_[1] });
    if ($pending) {
        $library = 'jazz';
        $pending->($client, ['in-library']);
        is(scalar @delivered, 0, 'a changed library prevents stale fallback results from being added');
        is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'a stale fallback releases the DSTM guard');
    } else {
        fail('a changed library prevents stale fallback results from being added');
        fail('a stale fallback releases the DSTM guard');
    }
    $library = 'christmas'; $pending = undef; @delivered = ();
    $client->_pluginData->{DontStopTheMusic}{active} = 1;
    $handler->($client, sub { push @delivered, $_[1] });
    if ($pending) {
        @Slim::Player::Playlist::tracks = ('changed-during-lastmix');
        $pending->($client, ['in-library']);
        is(scalar @delivered, 0, 'a changed queue prevents stale fallback results from being added');
        is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'a stale fallback queue releases the DSTM guard');
        @Slim::Player::Playlist::tracks = ('bandcamp-stream');
    } else {
        fail('a changed queue prevents stale fallback results from being added');
        fail('a stale fallback queue releases the DSTM guard');
    }
    $library = 'christmas'; $pending = undef; @delivered = (); @timers = ();
    $client->_pluginData->{DontStopTheMusic}{active} = 1;
    $handler->($client, sub { push @delivered, $_[1] });
    if ($pending && @timers) {
        my $timeout = $timers[-1][2];
        $timeout->();
        is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'a timed-out fallback releases the DSTM guard');
        $pending->($client, ['in-library']);
        is(scalar @delivered, 0, 'a fallback response arriving after timeout cannot add tracks');
    } else {
        fail('a timed-out fallback releases the DSTM guard');
        fail('a fallback response arriving after timeout cannot add tracks');
    }
    $pending = undef; @delivered = ();
    $client->_pluginData->{DontStopTheMusic}{active} = 1;
    {
        local *Slim::Utils::PluginManager::isEnabled = sub { 0 };
        $handler->($client, sub { push @delivered, $_[1] });
        ok(!$pending, 'LastMix is not invoked when its plugin is disabled');
        is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'missing LastMix releases the DSTM guard');
        is(scalar @delivered, 0, 'missing LastMix cannot trigger Random Play');
    }
    $pending = undef; @delivered = ();
    $client->_pluginData->{DontStopTheMusic}{active} = 1;
    {
        local *Plugins::BlissMixerLab::Plugin::_validateLastMixCandidates = sub { die 'database unavailable' };
        $handler->($client, sub { push @delivered, $_[1] });
        if ($pending) {
            $pending->($client, ['in-library']);
            is(scalar @delivered, 0, 'a membership lookup failure never adds unverified fallback tracks');
            is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'a membership lookup failure releases the DSTM guard');
        } else {
            fail('a membership lookup failure never adds unverified fallback tracks');
            fail('a membership lookup failure releases the DSTM guard');
        }
    }
}

{
    no warnings qw(redefine once);
    require DBI;
    my $db = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 });
    $db->do('CREATE TABLE tracks (id INTEGER PRIMARY KEY, url TEXT, audio INTEGER, remote INTEGER)');
    $db->do('CREATE TABLE library_track (library TEXT, track INTEGER)');
    $db->do(q{INSERT INTO tracks VALUES (1, 'file:///in.mp3', 1, 0), (2, 'file:///out.mp3', 1, 0), (3, 'file:///not-audio', 0, 0), (4, 'https://remote', 1, 1)});
    $db->do(q{INSERT INTO library_track VALUES ('christmas', 1), ('christmas', 3), ('christmas', 4)});
    local *Slim::Schema::dbh = sub { $db };
    is_deeply(Plugins::BlissMixerLab::Plugin::_validateLastMixCandidates(
        ['file:///in.mp3', 'file:///out.mp3', 'file:///not-audio', 'https://remote', 'file:///missing'], 'christmas'),
        ['file:///in.mp3'], 'fallback validation admits only local audio in the captured library');
    is_deeply(Plugins::BlissMixerLab::Plugin::_validateLastMixCandidates(
        ['file:///in.mp3', 'file:///out.mp3', 'https://remote'], ''),
        ['file:///in.mp3', 'file:///out.mp3'], 'all-library fallback still admits only local audio');
    $db->disconnect;
}

{
    no warnings 'redefine';
    my ($rechecks, @timers) = (0);
    local *Slim::Utils::Timers::setTimer = sub { push @timers, [@_] };
    local *Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic = sub { $rechecks++ };
    my $client = TestDstmClient->new;
    Plugins::BlissMixerLab::Plugin::_holdQueueTransfer($client, 'transfer-retry');
    my $handler = $Slim::Plugin::DontStopTheMusic::Plugin::registered[0][1];
    $handler->($client, sub {});
    Plugins::BlissMixerLab::Plugin::_releaseQueueTransfer($client, 'transfer-retry');
    my $release_timer = $timers[-1];
    $release_timer->[2]->($release_timer->[0], @{$release_timer}[3 .. $#$release_timer]);
    is($rechecks, 1, 'releasing the final hold schedules a DSTM recheck');
}

{
    no warnings 'redefine';
    my ($rechecks, @timers) = (0);
    local *Slim::Utils::Timers::setTimer = sub { push @timers, [@_] };
    local *Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic = sub { $rechecks++ };
    my $client = TestDstmClient->new;
    Plugins::BlissMixerLab::Plugin::_holdQueueTransfer($client, 'transfer-unused');
    Plugins::BlissMixerLab::Plugin::_releaseQueueTransfer($client, 'transfer-unused');
    my $release_timer = $timers[-1];
    $release_timer->[2]->($release_timer->[0], @{$release_timer}[3 .. $#$release_timer]);
    is($rechecks, 0, 'a transfer without deferred DSTM does not initiate an unrelated mix');
}

{
    no warnings 'redefine';
    my ($rechecks, @timers) = (0);
    local *Slim::Utils::Timers::setTimer = sub { push @timers, [@_] };
    local *Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic = sub { $rechecks++ };
    my $client = TestDstmClient->new;
    my $handler = $Slim::Plugin::DontStopTheMusic::Plugin::registered[0][1];
    Plugins::BlissMixerLab::Plugin::_holdQueueTransfer($client, 'transfer-switch');
    $handler->($client, sub {});
    Plugins::BlissMixerLab::Plugin::_releaseQueueTransfer($client, 'transfer-switch');
    my $release_timer = $timers[-1];
    local *Slim::Plugin::DontStopTheMusic::Plugin::getHandler = sub { sub {} };
    $release_timer->[2]->($release_timer->[0], @{$release_timer}[3 .. $#$release_timer]);
    is($rechecks, 0, 'releasing a hold does not start a different DSTM provider');
}

{
    no warnings 'redefine';
    my ($now, $rechecks, @timers) = (1000, 0);
    local *Time::HiRes::time = sub { $now };
    local *Slim::Utils::Timers::setTimer = sub { push @timers, [@_] };
    local *Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic = sub { $rechecks++ };
    my $client = TestDstmClient->new;
    my $handler = $Slim::Plugin::DontStopTheMusic::Plugin::registered[0][1];
    Plugins::BlissMixerLab::Plugin::_holdQueueTransfer($client, 'transfer-expiry');
    $handler->($client, sub {});
    $now = 1120;
    my $expiry_timer = $timers[0];
    $expiry_timer->[2]->($expiry_timer->[0]);
    is($rechecks, 1, 'an abandoned transfer expires and retries deferred DSTM');
}

{
    no warnings 'redefine';
    my $handler = $Slim::Plugin::DontStopTheMusic::Plugin::registered[0][1];
    my $member = TestDstmClient->new;
    my $master = TestDstmClient->new; $master->{id} = 'group-master'; $master->{buddies} = [$member];
    my $starts = 0;
    local *TestDstmClient::syncedWith = sub { @{$_[0]->{buddies} || []} };
    local *Plugins::BlissMixerLab::Plugin::_dstmMix = sub { $starts++ };
    local *Slim::Utils::Timers::setTimer = sub {};
    Plugins::BlissMixerLab::Plugin::_holdQueueTransfer($member, 'group-transfer');
    $handler->($master, sub {});
    is($starts, 0, 'a held synchronized member also guards its group master');
    Plugins::BlissMixerLab::Plugin::_releaseQueueTransfer($member, 'group-transfer');
}

{
    no warnings qw(redefine once);
    my $client = TestDstmClient->new;
    my $other = TestDstmClient->new; $other->{id} = 'other-player';
    local $TestPrefs::values{'plugin.blissmixerlab'}{material_transfer_libraries} = 1;
    local *Slim::Player::Client::getClient = sub { $_[0] eq 'test-player' ? $client : $_[0] eq 'other-player' ? $other : undef };
    local *Slim::Utils::Timers::setTimer = sub {};
    local *TestRequest::isNotCommand = sub { 0 };
    local *TestRequest::paramUndefinedOrNotOneOf = sub { my ($self, $value, $choices) = @_; return !defined($value) || !grep { $_ eq $value } @$choices };
    local *TestRequest::setStatusDone = sub { $_[0]->{status} = 'done' };
    local *TestRequest::setStatusBadParams = sub { $_[0]->{status} = 'bad' };
    my $request = TestRequest->new({ _cmd => 'transfer-hold', from => 'test-player', to => 'other-player', token => 'transfer-123' });
    is(Plugins::BlissMixerLab::Plugin::_queueTransferLogLine('hold', 'copy', 'test-player', 'christmas', 'other-player', 'jazz'),
        'Queue library transfer: phase=hold mode=copy from=test-player library=christmas to=other-player library=jazz',
        'transfer debug message identifies both players and their libraries');
    Plugins::BlissMixerLab::Plugin::_cliCommand($request);
    is($request->{status}, 'done', 'a valid enabled transfer acquires player holds');
    my $handler = $Slim::Plugin::DontStopTheMusic::Plugin::registered[0][1];
    my $started = 0;
    local *Plugins::BlissMixerLab::Plugin::_dstmMix = sub { $started++ };
    $handler->($client, sub {}); $handler->($other, sub {});
    is($started, 0, 'both transfer players are guarded');
    $request = TestRequest->new({ _cmd => 'transfer-release', from => 'test-player', to => 'other-player', token => 'transfer-123' });
    Plugins::BlissMixerLab::Plugin::_cliCommand($request);
    is($request->{status}, 'done', 'the matching transfer releases both players');
    $handler->($client, sub {}); $handler->($other, sub {});
    is($started, 2, 'both players can run DSTM after release');
}

{
    no warnings qw(redefine once);
    my @installed;
    local $TestPrefs::values{'plugin.blissmixerlab'}{material_transfer_libraries} = 1;
    local *Plugins::BlissMixerLab::MaterialLoader::install = sub { push @installed, $_[0]; return 1 };
    ok(Plugins::BlissMixerLab::Plugin::_ensureMaterialLoader(), 'startup can upgrade the managed Material loader');
    like($installed[0], qr{material-skin[\\/]custom\.js$}, 'startup upgrades only the Material customization file');
}

{
    no warnings qw(redefine once);
    my $dir = tempdir(CLEANUP => 1);
    open my $db, '>', File::Spec->catfile($dir, 'bliss.db') or die $!;
    close $db;
    local *Slim::Utils::Prefs::dir = sub { $dir };
    local *Slim::Utils::Misc::findbin = sub { $^X };
    local *Slim::Control::Request::addDispatch = sub {};
    local *Slim::Menu::TrackInfo::registerInfoProvider = sub {};
    local *Slim::Menu::AlbumInfo::registerInfoProvider = sub {};
    local *Slim::Menu::ArtistInfo::registerInfoProvider = sub {};
    local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::init_shared_refresh = sub {};
    local *Plugins::BlissMixerLab::Plugin::_availableMixerPort = sub { 12001 };
    local *Plugins::BlissMixerLab::Plugin::_guidanceProcessEnvironment = sub { {} };
    local *Plugins::BlissMixerLab::Plugin::_databaseSignature = sub { 'fixture' };
    local *Plugins::BlissMixerLab::Plugin::_refreshMixerDatabase = sub {};
    local *Plugins::BlissMixerLab::Plugin::_resetMixerTimeout = sub {};
    local *Plugins::BlissMixerLab::Plugin::_getMixableProperties = sub { undef };
    local *Slim::Plugin::DontStopTheMusic::Plugin::deDupePlaylist = sub { $_[2] };
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Proc::Background::alive = sub { 1 };
    local *TestRequest::isNotCommand = sub { 0 };
    local *TestRequest::paramUndefinedOrNotOneOf = sub { 0 };
    local *TestRequest::setStatusDone = sub {};
    Plugins::BlissMixerLab::Plugin->initPlugin();
    ok(Plugins::BlissMixerLab::Plugin::_startMixer(), 'fixture mixer starts');
    Plugins::BlissMixerLab::Plugin::_cliCommand(TestRequest->new({_cmd => 'port', number => 12001}));
    my $handler = $Slim::Plugin::DontStopTheMusic::Plugin::registered[0][1];
    my $client = TestDstmClient->new;
    my $other = TestDstmClient->new;
    my @delivered;
    @Slim::Player::Playlist::tracks = ('bandcamp-stream');
    $handler->($client, sub { push @delivered, $_[1] });
    is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'unmixable seeds release the DSTM active flag');
    is($other->_pluginData->{DontStopTheMusic}{active}, 1, 'unmixable seeds do not change another player');
    is(scalar @delivered, 0, 'unmixable seeds do not trigger the LMS random fallback');
    is_deeply(\@Slim::Player::Playlist::tracks, ['bandcamp-stream'], 'unmixable seeds leave the queue untouched');
    $client->_pluginData->{DontStopTheMusic}{active} = 1;
    $handler->($client, sub { push @delivered, $_[1] });
    is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'a subsequent no-seed request also completes');
    {
        my @attempts;
        local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id = sub { 'christmas' };
        local $TestPrefs::values{'plugin.blissmixerlab'}{library_transition_genre_retry} = 1;
        local *Plugins::BlissMixerLab::Plugin::_dstmMix = sub {
            my ($player, $callback, $filter) = @_;
            push @attempts, $filter;
            $callback->($player, $filter ? [] : ['christmas-result'], $filter ? 'no_candidates' : undef);
        };
        local $INC{'Slim/Music/VirtualLibraries.pm'} = __FILE__;
        local *Slim::Music::VirtualLibraries::getRealId = sub { $_[1] };
        Plugins::BlissMixerLab::Plugin::_libraryPreferenceChanged('libraryId', 'christmas', $client, '');
        @delivered = ();
        $handler->($client, sub { push @delivered, $_[1] });
        is_deeply(\@attempts, [1, 0], 'after a library switch, an empty genre-filtered mix retries without the genre rule');
        is_deeply($delivered[0], ['christmas-result'], 'the retry returns the new-library mix');
        @attempts = (); @delivered = ();
        $handler->($client, sub { push @delivered, $_[1] });
        is_deeply(\@attempts, [1], 'successful transition restores normal genre filtering on the next mix');

        # A real preference callback supplies old and new values even if the
        # previous intermediate library was not observed by the tracker.
        Plugins::BlissMixerLab::Plugin::_recordLibraryTransition($client, 'rock', 'christmas');
        @attempts = (); @delivered = ();
        $handler->($client, sub { push @delivered, $_[1] });
        is_deeply(\@attempts, [1, 0], 'an explicit library change still retries after a missed intermediate observation');
        is_deeply($delivered[0], ['christmas-result'], 'the recovered transition produces the scoped result');
        @delivered = ();
    }
    {
        my @attempts;
        local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id = sub { 'jazz' };
        local $TestPrefs::values{'plugin.blissmixerlab'}{library_transition_genre_retry} = 1;
        local *Plugins::BlissMixerLab::Plugin::_dstmMix = sub { push @attempts, $_[2]; $_[1]->($_[0], []) };
        Plugins::BlissMixerLab::Plugin::_recordLibraryTransition($client, 'christmas', 'jazz');
        $handler->($client, sub { push @delivered, $_[1] });
        is_deeply(\@attempts, [1], 'an unspecified failure does not trigger a relaxed retry');
    }
    {
        my @attempts;
        local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id = sub { 'other' };
        local $TestPrefs::values{'plugin.blissmixerlab'}{library_transition_genre_retry} = 1;
        local *Plugins::BlissMixerLab::Plugin::_dstmMix = sub {
            push @attempts, $_[2];
            @Slim::Player::Playlist::tracks = ('changed-while-running');
            $_[1]->($_[0], [], 'no_candidates');
        };
        Plugins::BlissMixerLab::Plugin::_recordLibraryTransition($client, 'jazz', 'other');
        $handler->($client, sub { push @delivered, $_[1] });
        is_deeply(\@attempts, [1], 'a changed queue prevents a relaxed retry based on stale seeds');
        @Slim::Player::Playlist::tracks = ('bandcamp-stream');
    }
    {
        local *Plugins::BlissMixerLab::Plugin::_dstmMix = sub { $_[1]->($_[0], ['local-result']) };
        $client->_pluginData->{DontStopTheMusic}{active} = 1;
        $handler->($client, sub { push @delivered, $_[1] });
        is_deeply($delivered[0], ['local-result'], 'the same player can receive a later successful mix');
    }
}

{
    no warnings 'redefine';
    my $handler = $Slim::Plugin::DontStopTheMusic::Plugin::registered[0][1];
    my ($pending, @delivered, @retry_timers);
    local *Plugins::BlissMixerLab::Plugin::_dstmMix = sub { $pending = $_[1] };
    local *Slim::Plugin::DontStopTheMusic::Plugin::deDupePlaylist = sub { $_[2] };
    local *Slim::Utils::Timers::setTimer = sub { push @retry_timers, [@_] };
    my $client = TestDstmClient->new;
    @Slim::Player::Playlist::tracks = ('original');
    $handler->($client, sub { push @delivered, $_[1] });
    @Slim::Player::Playlist::tracks = ('replaced');
    $pending->($client, ['stale-result']);
    is(scalar @delivered, 0, 'a result prepared for a changed queue is never delivered');
    is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'discarding a stale queue result clears DSTM activity');
    is(scalar @retry_timers, 1, 'a changed queue schedules one fresh DSTM check');
    {
        my $library = 'jazz';
        local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id = sub { $library };
        $client->_pluginData->{DontStopTheMusic}{active} = 1;
        $handler->($client, sub { push @delivered, $_[1] });
        $library = 'christmas';
        $pending->($client, ['wrong-library-result']);
        is(scalar @delivered, 0, 'a result prepared for a changed player library is never delivered');
        is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'discarding a changed-library result clears DSTM activity');
        is(scalar @retry_timers, 2, 'a changed player library schedules one fresh DSTM check');
    }
    $client->_pluginData->{DontStopTheMusic}{active} = 1;
    $handler->($client, sub { push @delivered, $_[1] });
    {
        local *Slim::Plugin::DontStopTheMusic::Plugin::getHandler = sub { sub {} };
        $pending->($client, ['wrong-provider']);
    }
    is(scalar @delivered, 0, 'a result is not delivered after the player switches DSTM providers');
    is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'discarding a changed-provider result clears DSTM activity');
    is(scalar @retry_timers, 2, 'switching DSTM providers does not schedule a Lab retry');
    $client->_pluginData->{DontStopTheMusic}{active} = 1;
    $handler->($client, sub { push @delivered, $_[1] });
    local *Plugins::BlissMixerLab::Plugin::_stopMixer = sub {};
    local *Plugins::BlissMixerLab::Survey::shutdown = sub {};
    local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::shutdown_shared_refresh = sub {};
    Plugins::BlissMixerLab::Plugin->shutdownPlugin();
    $pending->($client, ['after-shutdown']);
    is(scalar @delivered, 0, 'a result is not delivered after Lab shuts down');
    is($client->_pluginData->{DontStopTheMusic}{active}, 0, 'discarding a shutdown result clears DSTM activity');
    is(scalar @retry_timers, 2, 'Lab shutdown does not schedule a new DSTM check');
}

{
    no warnings 'redefine';
    my $dispatcher = Plugins::BlissMixerLab::Plugin->can('_prepareCandidateLibraryForMix');
    ok($dispatcher, 'DSTM prepares the selected candidate library asynchronously');
    SKIP: {
        skip 'async candidate dispatcher is not implemented', 3 unless $dispatcher;
        my ($completion, @delivered);
        local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::resolve_library_id = sub { 'jazz' };
        local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::prepare_async = sub { $completion = $_[3]; return 1 };
        $dispatcher->(undef, '/tmp/bliss.db', sub { push @delivered, [@_] });
        is(scalar @delivered, 0, 'DSTM does not proceed before async preparation completes');
        $completion->('snapshot', undef);
        is_deeply($delivered[0], ['snapshot', 'jazz', undef], 'DSTM continues with the frozen library and snapshot');
        local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::prepare_async = sub { die 'worker failed' };
        $dispatcher->(undef, '/tmp/bliss.db', sub { push @delivered, [@_] });
        like($delivered[1]->[2], qr/worker failed/, 'preparation failure is delivered to the DSTM failure path');
    }
}

{
    no warnings 'redefine';
    my $factory = Plugins::BlissMixerLab::Plugin->can('_newDstmHttpRequest');
    ok($factory, 'DSTM requests can set a separate timeout for large library snapshots');
    if ($factory) {
        my $options;
        local *Slim::Networking::SimpleAsyncHTTP::new = sub { $options = $_[3]; return bless {}, 'TestHttp' };
        $factory->(sub {}, sub {}, 1);
        cmp_ok($options->{timeout}, '>=', 60, 'restricted DSTM has time to process a large snapshot');
        $factory->(sub {}, sub {}, 0);
        ok(!defined $options->{timeout}, 'unrestricted DSTM keeps the standard HTTP timeout');
    }
}

{
    no warnings 'redefine';
    my $guarded_failure = Plugins::BlissMixerLab::Plugin->can('_guardedMixFailed');
    my $guarded_unavailable = Plugins::BlissMixerLab::Plugin->can('_guardedMixerNotAvailable');
    ok($guarded_failure, 'Lab routes fallback failures through a virtual-library guard');
    ok($guarded_unavailable, 'Lab guards the mixer-unavailable fallback without modifying its upstream mirror');
    SKIP: {
        skip 'guarded fallback wrappers are not implemented', 9 unless $guarded_failure && $guarded_unavailable;
        my $library = 'christmas';
        my ($fallbacks, $unavailable, @results) = (0, 0);
        my $client = TestDstmClient->new;
        local $INC{'Slim/Music/VirtualLibraries.pm'} = __FILE__;
        local *Slim::Music::VirtualLibraries::getLibraryIdForClient = sub { $library };
        local *Plugins::BlissMixerLab::Plugin::_mixFailed = sub { $fallbacks++ };
        local *Plugins::BlissMixerLab::Plugin::_mixerNotAvailable = sub { $unavailable++ };
        my $cb = sub { push @results, [@_] };
        $guarded_failure->($client, $cb, 1);
        is($fallbacks, 0, 'restricted fallback never invokes another mixer');
        is_deeply($results[-1], [$client, []], 'restricted fallback completes with no tracks');
        $guarded_unavailable->($client, $cb);
        is($unavailable, 0, 'unavailable mixer does not fall back for a restricted library');
        is_deeply($results[-1], [$client, []], 'unavailable restricted mixer completes with no tracks');
        $library = '';
        $guarded_failure->($client, $cb, 1);
        is($fallbacks, 1, 'unrestricted failure retains the upstream fallback');
        $guarded_unavailable->($client, $cb);
        is($unavailable, 1, 'unrestricted unavailable mixer retains upstream handling');
        my $snapshot_failure = Plugins::BlissMixerLab::Plugin->can('_mixerFailureForSnapshot');
        $snapshot_failure->($client, $cb, 1, bless({}, 'CapturedSnapshot'));
        is($fallbacks, 1, 'captured restricted snapshot remains fail-closed after the library is cleared');
        is_deeply($results[-1], [$client, []], 'captured snapshot failure completes with no tracks');
        $snapshot_failure->($client, $cb, 1, undef);
        is($fallbacks, 2, 'failure without snapshot or current library uses the upstream fallback');
    }
}

{
    no warnings 'redefine';
    my $failure = Plugins::BlissMixerLab::Plugin->can('_mixerFailureForSnapshot');
    ok($failure, 'a captured library has a dedicated fail-closed mixer failure path');
    SKIP: {
        skip 'captured-library failure handler is unavailable', 2 unless $failure;
        my ($fallbacks, $result) = (0);
        local $INC{'Slim/Music/VirtualLibraries.pm'} = __FILE__;
        local *Slim::Music::VirtualLibraries::getLibraryIdForClient = sub { '' };
        local *Plugins::BlissMixerLab::Plugin::_mixFailed = sub { $fallbacks++ };
        $failure->(undef, sub { $result = $_[1] }, 0, bless({}, 'CapturedSnapshot'));
        ok(!$fallbacks && ref($result) eq 'ARRAY' && !@$result,
            'a captured restricted library never falls back when the player library changes');
        $failure->(undef, sub {}, 0, undef);
        is($fallbacks, 1, 'unrestricted mixer failure retains its existing fallback');
    }
}

{
    package TestScopedTrack;
    sub id { $_[0]->{id} }
}
{
    no warnings 'redefine';
    my $root = tempdir(CLEANUP => 1);
    my $first = File::Spec->catdir($root, 'one');
    my $second = File::Spec->catdir($root, 'two');
    mkdir $first or die $!; mkdir $second or die $!;
    for my $dir ($first, $second) { open my $fh, '>', File::Spec->catfile($dir, 'same.flac') or die $!; close $fh }
    local *Slim::Utils::Misc::fileURLFromPath = sub { 'file://' . $_[0] };
    local *Slim::Utils::Unicode::utf8encode_locale = sub { $_[0] };
    local *Slim::Schema::objectForUrl = sub { bless {id => $_[1] =~ /\/two\// ? 2 : 1}, 'TestScopedTrack' };
    my $match = Plugins::BlissMixerLab::Plugin::_pathToTrack([$first, $second], 'same.flac', sub { $_[0]->id == 2 });
    is($match && $match->id, 2, 'ambiguous relative paths resolve to a track in the captured library');
    my $none = Plugins::BlissMixerLab::Plugin::_pathToTrack([$first, $second], 'same.flac', sub { 0 });
    ok(!$none, 'no track is returned when no path belongs to the captured library');
}

$Slim::Utils::PluginManager::manifest = {version => '0.9.9'};
@Slim::Plugin::DontStopTheMusic::Plugin::registered = ();
Plugins::BlissMixerLab::Plugin->postinitPlugin();
is(scalar @Slim::Plugin::DontStopTheMusic::Plugin::registered, 0,
    'incompatible upstream prevents DSTM registration');

{
    no warnings 'redefine';
    local *Plugins::BlissMixerLab::Plugin::_portAvailable = sub {
        return $_[0] == 12003;
    };
    $TestPrefs::values{'plugin.blissmixer'}{mixer_port} = 12002;
    is(Plugins::BlissMixerLab::Plugin::_availableMixerPort(), 12003,
        'the sidecar automatically selects the first available loopback port');
}

{
    no warnings 'redefine';
    local *Plugins::BlissMixerLab::Plugin::_portAvailable = sub { return 1 };
    $TestPrefs::values{'plugin.blissmixer'}{mixer_port} = 12001;
    is(Plugins::BlissMixerLab::Plugin::_availableMixerPort(), 12002,
        'automatic selection never reuses the configured upstream mixer port');
}

my @default_weights = split /,/, Plugins::BlissMixerLab::Plugin::_weightParam();
is(scalar @default_weights, 23, 'BlissMixer weights expand to all 23 analysis features');
ok(!(grep { abs($_ - 1) > 0.000001 } @default_weights),
    'the upstream default sliders produce neutral per-feature weights');

$TestPrefs::values{'plugin.blissmixer'}{weight_tempo} = 25;
$TestPrefs::values{'plugin.blissmixer'}{weight_timbre} = 25;
$TestPrefs::values{'plugin.blissmixer'}{weight_loudness} = 25;
$TestPrefs::values{'plugin.blissmixer'}{weight_chroma} = 25;
my @custom_weights = split /,/, Plugins::BlissMixerLab::Plugin::_weightParam();
cmp_ok(abs($custom_weights[0] - 6.25), '<', 0.000001,
    'tempo weight is derived from the upstream slider');
cmp_ok(abs($custom_weights[1] - (25 / 30)), '<', 0.000001,
    'timbre feature weights are derived from the upstream slider');

is(Plugins::BlissMixerLab::Plugin::_lastfmTrackWeight(1, 0), 1,
    'zero Last.fm track guidance is neutral');
cmp_ok(abs(Plugins::BlissMixerLab::Plugin::_lastfmTrackWeight(1, 100) - 10),
    '<', 0.000001, 'maximum recording evidence has a bounded tenfold weight');
@Slim::Utils::PluginManager::enabled = ('Plugins::LastFmGuidance::Plugin');
$TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state} = {
    schema_version => 1,
    providers => {
        lastfm => {
            enabled => 1,
            overrides => {
                source => 'lastmix',
                lastfm_track_influence => 40,
                lastfm_artist_mode => 'bounded_influence',
                lastfm_artist_level => 65,
            },
        },
    },
};
$TestPrefs::values{'plugin.blissmixerlab'}{lastfm_track_guidance_percent} = 25;
$TestPrefs::values{'plugin.blissmixerlab'}{lastfm_artist_reranking_strategy} = 'bounded_influence';
$TestPrefs::values{'plugin.blissmixerlab'}{lastfm_artist_influence_percent} = 25;
my $lastfm_context = Plugins::BlissMixerLab::Plugin::_lastfmGuidanceContext();
{
    my ($lastfm, $listenbrainz, $conflict) = Plugins::BlissMixerLab::Plugin::_resolveTargetShareConflict(
        {enabled=>1, artist_strategy=>'target_share', artist_level=>75, track_guidance=>25},
        {enabled=>1, artist_strategy=>'target_share', artist_level=>70, track_guidance=>40});
    ok($conflict, 'simultaneous target-share policies are reported as a conflict');
    is($lastfm->{artist_level} + $listenbrainz->{artist_level}, 0, 'conflicting target-share channels are neutralized');
    is($lastfm->{track_guidance} + $listenbrainz->{track_guidance}, 65, 'independent bounded track guidance stays active');
    (undef, undef, $conflict) = Plugins::BlissMixerLab::Plugin::_resolveTargetShareConflict(
        {enabled=>1, artist_strategy=>'target_share', artist_level=>0},
        {enabled=>1, artist_strategy=>'target_share', artist_level=>70});
    ok(!$conflict, 'zero target does not occupy the target-share slot');
    my $generic = [{provider=>{provider_id=>'custom'}, policies=>[
        {channel=>'related', policy=>'target_share', weight=>0.75, target_percent=>75},
        {channel=>'rating', policy=>'bounded_influence', weight=>0.5}]}];
    my ($legacy, undef, $mixed_conflict, $remaining) = Plugins::BlissMixerLab::Plugin::_resolveTargetShareConflict(
        {enabled=>1, artist_strategy=>'target_share', artist_level=>75, track_guidance=>25}, {}, $generic);
    ok($mixed_conflict, 'generic and legacy target shares are detected as a conflict');
    is($legacy->{artist_level}, 0, 'conflicting legacy target is disabled');
    is_deeply($remaining->[0]{policies}, [{channel=>'rating', policy=>'bounded_influence', weight=>0.5}],
        'conflicting generic target is disabled without dropping bounded guidance');
    is(scalar @{$generic->[0]{policies}}, 2, 'conflict resolution does not mutate discovered provider state');
    my $observer = {mode=>'observe', provider=>{provider_id=>'observer'},
        policies=>[{channel=>'related', policy=>'target_share', weight=>0, target_percent=>75}]};
    (undef, undef, $mixed_conflict, $remaining) = Plugins::BlissMixerLab::Plugin::_resolveTargetShareConflict(
        {}, {}, [$generic->[0], $observer]);
    ok(!$mixed_conflict, 'passive target observation does not conflict with an active target');
    is(scalar @$remaining, 2, 'active target and observer both remain available');
    my $other = {provider=>{provider_id=>'other'}, policies=>[
        {channel=>'related', policy=>'target_share', weight=>0.5, target_percent=>50}]};
    (undef, undef, $mixed_conflict, $remaining) = Plugins::BlissMixerLab::Plugin::_resolveTargetShareConflict(
        {}, {}, [$generic->[0], $other, $observer]);
    ok($mixed_conflict, 'two generic active targets are detected as a conflict');
    is(scalar @$remaining, 2, 'conflict preserves bounded guidance and passive observation');
    my $artist_generic = {provider=>{provider_id=>'custom', descriptor=>{presentation=>{
        similarity_logging=>{channel_roles=>{performer=>'artist'}}}}}, policies=>[
        {channel=>'performer', policy=>'target_share', weight=>0.75, target_percent=>75},
        {channel=>'recording', policy=>'bounded_influence', weight=>0.5}]};
    my $generic_target_warning;
    (undef, undef, $mixed_conflict, $remaining, $generic_target_warning) =
        Plugins::BlissMixerLab::Plugin::_resolveTargetShareConflict(
            {enabled=>1, artist_strategy=>'target_share', artist_level=>75}, {}, [$artist_generic]);
    ok($mixed_conflict && !$generic_target_warning,
        'generic artist targets preserve the established artist-only conflict diagnostic');
    is_deeply($remaining->[0]{policies}, [{channel=>'recording', policy=>'bounded_influence', weight=>0.5}],
        'generic artist conflict does not suppress independent recording guidance');
}
is($lastfm_context->{track_guidance}, 40,
    'Last.fm track guidance comes from the provider policy');
is($lastfm_context->{artist_strategy}, 'bounded_influence',
    'Last.fm artist strategy comes from the provider policy');
is($lastfm_context->{artist_level}, 65,
    'Last.fm artist level comes from the provider policy, not stale Lab prefs');
ok($lastfm_context->{enabled},
    'an enabled and available Last.fm provider activates Lab guidance');
$Plugins::LastFmGuidance::Plugin::source = 'api_key';
my $direct_lastfm_context = Plugins::BlissMixerLab::Plugin::_lastfmGuidanceContext();
ok($direct_lastfm_context->{enabled},
    'API-key source activates the same discoverable Last.fm provider');
is($direct_lastfm_context->{source}, 'api_key',
    'Lab uses the provider-owned API-key source despite a stale host override');
is_deeply(
    Plugins::BlissMixerLab::Plugin::_guidanceProcessEnvironment(),
    { BLISS_GUIDANCE_LASTFM_API_KEY => 'test-secret' },
    'Lab obtains the direct API key only through the non-serialized environment hook',
);
$Plugins::LastFmGuidance::Plugin::source = 'lastmix';
{
    no warnings 'redefine';
    local *Plugins::BlissGuidance::Discovery::discover = sub { return {providers=>[{
        provider_id=>'lastfm', available=>1, descriptor=>{native_spi=>{spi_version=>3}, controls=>[
            {key=>'artist_level', guidance_channel=>'performer', guidance_policy=>'bounded_influence',
                guidance_signal_interpretation=>'positive_presence', guidance_confidence_handling=>'ignore',
                guidance_combination=>'independent'},
        ]},
    }]} };
    local *Plugins::BlissGuidance::Policy::resolve = sub {
        return {valid=>1, enabled=>1, effective=>{artist_level=>80, source=>'api_key'}};
    };
    local $TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state} = {
        schema_version=>1, providers=>{lastfm=>{enabled=>1}}};
    my $contexts = Plugins::BlissMixerLab::Plugin::_genericGuidanceContexts();
    is(scalar @$contexts, 1, 'Last.fm uses generic v3 discovery');
    my $legacy = {enabled=>1, source=>'api_key', artist_level=>80, artist_strategy=>'bounded_influence', track_guidance=>25};
    ok(!Plugins::BlissMixerLab::Plugin::_legacyLastFmForGeneric($legacy, $contexts)->{enabled},
        'generic Last.fm is not scored a second time by the legacy path');
    my $v3_legacy = {%$legacy, provider=>{descriptor=>{native_spi=>{spi_version=>3}}}};
    ok(!Plugins::BlissMixerLab::Plugin::_legacyLastFmForGeneric($v3_legacy, [])-> {enabled},
        'v3 Last.fm never falls back to the legacy shared-secret process path when no channel is active');
    local *Plugins::BlissMixerLab::Plugin::_lastfmGuidanceContext = sub { $legacy };
    local *Plugins::BlissMixerLab::Plugin::_genericGuidanceContexts = sub { $contexts };
    is_deeply(Plugins::BlissMixerLab::Plugin::_guidanceProcessEnvironment(), {},
        'generic Last.fm credentials are not inherited by the shared mixer');
}
{
    no warnings 'redefine';
    local *Plugins::BlissGuidance::Discovery::discover = sub {
        return { providers => [{provider_id => 'listenbrainz', available => 1}] };
    };
    local *Plugins::BlissGuidance::Policy::resolve = sub {
        return { valid => 1, enabled => 1, effective => {
            listenbrainz_artist_mode => 'bounded_influence',
            listenbrainz_artist_level => 80, listenbrainz_track_influence => 75,
        } };
    };
    $TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state}{providers}{listenbrainz} = { enabled => 1 };
    my $lb = Plugins::BlissMixerLab::Plugin::_listenbrainzGuidanceContext();
    ok($lb->{enabled}, 'enabled ListenBrainz provider is resolved');
    is($lb->{artist_level}, 80, 'ListenBrainz artist strength comes from resolved provider policy');
    is($lb->{track_guidance}, 75, 'ListenBrainz recording strength comes from resolved provider policy');
    is(Plugins::BlissMixerLab::Plugin::_selectionEvidenceTier({listenbrainz_artist_match => 1}),
        'listenbrainz (a)', 'ListenBrainz artist support has the requested compact label');
    is(Plugins::BlissMixerLab::Plugin::_selectionEvidenceTier({endorsed => 1, listenbrainz_artist_match => 1}),
        'last.fm (a) + listenbrainz (a)', 'both similarity sources retain their provenance');
    $TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state}{providers}{listenbrainz}{enabled} = 0;
    ok(!Plugins::BlissMixerLab::Plugin::_listenbrainzGuidanceContext()->{enabled}, 'disabled ListenBrainz remains inactive');
}
$TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state}{providers}{lastfm}{enabled} = 0;
{
    no warnings 'redefine';
    local *Plugins::BlissGuidance::Discovery::discover = sub { return {providers=>[{
        provider_id=>'listenbrainz', available=>1, descriptor=>{native_spi=>{spi_version=>3}, controls=>[
            {key=>'artist_level', guidance_channel=>'performer', guidance_policy=>'bounded_influence',
                guidance_signal_interpretation=>'positive_presence', guidance_confidence_handling=>'ignore',
                guidance_combination=>'independent'},
        ]},
    }]} };
    local *Plugins::BlissGuidance::Policy::resolve = sub {
        return {valid=>1, enabled=>1, effective=>{artist_level=>80}};
    };
    local $TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state} = {
        schema_version=>1, providers=>{listenbrainz=>{enabled=>1}}};
    my $contexts = Plugins::BlissMixerLab::Plugin::_genericGuidanceContexts();
    is(scalar @$contexts, 1, 'ListenBrainz enters the same generic provider path as an unfamiliar provider');
    is_deeply(@$contexts ? $contexts->[0]{policies} : undef,
        [{channel=>'performer', policy=>'bounded_influence', weight=>0.8}],
        'ListenBrainz generic policy is derived from declared controls');
}
{
    no warnings 'redefine';
    local *Plugins::BlissGuidance::Discovery::discover = sub { return {providers=>[
        {provider_id=>'third-party', available=>1, descriptor=>{native_spi=>{spi_version=>3}, controls=>[
            {key=>'rating_strength', guidance_channel=>'personal_rating', guidance_policy=>'bounded_influence',
                guidance_signal_interpretation=>'positive_presence', guidance_confidence_handling=>'ignore',
                guidance_combination=>'independent'}]}},
        {provider_id=>'disabled-provider', available=>1, descriptor=>{native_spi=>{spi_version=>3}, controls=>[]}},
    ]} };
    local *Plugins::BlissGuidance::Policy::resolve = sub { return {valid=>1, enabled=>1, effective=>{rating_strength=>70}} };
    local $TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state} = {
        schema_version=>1, providers=>{'third-party'=>{enabled=>1}}};
    my $contexts = Plugins::BlissMixerLab::Plugin::_genericGuidanceContexts();
    is(scalar(@$contexts), 1, 'enabled third-party v3 provider is discovered without its name being known');
    is_deeply($contexts->[0]{policies}, [{channel=>'personal_rating', policy=>'bounded_influence', weight=>0.7}],
        'provider control resolves to a host-owned bounded policy');
    is_deeply($contexts->[0]{scoring_options}, {personal_rating=>{signal_interpretation=>'positive_presence',
        confidence_handling=>'ignore', combination=>'independent'}},
        'provider-declared scoring interpretation is resolved separately from the native policy');
    my $discovered_profiles;
    Plugins::BlissMixerLab::GenericGuidanceRunner::run($contexts, ['a'], {
        score=>sub { $_[1]->({valid=>1, v3_signals=>[
            {candidate_id=>'a', channel=>'personal_rating', scope=>'global', score=>0.2, confidence=>0.8}]}) },
    }, sub { $discovered_profiles = shift });
    cmp_ok(abs(($discovered_profiles->[0]{by_candidate}{a}{weight} || 0) - 10 ** 0.7), '<', 1e-10,
        'discovered generic scoring metadata affects the host profile without changing the wire policy');
}
{
    no warnings 'redefine';
    local *Plugins::BlissGuidance::Discovery::discover = sub { return {providers=>[
        {provider_id=>'third-party', available=>1, descriptor=>{native_spi=>{spi_version=>3}, controls=>[
            {key=>'rating_strength', guidance_channel=>'personal_rating', guidance_policy=>'bounded_influence'}]}}]} };
    local *Plugins::BlissGuidance::Policy::resolve = sub { return {valid=>1, enabled=>1, effective=>{rating_strength=>0}} };
    local $TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state} = {
        schema_version=>1, providers=>{'third-party'=>{enabled=>1}}};
    local $TestPrefs::values{'plugin.blissmixerlab'}{guidance_observation_providers} = {'third-party'=>1};
    my $contexts = Plugins::BlissMixerLab::Plugin::_genericGuidanceContexts();
    is($contexts->[0]{mode}, 'observe', 'explicitly selected provider is in observation mode');
    is_deeply($contexts->[0]{policies}, [{channel=>'personal_rating', policy=>'bounded_influence', weight=>0}],
        'observation retains selected channels even at zero influence');
    my $payload = Plugins::BlissMixerLab::Plugin::_guidanceHostPayload({spi_version=>3},
        {observation_channels=>$contexts->[0]{policies}}, {rating_strength=>0}, $contexts->[0]{provider});
    is_deeply($payload->{policy}{selected_channels}, $contexts->[0]{policies},
        'zero-weight observed channels reach the native host');
    ok($payload->{policy}{observation_only}, 'observed channels explicitly request passive native scoring');
    require JSON::XS;
    like(JSON::XS->new->encode($payload->{policy}), qr/"observation_only":true/,
        'passive native scoring is serialized as a JSON boolean');
    $TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state}{providers}{'third-party'}{enabled}=0;
    is_deeply(Plugins::BlissMixerLab::Plugin::_genericGuidanceContexts(), [],
        'observation does not enable a disabled provider');
    ok(!Plugins::BlissMixerLab::Plugin::_hasActiveGenericGuidance([{mode=>'observe'}]),
        'observation alone does not request an expanded candidate pool');
    ok(Plugins::BlissMixerLab::Plugin::_hasActiveGenericGuidance([{mode=>'observe'}, {}]),
        'active guidance still requests an expanded candidate pool');
}
{
    no warnings 'redefine';
    local *Plugins::BlissGuidance::Discovery::discover = sub { return {providers=>[
        {provider_id=>'third-party', available=>1, descriptor=>{native_spi=>{spi_version=>3}, controls=>[
            {key=>'artist_level', guidance_channel=>'artist_similarity',
                guidance_policy=>'target_share_or_bounded', guidance_mode_key=>'artist_mode'}]}}]} };
    local *Plugins::BlissGuidance::Policy::resolve = sub {
        return {valid=>1, enabled=>1, effective=>{artist_level=>75, artist_mode=>'target_share'}} };
    local $TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state} = {
        schema_version=>1, providers=>{'third-party'=>{enabled=>1}}};
    local $TestPrefs::values{'plugin.blissmixerlab'}{guidance_observation_providers} = {'third-party'=>1};
    my $contexts = Plugins::BlissMixerLab::Plugin::_genericGuidanceContexts();
    is_deeply(@$contexts ? $contexts->[0]{policies} : undef, [{channel=>'artist_similarity', policy=>'target_share',
        weight=>0, target_percent=>75}], 'target-share observation keeps its policy without influencing selection');
    ok(!Plugins::BlissMixerLab::Plugin::_hasActiveGenericGuidance($contexts),
        'target-share observation does not expand the candidate pool');
    $TestPrefs::values{'plugin.blissmixerlab'}{guidance_observation_providers} = {};
    my $active = Plugins::BlissMixerLab::Plugin::_genericGuidanceContexts();
    is_deeply(@$active ? $active->[0]{policies} : undef, [{channel=>'artist_similarity', policy=>'target_share',
        weight=>0.75, target_percent=>75}], 'active generic target share retains its declared policy');
    ok(Plugins::BlissMixerLab::Plugin::_hasActiveGenericGuidance($active),
        'active generic target share requests a rerankable candidate pool');
}
ok(!Plugins::BlissMixerLab::Plugin::_lastfmGuidanceContext()->{enabled},
    'disabling the Last.fm provider makes Lab guidance neutral');
@Slim::Utils::PluginManager::enabled = ();
is(Plugins::BlissMixerLab::Plugin::_lastPlayedHorizonDays(), 180,
    'last-played horizon is read from Lab settings');
is(Plugins::BlissMixerLab::Plugin::_libraryAgeHorizonDays(), 365,
    'library-age horizon is read from Lab settings');
is(Plugins::BlissMixerLab::Plugin::_upstreamPlayCountInfluence(), -40,
    'play-count influence is inherited from upstream Bliss Mixer');
is(
    Plugins::BlissMixerLab::RepeatIdentitySnapshot::_normalize_mbid(
        '0383DADF-2A4E-4D10-A46A-E9E041DA8EB3',
    ),
    '0383dadf-2a4e-4d10-a46a-e9e041da8eb3',
    'repeat identity normalizes a valid artist MBID',
);
is(
    Plugins::BlissMixerLab::RepeatIdentitySnapshot::_normalize_mbid('not-an-mbid'),
    '',
    'repeat identity rejects a malformed artist MBID before contributor fallback',
);

{
    no warnings 'redefine';
    local *Plugins::BlissMixerLab::RepeatIdentitySnapshot::prepare = sub {
        return '/cache/artist-repeat-identities.sqlite';
    };
    my $json = Plugins::BlissMixerLab::Plugin::_getMixData([], [], 5, 0, 0);
    my $request = JSON::PP::decode_json($json);
    is($request->{artist_repeat_mode}, 'shared_artist',
        'mix requests carry the configured artist repeat policy');
    is($request->{artist_identity_snapshot}, '/cache/artist-repeat-identities.sqlite',
        'mix requests carry the immutable identity snapshot path');
    {
        package TestCandidateSnapshot;
        sub filename { return '/tmp/candidates.json' }
    }
    local $TestPrefs::values{'plugin.blissmixerlab'}{christmas_exception_libraries} = ['christmas'];
    my $snapshot = bless {}, 'TestCandidateSnapshot';
    my $matching = JSON::PP::decode_json(Plugins::BlissMixerLab::Plugin::_getMixData(
        [], [], 5, 0, 1, undef, undef, $snapshot, 'christmas'));
    is($matching->{filterxmas}, 0, 'selected DSTM library bypasses only Christmas exclusion');
    is($matching->{filtergenre}, 1, 'genre filter remains active for an exception library');
    is($matching->{candidate_library_snapshot}, '/tmp/candidates.json', 'exception keeps candidate library enforced');
    my $other = JSON::PP::decode_json(Plugins::BlissMixerLab::Plugin::_getMixData(
        [], [], 5, 0, 1, undef, undef, $snapshot, 'jazz'));
    is($other->{filterxmas}, 1, 'other libraries retain upstream Christmas exclusion');
    is($TestPrefs::values{'plugin.blissmixer'}{filter_xmas}, 1, 'upstream preference remains unchanged');
}
$TestPrefs::values{'plugin.blissmixerlab'}{last_played_influence} = -125;
is(Plugins::BlissMixerLab::Plugin::_lastPlayedInfluence(), -100,
    'last-played influence is clamped to the signed preference range');
$TestPrefs::values{'plugin.blissmixerlab'}{library_age_influence} = 125;
is(Plugins::BlissMixerLab::Plugin::_libraryAgeInfluence(), 100,
    'library-age influence is clamped to the signed preference range');
my @lastfm_track_candidates = (
    TestTrack->new('unmatched', 0, 'Artist', 'Unmatched'),
    TestTrack->new('track-match', 0, 'Artist', 'Matched'),
);
my $lb_profile = Plugins::BlissMixerLab::ListenBrainzSelection::prepare(
    \@lastfm_track_candidates,
    { valid => 1, artist_candidates => { 'track-match' => 1 }, track_candidates => {} },
    { artist_strategy => 'bounded_influence', artist_level => 80, track_guidance => 0 },
);
{
    local $TestLog::DEBUG_ENABLED = 1;
    local @TestLog::DEBUG_LINES;
    Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 }, undef, 0,
        'static weights', undef, 0, 0, $lb_profile,
    );
    ok(scalar(grep { /Selection: dominant boost=ListenBrainz artist;/ } @TestLog::DEBUG_LINES),
        'selection diagnostics identify the ListenBrainz artist as dominant');
    ok(scalar(grep { /Diagnostics:.*combined score=6\.310/ } @TestLog::DEBUG_LINES),
        'combined diagnostic score includes the ListenBrainz factor');
    ok(scalar(grep { /Diagnostics:.*ListenBrainz-artist=6\.310/ && !/Last\.fm/ } @TestLog::DEBUG_LINES),
        'ListenBrainz-only diagnostics show its artist factor without disabled Last.fm');
    ok(!scalar(grep { /Selection:.*Last\.fm/ } @TestLog::DEBUG_LINES),
        'ListenBrainz-only selection does not mention disabled Last.fm');
}
is_deeply(
    Plugins::BlissMixerLab::Plugin::_candidateSelectionSummaryDetails(
        [{ listenbrainz_artist_match => 1, listenbrainz_track_match => 0 },
         { listenbrainz_artist_match => 0, listenbrainz_track_match => 1 }],
        {}, 2, undef, 0, 0, 0, 0, 0, undef,
        { artist => {}, artist_strategy => 'bounded_influence', artist_level => 80, track_level => 75 },
    ),
    ['ListenBrainz artists=1/2 (bounded-influence=80%)',
     'ListenBrainz tracks=1/2 (influence=75%)'],
    'candidate summary reports ListenBrainz matches and configured influences',
);
{
    local $TestLog::DEBUG_ENABLED = 1;
    local @TestLog::DEBUG_LINES;
    Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 }, undef, 0,
        'static weights', undef, 0, 0, undef,
    );
    ok(scalar(grep { $_ eq '    Selection: no effective reranking => kept Bliss candidate order' } @TestLog::DEBUG_LINES),
        'without ListenBrainz the established selection log remains unchanged');
}
is_deeply(Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
    \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 }, undef, 0,
    'static weights', undef, 0, 0, $lb_profile,
), ['track-match'], 'ListenBrainz artist evidence influences final Lab selection');
{
    my $policies = [{channel=>'performer', policy=>'bounded_influence', weight=>0.8,
        signal_interpretation=>'positive_presence', confidence_handling=>'ignore', combination=>'independent'}];
    my $generic = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('unfamiliar-provider',
        ['unmatched','track-match'], $policies, {valid=>1, v3_signals=>[
            {candidate_id=>'track-match', channel=>'performer', scope=>'global', score=>1, confidence=>1},
        ]});
    $generic->{similarity_report} = Plugins::BlissMixerLab::GenericSimilarityPresentation::profile({
        source_label=>'ListenBrainz', compact_label=>'listenbrainz', channel_roles=>{performer=>'artist'},
    }, $policies, $generic);
    local $TestLog::DEBUG_ENABLED = 1;
    local @TestLog::DEBUG_LINES;
    my $legacy = Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 }, undef, 0,
        'static weights', undef, 0, 0, $lb_profile);
    my @legacy_debug = @TestLog::DEBUG_LINES;
    @TestLog::DEBUG_LINES = ();
    my $generic_result = Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 }, undef, 0,
        'static weights', undef, 0, 0, undef, [$generic]);
    is_deeply($generic_result, $legacy, 'generic similarity scoring retains the existing selected candidate');
    is_deeply([grep { /^(?:    Diagnostics:|    Selection:)/ } @TestLog::DEBUG_LINES],
        [grep { /^(?:    Diagnostics:|    Selection:)/ } @legacy_debug],
        'generic similarity diagnostics preserve the complete existing message bodies');
    is(Plugins::BlissMixerLab::Plugin::_selectionEvidenceTier({track=>$lastfm_track_candidates[1],
        generic_guidance=>[{similarity_report=>$generic->{similarity_report}}]}),
        'listenbrainz (a)', 'generic similarity evidence preserves the established compact tier');
    my $details = Plugins::BlissMixerLab::Plugin::_candidateSelectionSummaryDetails(
        [], {}, 2, undef, 0, 0, 0, 0, 0, undef, undef, [$generic]);
    is_deeply($details, ['ListenBrainz artists=1/2 (bounded-influence=80%)'],
        'generic similarity summary preserves the established provider detail');
}
{
    local $TestLog::DEBUG_ENABLED = 1;
    local @TestLog::DEBUG_LINES;
    my $history = {active=>1, playcount_influence=>-80, last_played_influence=>0, library_age_influence=>0,
        known_playcount=>2, by_url=>{
            'unmatched'=>{playcount=>8, playcount_weight=>0.5, combined_weight=>0.5},
            'track-match'=>{playcount=>1, playcount_weight=>2, combined_weight=>2},
        }};
    my $generic = {provider_id=>'third-party-history', history_report=>$history, by_candidate=>{
        'unmatched'=>{weight=>0.5, contributions=>[]}, 'track-match'=>{weight=>2, contributions=>[]},
    }};
    my $legacy = Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, -80, undef, 0, sub {0.5}, undef, 0,
        'static weights', $history, 0, 1, undef, []);
    my @legacy_debug = @TestLog::DEBUG_LINES;
    @TestLog::DEBUG_LINES = ();
    my $generic_selected = Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, 0, undef, 0, sub {0.5}, undef, 0,
        'static weights', undef, 0, 0, undef, [$generic]);
    is_deeply($generic_selected, $legacy, 'generic listening-history selection preserves the existing choice');
    is_deeply(\@TestLog::DEBUG_LINES, \@legacy_debug,
        'generic listening-history presentation preserves the existing debug message bodies without double scoring');
    $history->{active} = 0;
    $_->{weight} = 2 for values %{$generic->{by_candidate}};
    $history->{by_url}{$_}{combined_weight} = 2 for keys %{$history->{by_url}};
    @TestLog::DEBUG_LINES = ();
    Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, -80, undef, 0, sub {0.5}, undef, 0,
        'static weights', $history, 0, 1, undef, []);
    @legacy_debug = @TestLog::DEBUG_LINES;
    @TestLog::DEBUG_LINES = ();
    Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, 0, undef, 0, sub {0.5}, undef, 0,
        'static weights', undef, 0, 0, undef, [$generic]);
    is_deeply(\@TestLog::DEBUG_LINES, \@legacy_debug,
        'constant history adjustments remain neutral and keep the existing diagnostics');
}
{
    local $TestLog::DEBUG_ENABLED = 1;
    local @TestLog::DEBUG_LINES;
    my $library_profile = {active=>1, by_url=>{
        'track-match'=>{playcount=>1, playcount_weight=>2, combined_weight=>2},
        'unmatched'=>{playcount=>5, playcount_weight=>1, combined_weight=>1},
    }};
    my $selected = Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, -80, {artist=>1}, 0, sub { 0.5 }, undef, 0,
        'static weights', $library_profile, 50, 1, $lb_profile,
    );
    is_deeply($selected, ['track-match'], 'all three provider profiles can influence one Lab selection');
    ok(scalar(grep { /Diagnostics:.*playcount=2\.000.*Last\.fm-artist=3\.162.*ListenBrainz-artist=6\.310/ } @TestLog::DEBUG_LINES),
        'the existing diagnostics show each provider factor in the combined selection');
}
ok(!Plugins::BlissMixerLab::Plugin::_genericGuidanceNeedsFamilyCapabilities([{scoring_options=>{rating=>{combination=>'independent'}}}]),
    'independent guidance does not request family capabilities');
ok(Plugins::BlissMixerLab::Plugin::_genericGuidanceNeedsFamilyCapabilities([{scoring_options=>{history=>{combination=>'bounded_family'}}}]),
    'provider-declared bounded families trigger native capability discovery');
{
    no warnings 'redefine';
    my $provider = {provider_id=>'library-signals', available=>1, descriptor=>{
        native_spi=>{spi_version=>3}, controls=>[{key=>'history', guidance_channel=>'history',
            guidance_policy=>'bounded_influence', guidance_combination=>'bounded_family'}]}};
    local *Plugins::BlissGuidance::Discovery::discover = sub { {providers=>[$provider]} };
    local *Plugins::BlissGuidance::Policy::resolve = sub { {valid=>1, enabled=>1, effective=>{history=>-70}} };
    local $TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state} = {
        schema_version=>1, providers=>{'library-signals'=>{enabled=>1}}};
    my $contexts = Plugins::BlissMixerLab::Plugin::_genericGuidanceContexts();
    is(scalar(@$contexts), 1, 'Library Signals is included in generic provider discovery');
    ok(Plugins::BlissMixerLab::Plugin::_genericContainsProvider($contexts, $provider),
        'the generic provider suppresses its duplicate legacy scoring path');
    ok(Plugins::BlissMixerLab::Plugin::_genericGuidanceNeedsFamilyCapabilities($contexts),
        'generic Library Signals requests the bounded-family capability');
}
my $generic_profile = {provider_id=>'third-party', by_candidate=>{
    'track-match'=>{weight=>8, contributions=>[{channel=>'rating', contribution=>0.9,
        explanations=>[{message_key=>'rating.observed', parameters=>{stars=>4}}]}]},
}, presentation=>{channel_labels=>{rating=>'RATING_LABEL'}, explanations=>{'rating.observed'=>'RATING_MESSAGE'}}};
{
    no warnings 'redefine';
    local $TestLog::DEBUG_ENABLED = 1;
    local @TestLog::DEBUG_LINES;
    my @deadlines;
    local *Time::HiRes::time = sub { 1000 };
    local *Slim::Utils::Timers::setTimer = sub { push @deadlines, $_[1] };
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub { {id=>'third-party-native', spi_version=>3} };
    my $wire;
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        my ($port, $config, $request, $effective, $provider, $done) = @_;
        $wire = Plugins::BlissMixerLab::Plugin::_guidanceHostPayload($config, $request, $effective, $provider);
        $done->({valid=>1, v3_signals=>[{candidate_id=>'track-match', channel=>'rating',
            scope=>'global', score=>0.8, confidence=>1}]});
    };
    my $profiles;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{mode=>'observe',
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{native_spi=>{host_budget_ms=>12000}, controls=>[
            {key=>'rating_strength', guidance_channel=>'rating'}]}},
        resolved=>{valid=>1, enabled=>1, effective=>{rating_strength=>0}},
        policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $profiles = shift });
    is_deeply($profiles, [], 'observed native signals do not enter selection');
    is($deadlines[0], 1012, 'generic provider host deadline includes its bounded declared preparation budget');
    is($wire->{policy}{selected_channels}[0]{weight}, 0, 'observer sends a zero-weight native channel');
    ok(scalar(grep { /Guidance observation:.*third-party.*rating.*0\.800/ } @TestLog::DEBUG_LINES),
        'validated observed provider signals reach debug diagnostics');
    my $mixed;
    my $provider = {provider_id=>'third-party', available=>1, descriptor=>{controls=>[
        {key=>'rating_strength', guidance_channel=>'rating'}]}};
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [
        {mode=>'observe', provider=>$provider, resolved=>{valid=>1, enabled=>1, effective=>{rating_strength=>0}},
            policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0}]},
        {provider=>$provider, resolved=>{valid=>1, enabled=>1, effective=>{rating_strength=>80}},
            policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.8}]},
    ], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $mixed = shift });
    is(scalar(@$mixed), 1, 'an observer does not create an extra profile beside active guidance');
    ok($mixed->[0]{by_candidate}{'track-match'}{weight} > 1, 'active guidance still influences selection alongside an observer');
}
{
    no warnings 'redefine';
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {PRIVATE_PROVIDER_KEY=>'secret'} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub { {id=>'third-party-native', spi_version=>3} };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub { die 'private environment must not use shared HTTP' };
    my ($environment, $profiles);
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughOneShotAsync = sub {
        my ($config, $request, $effective, $provider, $env, $done) = @_;
        $environment = $env;
        $done->({valid=>1, v3_signals=>[{candidate_id=>'track-match', channel=>'rating',
            scope=>'global', score=>1, confidence=>1}]});
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}},
        policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.8}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $profiles = shift });
    is($environment->{PRIVATE_PROVIDER_KEY}, 'secret', 'provider-specific environment uses the isolated native transport');
    ok($profiles->[0]{by_candidate}{'track-match'}{weight} > 1, 'isolated provider signals still influence the admitted pool');
}
{
    no warnings 'redefine';
    my (@timers, $finish, $released, $results);
    local *Slim::Utils::Timers::setTimer = sub { push @timers, $_[2] };
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {PRIVATE_PROVIDER_KEY=>'secret'} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    my $resource = {kind=>'features', path=>'/trusted/features', access=>'read_only', consistency=>{kind=>'snapshot',generation=>'digest'}};
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        $_[2]{register_resource_lease_v1}->({durable=>1, guard=>{}, resources=>[$resource], artifacts=>[], release=>sub { $released++ }});
        return {id=>'third-party-native', program=>'/trusted/provider', spi_version=>3, resources=>[], artifacts=>[], resources_v3=>[$resource]};
    };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughOneShotAsync = sub { $finish = $_[5] };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}},
        policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.8}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { push @$results, shift });
    ok($finish, 'isolated snapshot reader starts with a registered lease');
    $timers[0]->();
    is_deeply($results, [[]], 'deadline returns neutral selection once');
    is($released || 0, 0, 'deadline alone never releases the snapshot');
    $finish->({response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'reaped', valid=>1, signals=>[]});
    is($released, 1, 'late reader reap proof releases the snapshot');
    is(scalar(@$results), 1, 'late response does not trigger a second selection');
}
{
    no warnings 'redefine';
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    my ($budget, $deadline, $result);
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        $budget = $_[2]{realtime_budget_ms};
        return {id=>'third-party-native', spi_version=>3};
    };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        $deadline = $_[2]{deadline_ms}; $_[5]->({valid=>1, v3_signals=>[]});
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{native_spi=>{realtime_score_deadline_ms=>500}, controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.5}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result=shift });
    is($budget, 500, 'generic provider receives its declared real-time preparation budget');
    is($deadline, 500, 'generic native score request honors the same real-time budget');
}
{
    no warnings 'redefine';
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    my ($fresh, $started, $result) = (1, 0);
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        $_[2]{register_freshness_lease_v1}->({guard=>{}, is_current=>sub { $fresh }});
        return {id=>'third-party-native', spi_version=>3};
    };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        $started++; $fresh=0; $_[5]->({valid=>1, v3_signals=>[{candidate_id=>'track-match', channel=>'rating', scope=>'global', score=>1, confidence=>1}]});
    };
    my $context = {provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.5}]};
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [$context], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result=shift });
    is($started, 1, 'freshness-guarded native scoring can start while its source is current');
    is_deeply($result, [], 'signals are discarded if the guarded source changes during scoring');
    $result=undef;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [$context], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result=shift });
    is($started, 1, 'an already-stale freshness guard prevents another native reader from starting');
    is_deeply($result, [], 'an already-stale provider remains neutral');
}
{
    no warnings 'redefine';
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    my ($released, $starts, $fallback, $result) = (0, 0, 0);
    my $artifacts = [{kind=>'fixture',path=>'/private/artifact'}];
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub {
        $_[3]->({available=>1, artifacts=>$artifacts,
            artifact_lease_v1=>{durable=>1, guard=>{}, release=>sub { $released++ }}});
    };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        my $ctx = $_[2];
        $fallback++ if $ctx->{omit_optional_resource_v1};
        $ctx->{register_freshness_lease_v1}->({guard=>{}, is_current=>sub {1}, retry_without_optional_resource_v1=>1})
            unless $ctx->{omit_optional_resource_v1};
        $ctx->{register_resource_lease_v1}->({%{$ctx->{provider_artifact_lease_v1}}, resources=>[], artifacts=>$artifacts});
        return {id=>'third-party-native', program=>'/trusted/provider', spi_version=>3, resources=>[], artifacts=>$artifacts};
    };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        $starts++;
        is($released, 0, 'shared acquisition artifact is retained for each attempt');
        $_[5]->($starts == 1
            ? {response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'reaped', valid=>0}
            : {response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'reaped', valid=>1,
                v3_signals=>[{candidate_id=>'track-match', channel=>'rating', scope=>'global', score=>1, confidence=>1}]});
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.5}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result=shift });
    is($starts, 2, 'a confirmed failed optional resource is retried once');
    is($fallback, 1, 'fallback is requested through the generic optional-resource context');
    ok($result->[0]{by_candidate}{'track-match'}{weight} > 1, 'fallback signals contribute to selection');
    is($released, 1, 'shared acquisition artifact is released once after the final reader is reaped');
}
{
    no warnings 'redefine';
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    my ($released, $starts, $fallback, $result) = (0, 0, 0);
    my $artifacts = [{kind=>'fixture',path=>'/private/artifact'}];
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub {
        $_[3]->({available=>1, artifacts=>$artifacts,
            artifact_lease_v1=>{durable=>1, guard=>{}, release=>sub { $released++ }}});
    };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        my $ctx = $_[2];
        $fallback++ if $ctx->{omit_optional_resource_v1};
        $ctx->{register_freshness_lease_v1}->({guard=>{}, is_current=>sub {0}, retry_without_optional_resource_v1=>1})
            unless $ctx->{omit_optional_resource_v1};
        $ctx->{register_resource_lease_v1}->({%{$ctx->{provider_artifact_lease_v1}}, resources=>[], artifacts=>$artifacts});
        return {id=>'third-party-native', program=>'/trusted/provider', spi_version=>3, resources=>[], artifacts=>$artifacts};
    };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        $starts++;
        is($released, 0, 'artifact survives a stale optional resource before scoring');
        $_[5]->({response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'reaped', valid=>1,
            v3_signals=>[{candidate_id=>'track-match', channel=>'rating', scope=>'global', score=>1, confidence=>1}]});
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.5}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result=shift });
    is($starts, 1, 'an already-stale optional resource never starts its native reader');
    is($fallback, 1, 'an already-stale optional resource requests the generic fallback');
    ok($result->[0]{by_candidate}{'track-match'}{weight} > 1, 'fresh fallback signals remain usable');
    is($released, 1, 'fallback releases the acquired artifact after its reader is reaped');
}
{
    no warnings 'redefine';
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    my ($released, $starts, $result) = (0, 0);
    my $artifacts = [{kind=>'fixture',path=>'/private/artifact'}];
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub {
        $_[3]->({available=>1, artifacts=>$artifacts,
            artifact_lease_v1=>{durable=>1, guard=>{}, release=>sub { $released++ }}});
    };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        my $ctx = $_[2];
        $ctx->{register_freshness_lease_v1}->({guard=>{}, is_current=>sub {1}, retry_without_optional_resource_v1=>1});
        $ctx->{register_resource_lease_v1}->({%{$ctx->{provider_artifact_lease_v1}}, resources=>[], artifacts=>$artifacts});
        return {id=>'third-party-native', program=>'/trusted/provider', spi_version=>3, resources=>[], artifacts=>$artifacts};
    };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        $starts++;
        $_[5]->({response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'unconfirmed', valid=>0});
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.5}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result=shift });
    is($starts, 1, 'an unconfirmed reader is not retried');
    is($released, 0, 'an unconfirmed reader retains its artifact lease');
    is_deeply($result, [], 'an unconfirmed reader contributes no guidance');
}
{
    no warnings 'redefine';
    my (@timers, $finish, $released, $starts, $result);
    local *Slim::Utils::Timers::setTimer = sub { push @timers, $_[2] };
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    my $artifacts = [{kind=>'fixture',path=>'/private/artifact'}];
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub {
        $_[3]->({available=>1, artifacts=>$artifacts,
            artifact_lease_v1=>{durable=>1, guard=>{}, release=>sub { $released++ }}});
    };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        my $ctx = $_[2];
        $ctx->{register_freshness_lease_v1}->({guard=>{}, is_current=>sub {1}, retry_without_optional_resource_v1=>1});
        $ctx->{register_resource_lease_v1}->({%{$ctx->{provider_artifact_lease_v1}}, resources=>[], artifacts=>$artifacts});
        return {id=>'third-party-native', program=>'/trusted/provider', spi_version=>3, resources=>[], artifacts=>$artifacts};
    };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub { $starts++; $finish=$_[5] };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.5}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result=shift });
    $timers[0]->();
    is_deeply($result, [], 'provider deadline returns neutral without waiting for the optional-resource retry');
    is($released || 0, 0, 'provider deadline retains the running reader artifact');
    $finish->({response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'reaped', valid=>0});
    is($starts, 1, 'a late failed reader does not trigger a retry after the deadline');
    is($released, 1, 'late reader reap proof releases the artifact once');
}
{
    no warnings 'redefine';
    my (@timers, $acquired, $released, $result, $started);
    local *Slim::Utils::Timers::setTimer = sub { push @timers, $_[2] };
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $acquired=$_[3] };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub { $started++; die 'must not start after timeout' };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}},
        policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.8}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result=shift });
    $timers[0]->();
    $acquired->({available=>1, artifacts=>[{kind=>'fixture',path=>'/private/artifact'}],
        artifact_lease_v1=>{durable=>1, guard=>{}, release=>sub { $released++ }}});
    is($started || 0, 0, 'late acquisition never starts a native reader');
    is($released || 0, 1, 'late acquisition releases its unconsumed private artifact');
}
{
    no warnings 'redefine';
    my ($released, $result, $received_lease);
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    my $artifacts = [{kind=>'fixture',path=>'/private/artifact'}];
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub {
        $_[3]->({available=>1, artifacts=>$artifacts,
            artifact_lease_v1=>{durable=>1, guard=>{}, release=>sub { $released++ }}});
    };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        my $lease = $_[2]{provider_artifact_lease_v1};
        $received_lease = $lease;
        $_[2]{register_resource_lease_v1}->({%$lease, resources=>[], artifacts=>$artifacts});
        return {id=>'third-party-native', program=>'/trusted/provider', spi_version=>3, resources=>[], artifacts=>$artifacts};
    };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        is($released || 0, 0, 'provider-owned artifact remains available while the native reader runs');
        $_[5]->({response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'reaped', valid=>1, signals=>[]});
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}},
        policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.8}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result=shift });
    ok($received_lease, 'native factory receives the provider-owned artifact lease');
    is($released || 0, 1, 'provider-owned artifact is released only after reader reap proof');
}
{
    no warnings 'redefine';
    my $built = 0;
    local *Plugins::BlissMixerLab::GuidanceProviderAdapter::build_job_context = sub { $built++; die 'unexpected' };
    my $result;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [], [], [], {}, sub { 1 }, sub { $result=shift });
    is($built, 0, 'disabled generic guidance does not prepare a job context');
    is_deeply($result, [], 'disabled generic guidance remains neutral');
}
{
    package TestTrackWithoutIdentity;
    sub url { 'file:///missing.flac' }
}
{
    no warnings 'redefine';
    my $acquired = 0;
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $acquired++ };
    my $result;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{provider=>{provider_id=>'third-party'}}], [],
        [bless({}, 'TestTrackWithoutIdentity')], {}, sub { 1 }, sub { $result=shift });
    is($acquired, 0, 'incomplete identities never reach provider acquisition');
    is_deeply($result, [], 'incomplete identities disable generic guidance without blocking the mix');
}
{
    no warnings 'redefine';
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    my ($acquisition_context, $factory_context, $native_request);
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $acquisition_context=$_[2]; $_[3]->({available=>1, artifacts=>[]}) };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub { $factory_context=$_[2]; {id=>'third-party-native', spi_version=>3} };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        my ($port, $config, $request, $effective, $provider, $done) = @_;
        $native_request=$request;
        $done->({valid=>1, v3_signals=>[{candidate_id=>'track-match', channel=>'rating',
            scope=>'global', score=>1, confidence=>1}]});
    };
    my $profiles;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[
            {key=>'rating_strength', guidance_channel=>'rating'}]}},
        resolved=>{valid=>1, enabled=>1, effective=>{rating_strength=>90}},
        policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.9}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $profiles = shift });
    ok($profiles->[0]{by_candidate}{'track-match'}{weight} > 1,
        'generic discovered provider is prepared, scored and converted into candidate weighting');
    ok($acquisition_context->{job_id}, 'acquisition receives the job identity before preparation');
    is($acquisition_context->{job_id}, $native_request->{job_id}, 'acquisition and native scoring use the same job identity');
    is_deeply($acquisition_context->{candidates}, $native_request->{candidates}, 'acquisition sees the actual candidate cohort');
    is_deeply($factory_context->{anchors}, $native_request->{anchors}, 'factory sees the native anchor identities');
    is($acquisition_context->{selected_channels}[0]{channel}, 'rating', 'acquisition sees the selected policy');
    is_deeply($native_request->{selected_channels}, $acquisition_context->{selected_channels},
        'native request retains the policies supplied to provider acquisition');
}
{
    no warnings 'redefine';
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub { {id=>'third-party-native', spi_version=>3,
        resources_v3=>[{kind=>'features', path=>'/trusted/features', access=>'read_only', consistency=>{kind=>'snapshot', generation=>'digest'}}]} };
    my $score_called = 0;
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub { $score_called++ };
    my $profiles;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}},
        policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.9}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $profiles = shift });
    is($score_called, 0, 'unleased snapshot is not handed to a native reader');
    is_deeply($profiles, [], 'unleased snapshot provider remains neutral');
}
{
    no warnings 'redefine';
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    my $resource = {kind=>'features', path=>'/trusted/features', access=>'read_only', consistency=>{kind=>'snapshot',generation=>'digest'}};
    my $released = 0;
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        my ($provider, $policy, $context) = @_;
        $context->{register_resource_lease_v1}->({durable=>1, guard=>{}, resources=>[$resource], artifacts=>[], release=>sub { $released++ }});
        return {id=>'third-party-native', spi_version=>3, resources=>[], artifacts=>[], resources_v3=>[$resource]};
    };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        my ($port, $config, $request, $effective, $provider, $done) = @_;
        $done->({response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'reaped', valid=>1,
            v3_signals=>[{candidate_id=>'track-match',channel=>'rating',scope=>'global',score=>1,confidence=>1}]});
    };
    my $profiles;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.9}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $profiles = shift });
    ok($profiles && @$profiles && $profiles->[0]{by_candidate}{'track-match'}{weight} > 1, 'a durably leased snapshot reaches candidate scoring');
    is($released, 1, 'confirmed reader reap releases the provider lease');
}
{
    no warnings 'redefine';
    my ($timer, $network_reply, $released, $profiles);
    local *Slim::Utils::Timers::setTimer = sub { $timer = $_[2] };
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    my $resource = {kind=>'features', path=>'/trusted/features', access=>'read_only', consistency=>{kind=>'snapshot',generation=>'digest'}};
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        $_[2]{register_resource_lease_v1}->({durable=>1, guard=>{}, resources=>[$resource], artifacts=>[], release=>sub { $released++ }});
        return {id=>'third-party-native', spi_version=>3, resources=>[], artifacts=>[], resources_v3=>[$resource]};
    };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub { $network_reply = $_[5] };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[]}},
        resolved=>{valid=>1, enabled=>1, effective=>{}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.9}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $profiles = shift });
    $timer->();
    is($released || 0, 0, 'client deadline does not release an in-flight reader lease');
    is_deeply($profiles, [], 'timed-out guidance is neutral');
    $network_reply->({response_version=>'guidance_host_response_v1', reader_lifecycle_v1=>'reaped', valid=>0});
    is($released, 1, 'a late confirmed reap releases the retained lease');
}
is_deeply(Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
    \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 }, undef, 0,
    'static weights', undef, 0, 0, undef, [$generic_profile],
), ['track-match'], 'unfamiliar bounded provider influences selection without provider-specific logic');
my $generic_target_profile = Plugins::BlissMixerLab::GenericGuidanceSelection::profile(
    'third-party', ['unmatched', 'track-match'],
    [{channel=>'related', policy=>'target_share', weight=>0.75, target_percent=>75}],
    {valid=>1, v3_signals=>[{candidate_id=>'track-match', channel=>'related',
        scope=>'global', score=>0.8, confidence=>1}]});
is_deeply(Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
    \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 }, undef, 0,
    'static weights', undef, 0, 0, undef, [$generic_target_profile],
), ['track-match'], 'unfamiliar target-share profile influences the existing Lab selector');
SKIP: {
    my $endpoint = $ENV{BLISS_LAB_V3_FIXTURE_URL};
    skip 'set BLISS_LAB_V3_FIXTURE_URL and BLISS_LAB_V3_PYTHON for the real mixer fixture', 7
        unless $endpoint && $ENV{BLISS_LAB_V3_PYTHON};
    require HTTP::Tiny;
    require Cwd;
    no warnings 'redefine';
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub { {
        id=>'third-party-native', spi_version=>3, program=>$ENV{BLISS_LAB_V3_PYTHON},
        argv=>[Cwd::abs_path('tests/fixtures/generic-v3-provider.py')], timeout_ms=>3000,
    } };
    my $native_fixture_response;
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        my ($port, $config, $request, $effective, $provider, $done) = @_;
        my $wire = Plugins::BlissMixerLab::Plugin::_guidanceHostPayload($config, $request, $effective, $provider);
        my $response = HTTP::Tiny->new(timeout=>5, no_proxy=>['127.0.0.1'])->post($endpoint, {
            headers=>{'content-type'=>'application/json'}, content=>JSON::XS->new->encode($wire),
        });
        $native_fixture_response = $response->{content};
        my $result = $response->{success} ? eval { JSON::PP::decode_json($response->{content}) } : undef;
        $done->($result || {valid=>0});
    };
    my $profiles;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[
            {key=>'rating_strength', guidance_channel=>'personal_rating'}]}},
        resolved=>{valid=>1, enabled=>1, effective=>{rating_strength=>90}},
        policies=>[{channel=>'personal_rating', policy=>'bounded_influence', weight=>0.25}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $profiles = shift });
    ok($profiles && @$profiles && $profiles->[0]{by_candidate}{'track-match'}{weight} > 1,
        'real mixer executes a third-party v3 provider and returns a boosted candidate');
    is($profiles->[0]{by_candidate}{'track-match'}{contributions}[0]{explanations}[0]{message_key},
        'rating.observed', 'real mixer preserves the third-party structured explanation');
    is($profiles->[0]{by_candidate}{'track-match'}{contributions}[0]{explanations}[0]{parameters}{host_weight},
        0.25, 'the real native provider receives the host-selected weight, not a reconstruction from settings');
    local $TestLog::DEBUG_ENABLED = 1;
    local @TestLog::DEBUG_LINES;
    my $observed_profiles;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[
            {key=>'rating_strength', guidance_channel=>'personal_rating'}]}},
        resolved=>{valid=>1, enabled=>1, effective=>{rating_strength=>75}}, mode=>'observe',
        policies=>[{channel=>'personal_rating', policy=>'target_share', weight=>0, target_percent=>75}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $observed_profiles = shift });
    is_deeply($observed_profiles, [], 'real native target-share observation does not influence selection');
    ok(scalar(grep { /Guidance observation:.*third-party.*personal_rating.*score=1\.000/ } @TestLog::DEBUG_LINES),
        'real native target-share observation logs the computed signal');
    diag('native response: ' . ($native_fixture_response || 'empty'))
        unless grep { /Guidance observation:.*third-party.*personal_rating.*score=1\.000/ } @TestLog::DEBUG_LINES;
    my $target_profiles;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[
            {key=>'rating_strength', guidance_channel=>'personal_rating'}]}},
        resolved=>{valid=>1, enabled=>1, effective=>{rating_strength=>75}},
        policies=>[{channel=>'personal_rating', policy=>'target_share', weight=>0.75, target_percent=>75}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $target_profiles = shift });
    ok($target_profiles && @$target_profiles && $target_profiles->[0]{by_candidate}{'track-match'}{weight} > 1,
        'real native target-share response produces a calibrated candidate profile');
    is_deeply(Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 }, undef, 0,
        'static weights', undef, 0, 0, undef, $target_profiles), ['track-match'],
        'the calibrated real-provider target changes selection inside the admitted pool');
}
SKIP: {
    my $endpoint = $ENV{BLISS_LAB_V3_FIXTURE_URL};
    my $binary = $ENV{BLISS_LAB_V3_LISTENBRAINZ};
    my $provider_root = $ENV{BLISS_LAB_V3_LISTENBRAINZ_LYRION};
    skip 'set the real mixer URL, native ListenBrainz binary and Lyrion provider checkout', 5
        unless $endpoint && $binary && $provider_root;
    require HTTP::Tiny;
    require Digest::SHA;
    my $provider_file = "$provider_root/ListenBrainzGuidance/Provider.pm";
    require $provider_file;
    my $descriptor = Plugins::ListenBrainzGuidance::Provider::guidance_provider_descriptor_v1();
    my $artifact_dir = tempdir(CLEANUP=>1);
    my $artifact = File::Spec->catfile($artifact_dir, 'evidence.json');
    my $evidence = JSON::PP::encode_json({schema_version=>1, edges=>[
        {source=>{kind=>'artist', id=>'seed-1'}, resolved_candidate_id=>'track-match', raw_score=>0.8, identity_confidence=>1},
        {source=>{kind=>'track', id=>'seed-1'}, resolved_candidate_id=>'track-match', raw_score=>0.5, identity_confidence=>1},
    ]});
    open my $artifact_fh, '>:raw', $artifact or die $!;
    print {$artifact_fh} $evidence or die $!;
    close $artifact_fh or die $!;
    my $sha = Digest::SHA::sha256_hex($evidence);
    my $provider = {provider_id=>'listenbrainz', available=>1, descriptor=>$descriptor,
        defaults=>{map { $_->{key} => $_->{factory_default} } @{$descriptor->{controls}}}};
    no warnings 'redefine';
    local *Plugins::BlissGuidance::Discovery::discover = sub { {providers=>[$provider]} };
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub { {
        id=>'listenbrainz-guidance', spi_version=>3, program=>$binary, timeout_ms=>10000,
        options=>{acquisition_mode=>'artifact'}, resources=>[],
        artifacts=>[{kind=>'resolved-lastfm-evidence-v1', path=>$artifact, sha256=>$sha}],
    } };
    my $last_response;
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        my ($port, $config, $request, $effective, $source, $done) = @_;
        my $wire = Plugins::BlissMixerLab::Plugin::_guidanceHostPayload($config, $request, $effective, $source);
        my $response = HTTP::Tiny->new(timeout=>15, no_proxy=>['127.0.0.1'])->post($endpoint, {
            headers=>{'content-type'=>'application/json'}, content=>JSON::XS->new->encode($wire),
        });
        $last_response = $response->{content};
        my $result = $response->{success} ? eval { JSON::PP::decode_json($response->{content}) } : undef;
        $done->($result || {valid=>0});
    };
    local $TestPrefs::values{'plugin.blissmixerlab'}{guidance_provider_state} = {
        schema_version=>1, providers=>{listenbrainz=>{enabled=>1, overrides=>{
            listenbrainz_artist_mode=>'bounded_influence', listenbrainz_artist_level=>80,
            listenbrainz_track_influence=>75}}}};
    my $contexts = Plugins::BlissMixerLab::Plugin::_genericGuidanceContexts();
    is(scalar @$contexts, 1, 'real ListenBrainz descriptor is discovered through the generic path');
    my $profiles;
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, $contexts,
        [TestTrack->new('seed-track',0,'Seed','Seed')], \@lastfm_track_candidates,
        {}, sub { 1 }, sub { $profiles = shift });
    ok($profiles && @$profiles && $profiles->[0]{by_candidate}{'track-match'},
        'real mixer and native ListenBrainz return a generic candidate profile')
        or diag('native response: ' . ($last_response || 'empty'));
    my $report = $profiles && @$profiles ? $profiles->[0]{similarity_report} : undef;
    is(Plugins::BlissMixerLab::GenericSimilarityPresentation::tier($report, 'track-match'), 'listenbrainz (a+t)',
        'real native artist and track evidence retains the compact tier');
    my $weight = $profiles && @$profiles ? $profiles->[0]{by_candidate}{'track-match'}{weight} : 0;
    cmp_ok(abs(($weight || 0) - 10 ** 1.175), '<', 1e-8,
        'real native evidence has the established combined weight');
    is_deeply(Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 }, undef, 0,
        'static weights', undef, 0, 0, undef, $profiles), ['track-match'],
        'real native guidance affects only the host-admitted candidates');
}
SKIP: {
    my $endpoint = $ENV{BLISS_LAB_V3_FIXTURE_URL};
    my $binary = $ENV{BLISS_LAB_V3_LASTFM};
    my $provider_root = $ENV{BLISS_LAB_V3_LASTFM_LYRION};
    skip 'set the real mixer URL, native Last.fm binary and Lyrion provider checkout', 5
        unless $endpoint && $binary && $provider_root;
    require HTTP::Tiny;
    require "$provider_root/LastFmGuidance/Provider.pm";
    my $descriptor = Plugins::LastFmGuidance::Provider::guidance_provider_descriptor_v1();
    my $cache_dir = tempdir(CLEANUP=>1);
    local $TestPrefs::values{'server'}{cachedir} = $cache_dir;
    local $TestPrefs::values{'plugin.guidancelastfm'}{source} = 'lastmix';
    no warnings 'redefine';
    local *Plugins::LastFmGuidance::Provider::_lastmix_available = sub { 1 };
    local *Plugins::LastFmGuidance::Provider::_lastmix_api_error = sub { '' };
    local *Plugins::LastFmGuidance::Provider::_provider_status_for_source = sub { {available=>1, program=>$binary} };
    local *Plugins::LastMix::LFM::getSimilarTracks = sub {
        $_[1]->({similartracks=>{track=>[{name=>'Matched', artist=>{name=>'Artist'}, match=>0.5}]}});
    };
    local *Plugins::LastMix::LFM::getSimilarArtists = sub {
        $_[1]->({similarartists=>{artist=>[{name=>'Artist', match=>0.8}]}});
    };
    my $artifact_path;
    local *TestRealLastFmProvider::guidance_provider_acquire_artifacts_v1 = sub {
        my ($class, $policy, $context, $done) = @_;
        Plugins::LastFmGuidance::Provider::guidance_provider_acquire_artifacts_v1($policy, $context, sub {
            my $result = shift; $artifact_path = $result->{artifacts}[0]{path} if @{$result->{artifacts} || []};
            $done->($result);
        });
    };
    local *TestRealLastFmProvider::guidance_provider_native_spi_config_v1 = sub {
        shift; Plugins::LastFmGuidance::Provider::guidance_provider_native_spi_config_v1(@_);
    };
    local *TestRealLastFmProvider::guidance_provider_process_environment_v1 = sub {
        shift; Plugins::LastFmGuidance::Provider::guidance_provider_process_environment_v1(@_);
    };
    my $provider = {provider_id=>'lastfm', module=>'TestRealLastFmProvider', available=>1, descriptor=>$descriptor};
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    my (@warnings, $acquisition_diagnostic, $factory_error);
    local *TestLog::warn = sub { push @warnings, $_[1] };
    my $real_acquire = \&Plugins::BlissGuidance::Discovery::acquire_artifacts;
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub {
        my ($provider, $policy, $context, $done) = @_;
        $real_acquire->($provider, $policy, $context, sub {
            my $result = shift;
            $acquisition_diagnostic = $result->{diagnostic};
            $done->($result);
        });
    };
    my $real_config = \&Plugins::BlissGuidance::Discovery::native_spi_config;
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        my $result = eval { $real_config->(@_) };
        if ($@) { $factory_error = $@; die $@ }
        return $result;
    };
    my ($existed_during_read, $last_response);
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync = sub {
        my ($port, $config, $request, $effective, $source, $done) = @_;
        $existed_during_read = -f $artifact_path;
        my $wire = Plugins::BlissMixerLab::Plugin::_guidanceHostPayload($config, $request, $effective, $source);
        my $response = HTTP::Tiny->new(timeout=>15, no_proxy=>['127.0.0.1'])->post($endpoint, {
            headers=>{'content-type'=>'application/json'}, content=>JSON::XS->new->encode($wire),
        });
        $last_response = $response->{content};
        my $result = $response->{success} ? eval { JSON::PP::decode_json($response->{content}) } : undef;
        $done->($result || {valid=>0});
    };
    my $profiles;
    my @lastfm_candidates = (@lastfm_track_candidates, TestTrack->new('seed-match',0,'Seed','Other'));
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{provider=>$provider,
        resolved=>{valid=>1, enabled=>1, effective=>{source=>'lastmix', lastfm_artist_mode=>'bounded_influence',
            lastfm_artist_level=>80, lastfm_track_influence=>75}},
        policies=>[{channel=>'lastfm_artist', policy=>'bounded_influence', weight=>0.8},
            {channel=>'lastfm_track', policy=>'bounded_influence', weight=>0.75}],
        scoring_options=>{lastfm_artist=>{signal_interpretation=>'positive_presence', confidence_handling=>'ignore', combination=>'independent'},
            lastfm_track=>{signal_interpretation=>'positive_score', confidence_handling=>'ignore', combination=>'independent'}},
    }], [TestTrack->new('seed-track',0,'Seed','Seed')], \@lastfm_candidates,
        {}, sub { 1 }, sub { $profiles = shift });
    ok($profiles && @$profiles && $profiles->[0]{by_candidate}{'track-match'},
        'real LastMix acquisition and native Last.fm run through the generic path')
        or diag('native response: ' . ($last_response || 'empty') . '; acquisition: ' . ($acquisition_diagnostic || '')
            . '; factory: ' . ($factory_error || '') . '; warnings: ' . join('; ', @warnings));
    my $report = $profiles && @$profiles ? $profiles->[0]{similarity_report} : undef;
    is(Plugins::BlissMixerLab::GenericSimilarityPresentation::tier($report, 'track-match'), 'last.fm (a+t)',
        'real LastMix artist and recording matches retain their compact tier');
    is(Plugins::BlissMixerLab::GenericSimilarityPresentation::tier($report, 'seed-match'), 'last.fm (a)',
        'frozen generic job preserves the legacy seed-artist match');
    ok($existed_during_read, 'provider artifact exists while the real native reader uses it');
    ok($artifact_path && !-e $artifact_path, 'provider artifact is released after native reader reap proof');
    SKIP: {
        my $api = $ENV{BLISS_LAB_V3_LASTFM_API_URL};
        my $mixer = $ENV{BLISS_LAB_V3_MIXER};
        skip 'set the local Last.fm fixture endpoint and one-shot mixer', 4 unless $api && $mixer;
        local $TestPrefs::values{'plugin.guidancelastfm'}{source} = 'api_key';
        local $TestPrefs::values{'plugin.guidancelastfm'}{api_key_source} = 'provider';
        local $TestPrefs::values{'plugin.guidancelastfm'}{api_key} = 'fixture-key';
        local @INC = (@INC, "$FindBin::Bin/../BlissMixerLab/SharedInventory/lib");
        my ($private_environment, $serialized_request);
        require POSIX;
        local *TestNativeGuidanceWorker::poll = sub {
            my $waited = waitpid($_[0]{pid}, POSIX::WNOHANG());
            return {state=>'running'} if $waited == 0;
            return {state=>'failed'} if $waited < 0 || $? != 0;
            return {state=>'completed'};
        };
        local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughOneShotAsync = sub {
            my ($config, $request, $effective, $source, $environment, $done) = @_;
            $private_environment = $environment;
            my $wire = eval { Plugins::BlissMixerLab::Plugin::_guidanceHostPayload($config, $request, $effective, $source) };
            unless ($wire) { diag('direct payload creation failed: ' . ($@ || 'unknown')); return $done->({valid=>0}) }
            $serialized_request = eval { JSON::PP::encode_json($wire) };
            diag('direct request encoding failed: ' . $@) if $@;
            my $worker = eval { Plugins::BlissMixerLab::GuidanceOneShot->start(work_dir=>$cache_dir,
                program=>$mixer, request=>$wire, environment=>$environment, spawn=>sub {
                    my %args = @_;
                    my $pid = fork();
                    die 'cannot fork test worker' unless defined $pid;
                    if (!$pid) {
                        open STDOUT, '>', $args{stdout_path} or POSIX::_exit(127);
                        open STDERR, '>', $args{stderr_path} or POSIX::_exit(127);
                        exec {$args{command}[0]} @{$args{command}};
                        POSIX::_exit(127);
                    }
                    return bless {pid=>$pid}, 'TestNativeGuidanceWorker';
                }) };
            unless ($worker) { diag('direct worker start failed: ' . ($@ || 'unknown')); return $done->({valid=>0}) }
            my $limit = Time::HiRes::time() + 15;
            my $result;
            while (Time::HiRes::time() < $limit) {
                $result = eval { $worker->poll };
                unless ($result) { diag('direct worker poll failed: ' . ($@ || 'unknown')); last }
                last unless ($result->{state} || '') eq 'running';
                Time::HiRes::sleep(0.05);
            }
            diag('direct worker result: ' . JSON::PP::encode_json($result)) if !$result || !ref($result->{response}) || !$result->{response}{valid};
            $done->($result && ref($result->{response}) eq 'HASH' ? $result->{response} : {valid=>0});
        };
        my $direct_profiles;
        Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{provider=>$provider,
            resolved=>{valid=>1, enabled=>1, effective=>{source=>'api_key', lastfm_artist_mode=>'bounded_influence',
                lastfm_artist_level=>80, lastfm_track_influence=>75}},
            policies=>[{channel=>'lastfm_artist', policy=>'bounded_influence', weight=>0.8},
                {channel=>'lastfm_track', policy=>'bounded_influence', weight=>0.75}],
            scoring_options=>{lastfm_artist=>{signal_interpretation=>'positive_presence', confidence_handling=>'ignore', combination=>'independent'},
                lastfm_track=>{signal_interpretation=>'positive_score', confidence_handling=>'ignore', combination=>'independent'}},
        }], [TestTrack->new('seed-track',0,'Seed','Seed')], \@lastfm_candidates,
            {api_endpoint=>$api}, sub { 1 }, sub { $direct_profiles = shift });
        is($private_environment->{BLISS_GUIDANCE_LASTFM_API_KEY}, 'fixture-key',
            'direct Last.fm receives its API key in the private worker environment');
        unlike($serialized_request || '', qr/fixture-key/, 'the API key is absent from the native request');
        my $direct_report = $direct_profiles && @$direct_profiles ? $direct_profiles->[0]{similarity_report} : undef;
        is(Plugins::BlissMixerLab::GenericSimilarityPresentation::tier($direct_report, 'track-match'), 'last.fm (a+t)',
            'real direct Last.fm artist and track acquisition influences the generic profile');
        is(Plugins::BlissMixerLab::GenericSimilarityPresentation::tier($direct_report, 'seed-match'), 'last.fm (a)',
            'real direct Last.fm retains seed-artist continuity');
    }
}
{
    local $TestLog::DEBUG_ENABLED = 1;
    local @TestLog::DEBUG_LINES;
    no warnings 'redefine';
    local *Slim::Utils::Strings::string = sub { return {RATING_LABEL=>'Personal rating', RATING_MESSAGE=>'Rated %{stars} stars'}->{$_[0]} };
    Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 }, undef, 0,
        'static weights', undef, 0, 0, undef, [$generic_profile]);
    ok(scalar(grep { /Guidance third-party: Personal rating=\+0\.900 \(Rated 4 stars\); weight=8\.000/ } @TestLog::DEBUG_LINES),
        'generic provider, localized channel and explanation are visible in debug output');
}
is_deeply(Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
    \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 },
    {mbid => {}, name => {'artist|matched' => 1}}, 100,
    'static weights', undef, 0, 0, $lb_profile,
), ['track-match'], 'Last.fm and ListenBrainz can contribute to the same selection');
{
    local $TestLog::DEBUG_ENABLED = 1;
    local @TestLog::DEBUG_LINES;
    Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates, 1, 0, undef, 0, sub { 0.5 },
        {mbid => {}, name => {'artist|matched' => 1}}, 100,
        'static weights', undef, 0, 0, $lb_profile,
    );
    ok(scalar(grep { /Diagnostics:.*Last\.fm-track=.*ListenBrainz-artist=/ } @TestLog::DEBUG_LINES),
        'diagnostics report both providers when both contribute');
}
is_deeply(
    Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@lastfm_track_candidates,
        1,
        0,
        undef,
        undef,
        sub { 0.5 },
        {mbid => {}, name => {'artist|matched' => 1}},
        100,
        'static weights',
    ),
    ['track-match'],
    'Last.fm recording evidence can promote a matching Bliss candidate',
);
is(
    $Plugins::BlissMixer::CandidateSelection::calls[-1][2],
    0,
    'Lab delegates candidate selection to the upstream component',
);
my @artist_influence_candidates = (
    TestTrack->new('artist-unmatched', 0, 'Other artist', 'Other'),
    TestTrack->new('artist-endorsed', 0, 'Endorsed artist', 'Endorsed'),
);
my $artist_influence_result = Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@artist_influence_candidates,
        1,
        0,
        {'endorsed artist' => 1},
        0,
        sub { 0.5 },
        undef,
        0,
        'static weights',
        undef,
        25,
    );
is_deeply(
    $artist_influence_result,
    ['artist-endorsed'],
    'bounded Last.fm artist influence promotes an endorsed candidate without target-share weighting',
);
is($Plugins::BlissMixer::CandidateSelection::calls[-1][4], 0,
    'bounded artist influence disables upstream target-share weighting');
is(
    Plugins::BlissMixerLab::Plugin::_lastfmArtistWeightForDiagnostics(
        { lastfm_weight => 1, lastfm_artist_weight => 7.943 }, 90
    ),
    7.943,
    'bounded artist diagnostics retain the Lab callback multiplier after upstream resets the generic field',
);
is(
    Plugins::BlissMixerLab::Plugin::_lastfmArtistWeightForDiagnostics(
        { lastfm_weight => 3.25, lastfm_artist_weight => 7.943 }, 0
    ),
    3.25,
    'target-share diagnostics retain the upstream generic artist multiplier',
);
is_deeply(
    Plugins::BlissMixerLab::Plugin::_candidateSelectionSummaryDetails(
        [
            { playcount => 0, lastfm_artist_match => 1 },
            { playcount => 2, lastfm_artist_match => 1 },
            { playcount => 3, lastfm_artist_match => 1 },
            { playcount => 8 },
        ],
        {
            effective_playcount_influence => -80,
            unknown_playcounts => 0,
        },
        20,
        { 'endorsed artist' => 1 },
        90,
        0,
        0,
        25,
        -80,
        {
            active => 1,
            last_played_influence => -60,
            last_played_horizon_days => 180,
            known_last_played => 20,
            library_age_influence => 70,
            library_age_horizon_days => 365,
            known_library_age => 20,
        },
    ),
    [
        'Last.fm artists=3/20 (bounded-influence=90%)',
        'Last.fm tracks=0/20 (influence=25%)',
        'play-count (influence=-80, min/median/max=0/2.5/8, unknown=0)',
        'last-played (influence=-60, horizon=180d, known=20)',
        'library-age (influence=+70, horizon=365d, known=20)',
    ],
    'candidate-selection summary groups each guidance source with its values',
);
is_deeply(
    Plugins::BlissMixerLab::Plugin::_candidateSelectionSummaryDetails(
        [], { endorsed_count => 0 }, 20,
        { 'endorsed artist' => 1 },
        0, 75, 0, 0, 0, undef,
    ),
    ['Last.fm artists=0/20 (target-share=75%)'],
    'target-share summary retains the compact original-style artist fragment',
);

my @local_signal_candidates = (
    TestTrack->new('heard-recently', 0, 'Artist', 'Recent'),
    TestTrack->new('heard-long-ago', 0, 'Artist', 'Long ago'),
);
my $localSignals = Plugins::BlissMixerLab::LocalLibrarySignals::prepare(
    \@local_signal_candidates,
    -100,
    0,
    sub {
        return {
            'heard-recently' => { lastPlayed => 2000 * 86400 },
            'heard-long-ago' => { lastPlayed => 1000 * 86400 },
        };
    },
    3000 * 86400,
    180,
    365,
);
is_deeply(
    Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@local_signal_candidates,
        1,
        0,
        undef,
        undef,
        sub { 0.5 },
        undef,
        0,
        'static weights',
        $localSignals,
    ),
    ['heard-long-ago'],
    'Lab applies last-played guidance through the shared candidate selector callback',
);

my $providerSignals = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_signals(
    \@local_signal_candidates,
    { playcount_influence => -80, last_played_influence => 0, library_age_influence => 0 },
    [
        { candidate_id => 'heard-recently', channel => 'playcount', score => 1, observation => { playcount => 12 } },
        { candidate_id => 'heard-long-ago', channel => 'playcount', score => -1, observation => { playcount => 0 } },
    ],
    3000 * 86400,
);
my $candidate_selection_call_count = scalar @Plugins::BlissMixer::CandidateSelection::calls;
is_deeply(
    Plugins::BlissMixerLab::Plugin::_selectWeightedCandidates(
        \@local_signal_candidates,
        1,
        -80,
        undef,
        undef,
        sub { 0.5 },
        undef,
        0,
        'static weights',
        $providerSignals,
        0,
        1,
    ),
    ['heard-long-ago'],
    'provider play-count guidance reranks the bounded DSTM pool',
);
is(
    $Plugins::BlissMixer::CandidateSelection::calls[$candidate_selection_call_count]->[2],
    0,
    'provider mode prevents the legacy upstream play-count factor from being applied twice',
);

my $legacy_log_profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_signals(
    [TestTrack->new('library-signal-fixture', 0, 'Fixture Artist', 'Fixture Title')],
    { playcount_influence => -80, last_played_influence => -60, library_age_influence => 70 },
    [
        { candidate_id => 'library-signal-fixture', channel => 'playcount', score => -1, observation => { playcount => 0 } },
        { candidate_id => 'library-signal-fixture', channel => 'last_played', score => -1, observation => { last_played => 0 } },
        { candidate_id => 'library-signal-fixture', channel => 'library_age', score => 0.5, observation => { added => 1_700_000_000 } },
    ],
    1_800_000_000,
);
my $native_log_profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_native_result(
    [TestTrack->new('library-signal-fixture', 0, 'Fixture Artist', 'Fixture Title')],
    { playcount_influence => -80, last_played_influence => -60, library_age_influence => 70 },
    {
        valid => 1,
        signals => [
            { candidate_id => 'library-signal-fixture', channel => 'playcount', score => -1, observation => { playcount => 0 } },
            { candidate_id => 'library-signal-fixture', channel => 'last_played', score => -1, observation => { last_played => 0 } },
            { candidate_id => 'library-signal-fixture', channel => 'library_age', score => 0.5, observation => { added => 1_700_000_000 } },
        ],
        selection_trace => {
            trace_version => 'selection_trace_v1', provider_id => 'library-signals-guidance',
            host => 'bliss-mixer', policy => {}, candidates => [],
        },
    },
    1_800_000_000,
);
my $fixture_track = TestTrack->new('library-signal-fixture', 0, 'Fixture Artist', 'Fixture Title');
my $legacy_fixture_values = Plugins::BlissMixerLab::GuidanceProviderAdapter::for_track(
    $legacy_log_profile, $fixture_track,
);
my $native_fixture_values = Plugins::BlissMixerLab::GuidanceProviderAdapter::for_track(
    $native_log_profile, $fixture_track,
);
my $legacy_fixture_lines = Plugins::BlissMixerLab::Plugin::_selectionLogLines(
    [{ track => $fixture_track, rank => 1, endorsed => 0, track_support => 0, %$legacy_fixture_values }],
    20, 1, 1, 1,
);
my $native_fixture_lines = Plugins::BlissMixerLab::Plugin::_selectionLogLines(
    [{ track => $fixture_track, rank => 1, endorsed => 0, track_support => 0, %$native_fixture_values }],
    20, 1, 1, 1,
);
is(join("\n", @$native_fixture_lines), join("\n", @$legacy_fixture_lines),
    'Library Signals native-host trace preserves existing Lab selection logs byte-for-byte');

is(
    Plugins::BlissMixerLab::Plugin::_guidanceSourceDebugLine({
        guidance_source_provenance => {
            provider_id => 'library-signals-guidance',
            source_by_channel => {
                playcount => 'alternative_play_count',
                last_played => 'alternative_play_count',
                library_age => 'lyrion',
            },
        },
    }),
    'Guidance sources: provider=library-signals-guidance, play-count=Alternative Play Count, last-played=Alternative Play Count, library-age=Lyrion.',
    'Lab renders provider provenance as one additional stable debug line',
);
is(
    Plugins::BlissMixerLab::Plugin::_guidanceSourceDebugLine({}),
    undef,
    'Lab omits the source debug line when an older provider returns no provenance',
);

is(Plugins::BlissMixerLab::Plugin::_databaseRefreshAction(1, 1, 'old', 'new', 0),
    'defer', 'database refresh is deferred while upstream analysis is running');
is(Plugins::BlissMixerLab::Plugin::_databaseRefreshAction(1, 1, 'same', 'same', 0),
    'none', 'analysis alone does not interrupt an existing mixer');
is(Plugins::BlissMixerLab::Plugin::_databaseRefreshAction(0, 1, 'old', 'new', 0),
    'restart', 'a database change outside analysis refreshes the mixer');
is(Plugins::BlissMixerLab::Plugin::_databaseRefreshAction(0, 1, 'same', 'same', 1),
    'restart', 'a deferred refresh runs once after analysis finishes');
is(Plugins::BlissMixerLab::Plugin::_databaseRefreshAction(1, 0, 'old', 'new', 0),
    'none', 'analysis does not prevent an unavailable mixer from starting');

my $selection_log_lines = Plugins::BlissMixerLab::Plugin::_selectionLogLines(
    [
        {
            track => TestTrack->new('bliss-only', 13, 'Ten Years After', 'Here They Come'),
            playcount => 13,
            rank => 2,
            weight => 0.580,
            endorsed => 0,
            track_support => 0,
        },
        {
            track => TestTrack->new('artist-match', 8, 'The Stills-Young Band', 'Midnight on the Bay'),
            playcount => 8,
            rank => 6,
            weight => 3.250,
            endorsed => 1,
            track_support => 0,
        },
        {
            track => TestTrack->new('track-match', 3, 'Johnny Cash', 'You Are My Sunshine'),
            playcount => 3,
            rank => 18,
            weight => 16.965,
            endorsed => 1,
            track_support => 0.765,
        },
        {
            track => TestTrack->new('track-only', 0, 'Track Artist', 'Track Title'),
            playcount => 0,
            rank => 20,
            weight => 2.000,
            endorsed => 0,
            track_support => 0.500,
        },
    ],
    20,
    1,
);
is_deeply(
    Plugins::BlissMixerLab::Plugin::_selectionLogLines([
        {track=>TestTrack->new('baseline-a',0,'Artist','Title'),rank=>1,playcount=>0,endorsed=>0},
        {track=>TestTrack->new('baseline-b',12,'Artist2','Title2'),rank=>20,playcount=>12,endorsed=>1,track_support=>0.5},
    ],20,1,1,0),
    [
        '  Artist - Title',
        '    [ similarity-rank  1/20 |   bliss-only    | last-played=never      | playcount= 0 ]',
        '  Artist2 - Title2',
        '    [ similarity-rank 20/20 |  last.fm (a+t)  | last-played=unknown    | playcount=12 ]',
    ],
    'full selection log bodies match the released main-branch formatter',
);
is_deeply(
    Plugins::BlissMixerLab::Plugin::_candidateSelectionSummaryDetails(
        [{playcount=>0,lastfm_artist_match=>1,listenbrainz_artist_match=>1},
         {playcount=>12,listenbrainz_track_match=>1}],
        {unknown_playcounts=>1,endorsed_count=>1},20,{artist=>1},80,0,1,75,-70,
        {active=>1,last_played_influence=>-40,last_played_horizon_days=>180,known_last_played=>19,
         library_age_influence=>30,library_age_horizon_days=>365,known_library_age=>20},
        {artist=>{},artist_strategy=>'bounded_influence',artist_level=>75,track_level=>75},
    ),
    [
        'Last.fm artists=1/20 (bounded-influence=80%)',
        'Last.fm tracks=1/20 (influence=75%)',
        'ListenBrainz artists=1/20 (bounded-influence=75%)',
        'ListenBrainz tracks=1/20 (influence=75%)',
        'play-count (influence=-70, min/median/max=0/6.0/12, unknown=1)',
        'last-played (influence=-40, horizon=180d, known=19)',
        'library-age (influence=+30, horizon=365d, known=20)',
    ],
    'complete simultaneous-provider summary matches the released main-branch formatter',
);
is(scalar @$selection_log_lines, 8,
    'selection log emits a title and metadata line for each candidate');
like($selection_log_lines->[0], qr/^  Ten Years After - Here They Come$/,
    'selection log starts with the candidate title');
like($selection_log_lines->[1], qr/^    \[ .*bliss-only.* \| playcount=/,
    'selection metadata retains the Bliss-only tier and play count');
like($selection_log_lines->[3], qr/last\.fm \(a\)/,
    'selection metadata marks artist endorsement');
like($selection_log_lines->[5], qr/last\.fm \(a\+t\)/,
    'selection metadata distinguishes recording plus artist evidence');
like($selection_log_lines->[7], qr/last\.fm \(t\)/,
    'selection metadata marks recording-only endorsement');
like($selection_log_lines->[1], qr/similarity-rank\s+2\/20 .* \]$/,
    'selection metadata keeps the historical space before the closing bracket');
unlike(join("\n", @$selection_log_lines), qr/(?:track-support|weight=)/,
    'informational selection rows omit numeric implementation diagnostics');
my ($leftTierPadding, $rightTierPadding) =
    $selection_log_lines->[1] =~ /^    \[.*?\|(\s*)bliss-only(\s*)\|/;
ok(length($leftTierPadding) > 1 && length($rightTierPadding) > 1,
    'the shorter Bliss-only label has visible padding on both sides');
cmp_ok(abs(length($leftTierPadding) - length($rightTierPadding)), '<=', 1,
    'the evidence label is centered using the historical algorithm');
my @first_pipes;
my @second_pipes;
my @third_pipes;
my @fourth_pipes;
while ($selection_log_lines->[1] =~ /\|/g) { push @first_pipes, pos($selection_log_lines->[1]) }
while ($selection_log_lines->[3] =~ /\|/g) { push @second_pipes, pos($selection_log_lines->[3]) }
while ($selection_log_lines->[5] =~ /\|/g) { push @third_pipes, pos($selection_log_lines->[5]) }
while ($selection_log_lines->[7] =~ /\|/g) { push @fourth_pipes, pos($selection_log_lines->[7]) }
is_deeply(\@first_pipes, \@second_pipes,
    'combined selection log pipe separators align between Bliss and artist tiers');
is_deeply(\@first_pipes, \@third_pipes,
    'combined selection log pipe separators align for combined evidence');
is_deeply(\@first_pipes, \@fourth_pipes,
    'combined selection log pipe separators align for track evidence too');

my $artist_only_log = Plugins::BlissMixerLab::Plugin::_selectionLogLines(
    [{
        track => TestTrack->new('artist-only', 0, 'Artist', 'Title'),
        rank => 7,
        endorsed => 1,
    }],
    20,
    0,
);
is($artist_only_log->[0], '  Artist - Title',
    'artist-only output starts with the candidate title');
like($artist_only_log->[1],
    qr/^    \[.*\|\s*last\.fm \(a\)\s*\]$/,
    'artist-only metadata retains the historical centered two-column layout');

is_deeply(
    Plugins::BlissMixerLab::Plugin::_genreGroups(),
    [['Rock', 'Hard Rock'], ['Jazz*'], ['Ambient']],
    'genre groups are inherited from BlissMixer and trimmed without losing patterns',
);

my $native_guidance_payload = Plugins::BlissMixerLab::Plugin::_guidanceHostPayload(
    {
        id => 'library-signals-guidance',
        program => '/trusted/bliss-guidance-library-signals',
        options => { as_of_unix_seconds => 1_000 },
        artifacts => [{ kind => 'eligible-candidate-identities-v1', path => '/trusted/candidates.json', sha256 => ('a' x 64) }],
        resources => [{ kind => 'lms-persist-sqlite-v1', path => '/trusted/persist.db', access => 'read_only' }],
        timeout_ms => 500,
    },
    {
        job_id => 'blissmixerlab',
        request_id => 'dstm-candidate-pool',
        anchors => [{
            anchor_id => 'seed-1', candidate_id => 'file:///music/seed.flac',
            title => 'Seed', artist => 'Seed Artist', artist_mbids => [],
        }],
        context => { scope => 'global', left_anchor_id => undef, right_anchor_id => undef, context_track_ids => [] },
        candidates => [{ candidate_id => 'file:///music/example.flac', lms_urlmd5 => 'aabbcc' }],
    },
    { playcount_influence => -80 },
);
my $blocked_resource_result;
eval { Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync(12001, {
    id=>'third-party', resources_v3=>[{kind=>'features', path=>'/trusted/features', access=>'read_only',
        consistency=>{kind=>'snapshot',generation=>'digest'}}],
}, {}, {}, {}, sub { $blocked_resource_result = shift }); 1 };
ok(defined($blocked_resource_result) && !$blocked_resource_result->{valid}
    && $blocked_resource_result->{diagnostic} =~ /lease/,
    'all native score paths fail closed for an immutable resource without a reader lease');
is($native_guidance_payload->{request_version}, 'guidance_host_request_v1',
    'Lab identifies the native guidance-host request version');
is($native_guidance_payload->{provider}{provider_id}, 'library-signals-guidance',
    'Lab forwards only the resolved trusted provider identity');
is_deeply($native_guidance_payload->{policy}, { playcount_influence => -80 },
    'Lab forwards host-owned policy facts for the native selection trace');
is_deeply($native_guidance_payload->{anchors}, [{
        anchor_id => 'seed-1', candidate_id => 'file:///music/seed.flac',
        title => 'Seed', artist => 'Seed Artist', artist_mbids => [],
    }],
    'Lab forwards frozen source anchors to native provider preparation');
is_deeply($native_guidance_payload->{candidates},
    [{ candidate_id => 'file:///music/example.flac', lms_urlmd5 => 'aabbcc' }],
    'Lab sends the same bounded candidate batch to the native host');
unlike(JSON::PP::encode_json($native_guidance_payload), qr/test-secret/,
    'the direct Last.fm API key never enters the native guidance payload');

my $v3_guidance_payload = Plugins::BlissMixerLab::Plugin::_guidanceHostPayload(
    { id => 'third-party-provider', program => '/trusted/provider', spi_version => 3,
      resources_v3=>[{kind=>'features', path=>'/trusted/features', access=>'read_only', consistency=>{kind=>'snapshot', generation=>'sha256:abc'}}] },
    {}, { rating_influence => 70 },
    { descriptor => { controls => [{key=>'rating_influence', guidance_channel=>'personal_rating'}] } },
);
my $foreign_boolean_payload = Plugins::BlissMixerLab::Plugin::_guidanceHostPayload(
    {spi_version=>3, options=>{nested=>[JSON::PP::true, JSON::PP::false]}}, {}, {}, {});
my $foreign_boolean_json = eval { JSON::XS->new->encode($foreign_boolean_payload) };
ok(defined($foreign_boolean_json), 'provider JSON::PP booleans serialize through the Lab JSON::XS transport');
like($foreign_boolean_json || '', qr/"nested":\[true,false\]/, 'nested boolean values retain their JSON type');
is_deeply($v3_guidance_payload->{policy}{selected_channels},
    [{channel=>'personal_rating', policy=>'bounded_influence', weight=>0.7}],
    'Lab derives v3 channel choices from resolved host settings and provider metadata');
my $explicit_policies = [{channel=>'personal_rating', policy=>'bounded_influence', weight=>0.25}];
my $explicit_payload = Plugins::BlissMixerLab::Plugin::_guidanceHostPayload(
    {spi_version=>3}, {selected_channels=>$explicit_policies}, {rating_influence=>70},
    {descriptor=>{controls=>[{key=>'rating_influence', guidance_channel=>'personal_rating'},
        {key=>'other', guidance_channel=>'unselected'}]}});
is_deeply($explicit_payload->{policy}{selected_channels}, $explicit_policies,
    'explicit host-selected policies reach the native host without reconstruction from settings');
my $empty_payload = Plugins::BlissMixerLab::Plugin::_guidanceHostPayload(
    {spi_version=>3}, {selected_channels=>[]}, {rating_influence=>70},
    {descriptor=>{controls=>[{key=>'rating_influence', guidance_channel=>'personal_rating'}]}});
is_deeply($empty_payload->{policy}{selected_channels}, [],
    'an explicitly empty selection does not activate a channel from provider settings');
is_deeply($v3_guidance_payload->{provider}{resources_v3}, [{kind=>'features', path=>'/trusted/features',
    access=>'read_only', consistency=>{kind=>'snapshot', generation=>'sha256:abc'}}],
    'Lab transports the snapshot and exact generation to the native host');

my $stringified_influences = {
    playcount_influence => '-70',
    album_playcount_influence => '-30',
    artist_last_played_influence => '-10',
    artist_identity_mode => 'primary_artist',
};
Plugins::BlissMixerLab::GuidanceProviderAdapter::has_active_influence($stringified_influences);
require JSON::XS;
my $serialized_policy = JSON::XS->new->encode(
    Plugins::BlissMixerLab::Plugin::_guidanceHostPayload({}, {}, $stringified_influences)->{policy}
);
like($serialized_policy, qr/"playcount_influence":-70(?:[,}])/, 'play-count influence remains a JSON number after influence detection');
like($serialized_policy, qr/"album_playcount_influence":-30(?:[,}])/, 'album influence remains a JSON number after influence detection');
like($serialized_policy, qr/"artist_last_played_influence":-10(?:[,}])/, 'artist influence remains a JSON number after influence detection');
like($serialized_policy, qr/"artist_identity_mode":"primary_artist"/, 'provider identity policy remains a JSON string');
is($stringified_influences->{album_playcount_influence}, '-30', 'building the wire policy does not mutate the resolved settings');

Plugins::BlissMixerLab::Plugin::_dispatchGuidanceDiagnostics(
    {
        available => 1,
        module => 'Plugins::LastFmGuidance::Plugin',
    },
    {
        diagnostics => { details => { log_events_v1 => [{
            event_version => 'guidance_log_event_v1', level => 'info',
            phase => 'prepare', event => 'lastfm_prepare_completed',
            provider_id => 'lastfm-guidance',
        }] } },
    },
);
is($Plugins::LastFmGuidance::Plugin::log_events[0]->{event},
    'lastfm_prepare_completed',
    'Lab returns native provider log events to the owning provider plugin');
is($Plugins::LastFmGuidance::Plugin::log_events[1]->{host}, 'bliss-mixer-lab',
    'Lab supplies bounded host context to the provider log hook');

my $menu_track = TestTrack->new('seed.flac', 0, 'Seed Artist', 'Seed Title');
my $create_track = Plugins::BlissMixerLab::Plugin::trackInfoHandler(
    undef, undef, $menu_track,
);
is($create_track->{name}, 'BLISSMIXERLAB_CREATE_MIX',
    'track menu exposes Create bliss mix (Lab)');
is_deeply($create_track->{jive}{actions}{go}{cmd}, ['blissmixerlab', 'mix'],
    'Lab mix action uses the sidecar command namespace');
is($create_track->{jive}{actions}{go}{params}{track_id}, 42,
    'track mix action forwards the track id');

my $create_album = Plugins::BlissMixerLab::Plugin::_objectInfoHandler(
    'album', undef, undef, $menu_track,
);
is($create_album->{jive}{actions}{go}{params}{album_id}, 42,
    'album mix action forwards the album id');
my $create_artist = Plugins::BlissMixerLab::Plugin::_objectInfoHandler(
    'artist', undef, undef, $menu_track,
);
is($create_artist->{jive}{actions}{go}{params}{artist_id}, 42,
    'artist mix action forwards the artist id');

my $similar = Plugins::BlissMixerLab::Plugin::similarTracksHandler(
    undef, undef, $menu_track,
);
is($similar->{name}, 'BLISSMIXERLAB_SIMILAR_TRACKS',
    'track menu exposes Similar tracks (Lab)');
is_deeply($similar->{jive}{actions}{go}{cmd}, ['blissmixerlab', 'list'],
    'Lab similarity action uses the sidecar command namespace');
is($similar->{jive}{actions}{go}{params}{byArtist}, 0,
    'general similarity action does not restrict the artist');

my $similar_artist = Plugins::BlissMixerLab::Plugin::similarTracksByArtistHandler(
    undef, undef, $menu_track,
);
is($similar_artist->{name}, 'BLISSMIXERLAB_SIMILAR_TRACKS_BY_ARTIST',
    'track menu exposes Similar tracks by artist (Lab)');
is($similar_artist->{jive}{actions}{go}{params}{byArtist}, 1,
    'artist similarity action carries its artist restriction');
is($similar_artist->{player}{modeParams}{byArtist}, 1,
    'artist restriction is also retained for classic-player navigation');

my $list_data = JSON::PP::decode_json(
    Plugins::BlissMixerLab::Plugin::_getListData($menu_track, 50, 1, 1),
);
is($list_data->{track}, 'seed.flac',
    'similarity request sends the seed path relative to the music folder');
is($list_data->{adaptiveweights}, 1,
    'similarity request respects the configured adaptive strategy');
is($list_data->{learnedblend}, 50,
    'similarity request includes the learned-matrix influence');
is($list_data->{byartist}, 1,
    'similarity request forwards the same-artist restriction');
is($list_data->{filterxmas}, 1,
    'similarity request inherits the upstream Christmas filter');

my $general_request = TestRequest->new({byArtist => 0});
my $artist_request = TestRequest->new({byArtist => 1});
is(
    Plugins::BlissMixerLab::Plugin::_interactiveActionName(
        $general_request, 'mix',
    ),
    'Create bliss mix (Lab)',
    'interactive logging names the Lab mix action',
);
is(
    Plugins::BlissMixerLab::Plugin::_interactiveActionName(
        $general_request, 'list',
    ),
    'Similar tracks (Lab)',
    'interactive logging names the general Lab similarity action',
);
is(
    Plugins::BlissMixerLab::Plugin::_interactiveActionName(
        $artist_request, 'list',
    ),
    'Similar tracks by artist (Lab)',
    'interactive logging names the same-artist Lab similarity action',
);

$Plugins::BlissMixerLab::Survey::matrix_path = undef;
my ($list_strategy, $list_uses_static) =
    Plugins::BlissMixerLab::Plugin::_interactiveStrategy(
        $artist_request, 'list', [$menu_track],
    );
like($list_strategy, qr/static weights.*same artist only.*no learned matrix/,
    'similarity logging reports its effective static fallback accurately');
is($list_uses_static, 1,
    'static fallback is marked for configured-weight logging');

my $strategy_matrix_dir = tempdir(CLEANUP => 1);
my $strategy_matrix = File::Spec->catfile($strategy_matrix_dir, 'matrix.json');
open my $strategy_matrix_fh, '>', $strategy_matrix
    or die "Cannot create $strategy_matrix: $!";
print {$strategy_matrix_fh} "{}\n";
close $strategy_matrix_fh;
$Plugins::BlissMixerLab::Survey::matrix_path = $strategy_matrix;
($list_strategy, $list_uses_static) =
    Plugins::BlissMixerLab::Plugin::_interactiveStrategy(
        $general_request, 'list', [$menu_track],
    );
like($list_strategy, qr/learned matrix.*all artists.*single-seed/,
    'similarity logging reports learned-matrix selection accurately');
is($list_uses_static, 0,
    'learned-matrix selection does not claim to use static weights');
$Plugins::BlissMixerLab::Survey::matrix_path = undef;

is(Plugins::BlissMixerLab::Plugin->title(), 'BlissMixerLab',
    'plugin identity remains distinct from upstream');

my $migration_dir = tempdir(CLEANUP => 1);
my $legacy_matrix = File::Spec->catfile($migration_dir, 'blissmixer-lab-matrix.json');
my $canonical_matrix = File::Spec->catfile($migration_dir, 'learned_matrix.json');
open my $legacy_fh, '>', $legacy_matrix or die "Cannot create $legacy_matrix: $!";
print {$legacy_fh} "legacy matrix\n";
close $legacy_fh;
is(
    Plugins::BlissMixerLab::Plugin::_migrateLearningFile(
        $legacy_matrix, $canonical_matrix,
    ),
    'migrated',
    'an Lab-specific learning file is migrated to its canonical filename',
);
ok(-e $canonical_matrix, 'the migrated canonical learning file exists');
ok(!-e $legacy_matrix, 'the successfully migrated legacy file is gone');

open my $canonical_fh, '>', $canonical_matrix
    or die "Cannot replace $canonical_matrix: $!";
print {$canonical_fh} "canonical matrix\n";
close $canonical_fh;
open $legacy_fh, '>', $legacy_matrix or die "Cannot recreate $legacy_matrix: $!";
print {$legacy_fh} "other matrix\n";
close $legacy_fh;
is(
    Plugins::BlissMixerLab::Plugin::_migrateLearningFile(
        $legacy_matrix, $canonical_matrix,
    ),
    'conflict',
    'an existing canonical learning file is never overwritten',
);
ok(-e $legacy_matrix, 'a conflicting legacy file is left untouched');

{
    package TestGuidanceAsyncHttp;
    sub post { $_[0]{url}=$_[1]; $_[0]{posted}=1 }
    sub get { $_[0]{url}=$_[1]; $_[0]{requested}=1 }
    sub content { $_[0]{content} }
}
{
    no warnings 'redefine';
    my ($http, $result);
    local *Slim::Networking::SimpleAsyncHTTP::new = sub {
        $http=bless {ok=>$_[1], error=>$_[2], options=>$_[3]}, 'TestGuidanceAsyncHttp';
        return $http;
    };
    local *Plugins::BlissMixerLab::Plugin::_dispatchGuidanceDiagnostics = sub {};
    Plugins::BlissMixerLab::Plugin::_guidanceHostCapabilitiesAsync(12001, sub {$result=shift});
    ok($http->{requested} && !$result, 'capabilities are requested asynchronously');
    cmp_ok($http->{options}{timeout}, '>=', 2, 'capabilities tolerate transient mixer load');
    $http->{content}='{"bounded_signal_families_v1":true}';
    $http->{ok}->($http);
    ok($result->{bounded_signal_families_v1}, 'capability reply is propagated');
    $result=undef;
    Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync(12001,
        {id=>'fixture',program=>'/fixture'}, {deadline_ms=>500}, {}, {}, sub {$result=shift});
    ok($http->{posted} && !$result, 'native guidance HTTP posts without waiting for the response');
    is($http->{options}{timeout},1.5,'native guidance preserves HTTP timeout allowance');
    $http->{content}='{"valid":true,"signals":[]}';
    $http->{ok}->($http);
    ok($result->{valid}, 'asynchronous HTTP decodes the native response');
    $result=undef;
    Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync(12001,
        {id=>'fixture',program=>'/fixture'}, {deadline_ms=>500}, {}, {}, sub {$result=shift});
    $http->{error}->($http,'timeout');
    ok(!$result->{valid} && $result->{diagnostic} eq 'timeout', 'timeout yields neutral failure');
    local $TestLog::DEBUG_ENABLED = 1;
    local @TestLog::DEBUG_LINES;
    $result=undef;
    Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync(12001,
        {id=>'fixture',program=>'/fixture'}, {deadline_ms=>500}, {}, {}, sub {$result=shift});
    $http->{error}->($http,'Connect timed out: unrelated sensitive detail');
    ok(scalar(grep { $_ eq 'Native guidance: local mixer HTTP connection timed out' } @TestLog::DEBUG_LINES),
        'connection timeout identifies the local transport without exposing details');
    ok(!scalar(grep { /sensitive detail/ } @TestLog::DEBUG_LINES), 'transport diagnostic does not log raw errors');
}
{
    no warnings 'redefine';
    my (@http, $result, $live);
    $live = 1;
    local *Slim::Networking::SimpleAsyncHTTP::new = sub {
        my $h = bless {ok=>$_[1], error=>$_[2], options=>$_[3]}, 'TestGuidanceAsyncHttp';
        push @http, $h;
        return $h;
    };
    local *Plugins::BlissMixerLab::Plugin::_dispatchGuidanceDiagnostics = sub {};
    Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync(12001,
        {id=>'fixture',program=>'/fixture'}, {deadline_ms=>500}, {}, {}, sub {$result=shift}, undef, sub {$live});
    $http[0]{error}->($http[0], 'Connect timed out: transient');
    is(scalar @http, 2, 'a pre-connect timeout retries once while the request is live');
    if ($http[1]) {
        $http[1]{content}='{"valid":true,"signals":[]}';
        $http[1]{ok}->($http[1]);
    }
    ok($result && $result->{valid}, 'successful retry returns the native guidance');
    @http=(); $result=undef; $live=0;
    Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync(12001,
        {id=>'fixture',program=>'/fixture'}, {deadline_ms=>500}, {}, {}, sub {$result=shift}, undef, sub {$live});
    $http[0]{error}->($http[0], 'Connect timed out: transient');
    is(scalar @http, 1, 'a request that is no longer live never retries');
    ok(!$result->{valid}, 'expired request remains neutral');
    @http=(); $result=undef; $live=1;
    Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync(12001,
        {id=>'fixture',program=>'/fixture'}, {deadline_ms=>500}, {}, {}, sub {$result=shift}, undef, sub {$live});
    $http[0]{error}->($http[0], 'Connect timed out: transient');
    $http[1]{error}->($http[1], 'Connect timed out: transient') if $http[1];
    is(scalar @http, 2, 'repeated connection failure is retried at most once');
    ok($result && !$result->{valid}, 'repeated failure is neutral');
    @http=(); $result=undef;
    Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughMixerAsync(12001,
        {id=>'fixture',program=>'/fixture'}, {deadline_ms=>500}, {}, {}, sub {$result=shift}, undef, sub {$live});
    $http[0]{error}->($http[0], 'response disconnected');
    is(scalar @http, 1, 'ambiguous post-connect errors never retry');
    ok($result && !$result->{valid}, 'ambiguous error remains neutral');
}
{
    no warnings 'redefine';
    my ($http, $result, $released, $finish, $lease_token);
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Slim::Networking::SimpleAsyncHTTP::new = sub { $http=bless {ok=>$_[1], error=>$_[2], options=>$_[3]}, 'TestGuidanceAsyncHttp'; return $http };
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    local *Plugins::BlissMixerLab::Plugin::_dispatchGuidanceDiagnostics = sub {};
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughOneShotAsync = sub {
        $finish=$_[5]; $lease_token=$_[6];
    };
    my $resource = {kind=>'features', path=>'/trusted/features', access=>'read_only', consistency=>{kind=>'snapshot',generation=>'digest'}};
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        $_[2]{register_resource_lease_v1}->({durable=>1, guard=>{}, resources=>[$resource], artifacts=>[], release=>sub { $released++ }});
        return {id=>'third-party-native', program=>'/trusted/provider', spi_version=>3, resources=>[], artifacts=>[], resources_v3=>[$resource]};
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[{key=>'strength',guidance_channel=>'rating'}]}},
        resolved=>{valid=>1, enabled=>1, effective=>{strength=>90}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.9}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result = shift });
    ok($finish && $lease_token && !$http, 'a leased snapshot uses the recoverable one-shot transport');
    is($released || 0, 0, 'lease is retained while the native worker is in flight');
    $finish->({response_version=>'guidance_host_response_v1',reader_lifecycle_v1=>'reaped',valid=>1,
        v3_signals=>[{candidate_id=>'track-match',channel=>'rating',scope=>'global',score=>1,confidence=>1}]});
    ok($result->[0]{by_candidate}{'track-match'}{weight} > 1, 'one-shot transport returns the native signal');
    is($released, 1, 'one-shot transport releases lease after native reap proof');
}
{
    no warnings 'redefine';
    my ($http, $result, $released, $finish);
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Slim::Networking::SimpleAsyncHTTP::new = sub { $http=bless {ok=>$_[1], error=>$_[2], options=>$_[3]}, 'TestGuidanceAsyncHttp'; return $http };
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughOneShotAsync = sub { $finish=$_[5] };
    my $resource = {kind=>'features', path=>'/trusted/features', access=>'read_only', consistency=>{kind=>'snapshot',generation=>'digest'}};
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        $_[2]{register_resource_lease_v1}->({durable=>1, guard=>{}, resources=>[$resource], artifacts=>[], release=>sub { $released++ }});
        return {id=>'third-party-native', program=>'/trusted/provider', spi_version=>3, resources=>[], artifacts=>[], resources_v3=>[$resource]};
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[{key=>'strength',guidance_channel=>'rating'}]}},
        resolved=>{valid=>1, enabled=>1, effective=>{strength=>90}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.9}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result = shift });
    $finish->({valid=>0, signals=>[], diagnostic=>'worker returned no completion proof'});
    is($released || 0, 0, 'worker failure does not release an unconfirmed reader lease');
    is_deeply($result, [], 'worker failure leaves this provider neutral');
}
{
    no warnings 'redefine';
    my ($result, $released, $http_started);
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Slim::Networking::SimpleAsyncHTTP::new = sub { $http_started++; die 'HTTP must not start' };
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    my $resource = {kind=>'features', path=>'/trusted/features', access=>'read_only', consistency=>{kind=>'snapshot',generation=>'digest'}};
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        $_[2]{register_resource_lease_v1}->({durable=>1, guard=>{}, resources=>[$resource], artifacts=>[], release=>sub { $released++ }});
        return {id=>'third-party-native', program=>'/trusted/provider', spi_version=>3, resources=>[], artifacts=>[], resources_v3=>[$resource]};
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(undef, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[{key=>'strength',guidance_channel=>'rating'}]}},
        resolved=>{valid=>1, enabled=>1, effective=>{strength=>90}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.9}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result = shift });
    is($http_started || 0, 0, 'unavailable mixer port starts no native HTTP request');
    is($released || 0, 1, 'lease is released when the native reader provably never started');
    is_deeply($result, [], 'unavailable mixer remains neutral');
}

{
    no warnings 'redefine';
    my ($result, $released, $http_started);
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Slim::Networking::SimpleAsyncHTTP::new = sub { $http_started++; die 'HTTP must not start' };
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {} };
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub { $_[3]->({available=>1, artifacts=>[]}) };
    my $resource = {kind=>'features', path=>'/trusted/features', access=>'read_only', consistency=>{kind=>'snapshot',generation=>'digest'}};
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        $_[2]{register_resource_lease_v1}->({durable=>1, guard=>{}, resources=>[$resource], artifacts=>[], release=>sub { $released++ }});
        return {id=>'third-party-native', program=>'/trusted/provider', spi_version=>3, resources=>[], artifacts=>[], resources_v3=>[$resource], options=>{invalid=>bless({}, 'TestInvalidJson')}};
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party', available=>1, descriptor=>{controls=>[{key=>'strength',guidance_channel=>'rating'}]}},
        resolved=>{valid=>1, enabled=>1, effective=>{strength=>90}}, policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.9}],
    }], [], \@lastfm_track_candidates, {}, sub { 1 }, sub { $result = shift });
    is($http_started || 0, 0, 'serialization failure occurs before starting an HTTP reader');
    is($released || 0, 1, 'serialization failure releases a lease when no reader started');
    is_deeply($result, [], 'serialization failure leaves guidance neutral');
}
{
    no warnings 'redefine';
    my $cache = tempdir(CLEANUP=>1);
    local $TestPrefs::values{server}{cachedir} = $cache;
    local *Slim::Utils::Prefs::dir = sub { $cache };
    local *Slim::Utils::Misc::findbin = sub { $Config::Config{perlpath} };
    local *Plugins::BlissMixerLab::Survey::init = sub {};
    Plugins::BlissMixerLab::Plugin::_initBinaries();
    local *Plugins::BlissMixerLab::GuidanceOneShot::start = sub { die 'pre-launch failure' };
    my $result;
    Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughOneShotAsync(
        {id=>'third-party-native',program=>'/trusted/provider',spi_version=>3,resources=>[],artifacts=>[]},
        {job_id=>'job',request_id=>'request'}, {}, {}, {}, sub {$result=shift}, undef);
    is($result->{reader_lifecycle_v1},'not_started',
        'a proven pre-launch failure supplies no-reader proof for lease settlement');
    ok(!$result->{valid},'pre-launch failure leaves guidance neutral');
}
{
    no warnings 'redefine';
    my $cache = tempdir(CLEANUP=>1);
    local $TestPrefs::values{server}{cachedir} = $cache;
    local *Slim::Utils::Prefs::dir = sub { $cache };
    local *Slim::Utils::Misc::findbin = sub { $Config::Config{perlpath} };
    local *Plugins::BlissMixerLab::Survey::init = sub {};
    Plugins::BlissMixerLab::Plugin::_initBinaries();
    my $boundary_called = 0;
    local *Plugins::BlissMixerLab::GuidanceOneShot::start = sub {
        my ($class,%args) = @_;
        if (ref($args{on_spawn_attempt}) eq 'CODE') { $args{on_spawn_attempt}->(); $boundary_called++ }
        die 'launcher lost its result';
    };
    my $result;
    Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughOneShotAsync(
        {id=>'third-party-native',program=>'/trusted/provider',spi_version=>3,resources=>[],artifacts=>[]},
        {job_id=>'job',request_id=>'request'}, {}, {}, {}, sub {$result=shift}, undef);
    is($boundary_called,1,'host is notified immediately before a launch attempt');
    ok(!defined($result->{reader_lifecycle_v1}), 'ambiguous launch error never claims the reader did not start');
}
{
    no warnings 'redefine';
    my $cache = tempdir(CLEANUP=>1);
    local $TestPrefs::values{server}{cachedir} = $cache;
    local *Slim::Utils::Prefs::dir = sub { $cache };
    local *Slim::Utils::Misc::findbin = sub { $Config::Config{perlpath} };
    local *Plugins::BlissMixerLab::Survey::init = sub {};
    Plugins::BlissMixerLab::Plugin::_initBinaries();
    local *Slim::Utils::Timers::setTimer = sub {};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {TEST_FAILURE_FIXTURE=>'1'} };
    my $journal_attempted = 0;
    local *Plugins::BlissGuidance::LeaseJournal::create = sub { $journal_attempted++; return 0 };
    my ($released, $result) = (0, undef);
    my $artifacts = [{kind=>'fixture',path=>'/private/artifact',sha256=>'a' x 64}];
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub {
        $_[3]->({available=>1, artifacts=>$artifacts,
            artifact_lease_v1=>{durable=>1,guard=>{},release=>sub {$released++}}});
    };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        my $ctx = $_[2];
        $ctx->{register_resource_lease_v1}->({%{$ctx->{provider_artifact_lease_v1}},resources=>[],artifacts=>$artifacts});
        return {id=>'third-party-native',program=>'/trusted/provider',spi_version=>3,resources=>[],artifacts=>$artifacts};
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party',available=>1,descriptor=>{controls=>[]}},
        resolved=>{valid=>1,enabled=>1,effective=>{}},policies=>[{channel=>'rating',policy=>'bounded_influence',weight=>0.5}],
    }], [], \@lastfm_track_candidates, {}, sub {1}, sub {$result=shift});
    is($journal_attempted,1,'journal failure occurs before native process launch');
    is($released,1,'proven pre-launch failure releases the unused provider lease');
    is_deeply($result,[],'journal failure keeps the selection neutral');
    opendir(my $dh,$cache) or die $!;
    my @left = grep { /^bliss-guidance-/ } readdir($dh);
    closedir $dh;
    is(scalar(@left),0,'private worker directory is removed after unused lease release');
}

SKIP: {
    my $root = tempdir(CLEANUP=>1);
    mkdir "$root/cache" or die $!;
    mkdir "$root/cache/bliss-guidance-fixture" or die $!;
    mkdir "$root/cache/bliss-guidance-fixture/leases" or die $!;
    skip 'cache symlink unavailable', 1 unless eval { symlink "$root/cache", "$root/cache-link" };
    no warnings 'redefine';
    local $TestPrefs::values{server}{cachedir} = "$root/cache-link";
    local *Plugins::BlissGuidance::Discovery::discover = sub { return {providers=>[]} };
    my $seen = 0;
    local *Plugins::BlissMixerLab::GuidanceLeaseRecovery::recover = sub { $seen++; return 1 };
    Plugins::BlissMixerLab::Plugin::_recoverGuidanceLeases(0,0);
    is($seen,1,'startup recovery follows the server-configured cache symlink');
}
{
    no warnings 'redefine';
    my $cache = tempdir(CLEANUP=>1);
    local $TestPrefs::values{server}{cachedir} = $cache;
    mkdir "$cache/bliss-guidance-old" or die $!;
    mkdir "$cache/bliss-guidance-old/leases" or die $!;
    my $capture = Plugins::BlissMixerLab::Plugin->can('_guidanceRecoveryCandidates');
    my $captured = $capture ? $capture->() : [];
    ok(ref($captured) eq 'ARRAY' && @$captured == 1, 'startup freezes the orphan recovery cohort');
    mkdir "$cache/bliss-guidance-new" or die $!;
    mkdir "$cache/bliss-guidance-new/leases" or die $!;
    my (@seen,@timers);
    local *Plugins::BlissGuidance::Discovery::discover = sub { return {providers=>[]} };
    local *Plugins::BlissMixerLab::GuidanceLeaseRecovery::recover = sub {push @seen, $_[0]; return 0};
    local *Slim::Utils::Timers::setTimer = sub {push @timers, [@_]};
    Plugins::BlissMixerLab::Plugin::_recoverGuidanceLeases(0,3600,$captured);
    is(scalar(@seen),1,'later live jobs are excluded from restart recovery');
    like($seen[0] || '',qr/bliss-guidance-old$/, 'only the originally orphaned job is retried');
    ok(@timers && $timers[0][1] > Time::HiRes::time()+3500,
        'unresolved proof is retried after the startup window with a bounded slow timer');
    @timers=();
    local *Plugins::BlissMixerLab::GuidanceLeaseRecovery::recover = sub {return 1};
    Plugins::BlissMixerLab::Plugin::_recoverGuidanceLeases(0,3600,$captured);
    is(scalar(@timers),0,'no recovery timer remains after all orphaned leases settle');
}
{
    no warnings 'redefine';
    my $cache = tempdir(CLEANUP=>1);
    local $TestPrefs::values{server}{cachedir} = $cache;
    local *Slim::Utils::Prefs::dir = sub { $cache };
    local *Slim::Utils::Misc::findbin = sub { $Config::Config{perlpath} };
    local *Plugins::BlissMixerLab::Survey::init = sub {};
    Plugins::BlissMixerLab::Plugin::_initBinaries();
    my @timers;
    local *Slim::Utils::Timers::setTimer = sub { push @timers, [@_] };
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub { {TEST_FAILURE_FIXTURE=>'1'} };
    local *Plugins::BlissGuidance::LeaseJournal::create = sub { return 0 };
    my ($attempts,$result) = (0,undef);
    my $artifacts = [{kind=>'fixture',path=>'/private/artifact',sha256=>'a' x 64}];
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub {
        $_[3]->({available=>1, artifacts=>$artifacts,
            artifact_lease_v1=>{durable=>1,guard=>{},release=>sub { $attempts++; die 'temporary release error' if $attempts == 1 }}});
    };
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        my $ctx = $_[2];
        $ctx->{register_resource_lease_v1}->({%{$ctx->{provider_artifact_lease_v1}},resources=>[],artifacts=>$artifacts});
        return {id=>'third-party-native',program=>'/trusted/provider',spi_version=>3,resources=>[],artifacts=>$artifacts};
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party',available=>1,descriptor=>{controls=>[]}},
        resolved=>{valid=>1,enabled=>1,effective=>{}},policies=>[{channel=>'rating',policy=>'bounded_influence',weight=>0.5}],
    }], [], \@lastfm_track_candidates, {}, sub {1}, sub {$result=shift});
    is($attempts,1,'failed provider release retains the proven-unstarted lease');
    my @retry = grep { $_->[1] > Time::HiRes::time()+5 } @timers;
    ok(@retry,'failed provider release is scheduled for retry');
    if (@retry) { $retry[0][2]->($retry[0][0], @{$retry[0]}[3 .. $#{$retry[0]}]) }
    is($attempts,2,'retry releases the previously unstarted lease');
    opendir(my $dh,$cache) or die $!;
    my @left = grep { /^bliss-guidance-/ } readdir($dh);
    closedir $dh;
    is(scalar(@left),0,'retry removes private files after release succeeds');
}
{
    no warnings 'redefine';
    my (@timers,$finish,$attempts,$cleanup,$result);
    local *Slim::Utils::Timers::setTimer = sub {push @timers, [@_]};
    local *Slim::Utils::Timers::killTimers = sub {};
    local *Plugins::BlissGuidance::Discovery::process_environment = sub {{}};
    local *Plugins::BlissGuidance::Discovery::acquire_artifacts = sub {$_[3]->({available=>1,artifacts=>[]})};
    local *Plugins::BlissMixerLab::Plugin::_scoreGuidanceThroughOneShotAsync = sub {$finish=$_[5]};
    my $resource = {kind=>'features',path=>'/trusted/features',access=>'read_only',consistency=>{kind=>'snapshot',generation=>'digest'}};
    local *Plugins::BlissGuidance::Discovery::native_spi_config = sub {
        $_[2]{register_resource_lease_v1}->({durable=>1,guard=>{},resources=>[$resource],artifacts=>[],
            release=>sub {$attempts++; die 'temporary release error' if $attempts==1}});
        return {id=>'third-party-native',program=>'/trusted/provider',spi_version=>3,resources=>[],artifacts=>[],resources_v3=>[$resource]};
    };
    Plugins::BlissMixerLab::Plugin::_runGenericGuidance(12001, [{
        provider=>{provider_id=>'third-party',available=>1,descriptor=>{controls=>[]}},
        resolved=>{valid=>1,enabled=>1,effective=>{}},policies=>[{channel=>'rating',policy=>'bounded_influence',weight=>0.5}],
    }], [], \@lastfm_track_candidates, {}, sub {1}, sub {$result=shift});
    $finish->({response_version=>'guidance_host_response_v1',reader_lifecycle_v1=>'reaped',valid=>1,v3_signals=>[]},sub {$cleanup++});
    is($attempts,1,'confirmed reader completion attempts release');
    is($cleanup||0,0,'reader proof remains available while release fails');
    my @retry=grep {$_->[1] > Time::HiRes::time()+5} @timers;
    ok(@retry,'confirmed reader release failure schedules retry');
    if (@retry) {$retry[0][2]->($retry[0][0], @{$retry[0]}[3..$#{$retry[0]}])}
    is($attempts,2,'confirmed reader release is retried');
    is($cleanup||0,1,'reader proof is cleaned up only after successful release');
}
done_testing();
