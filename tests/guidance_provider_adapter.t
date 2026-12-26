use strict;
use warnings;
use FindBin;
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);
use Test::More;

{
    package TestArtist;
    sub new { bless { mbid => $_[1] }, $_[0] }
    sub musicbrainz_id { $_[0]->{mbid} }

    package TestTrack;
    sub new {
        bless {
            url => $_[1], urlmd5 => $_[2],
            artist_name => $_[3], title => $_[4],
            recording_mbid => $_[5], artist_mbid => $_[6],
        }, $_[0]
    }
    sub url { $_[0]->{url} }
    sub urlmd5 { $_[0]->{urlmd5} }
    sub artistName { $_[0]->{artist_name} }
    sub title { $_[0]->{title} }
    sub albumname { return undef }
    sub musicbrainz_id { $_[0]->{recording_mbid} }
    sub artist { TestArtist->new($_[0]->{artist_mbid}) }
}

use lib "$FindBin::Bin/..";
require 'BlissMixerLab/GuidanceProviderAdapter.pm';

my $handoff_seed = TestTrack->new('file:///seed.flac', 'aabb', 'Seed', 'Seed');
my $handoff_track = TestTrack->new('file:///candidate.flac', 'ccdd', 'Artist', 'Title');
my $handoff = Plugins::BlissMixerLab::GuidanceProviderAdapter::build_job_context(
    [$handoff_seed], [$handoff_track], [{channel=>'personal_rating', policy=>'bounded_influence', weight=>0.5}]);
my ($factory_context, $wire_request);
Plugins::BlissMixerLab::GuidanceProviderAdapter::score_from_provider_async(
    [$handoff_seed], [$handoff_track], {provider_id=>'third-party'},
    {valid=>1, enabled=>1, effective=>{}},
    {job_context=>$handoff, native_config=>sub { $factory_context=$_[2]; return {id=>'third-party'} },
     score_batch_async=>sub { my ($config, $request, $callback) = @_; $wire_request=$request; $callback->({valid=>1}) }},
    sub {});
ok($handoff->{job_id} && $handoff->{job_id} ne 'blissmixerlab', 'each mix has a specific job identity');
is($factory_context->{job_id}, $wire_request->{job_id}, 'factory sees the same job ID as the native request');
is_deeply($factory_context->{candidates}, $wire_request->{candidates}, 'factory sees the exact native candidate identities');
is_deeply($factory_context->{anchors}, $wire_request->{anchors}, 'factory sees the exact native anchor identities');
is($factory_context->{candidate_tracks}[0]{track}, $handoff_track, 'candidate identity is bound to the original track');
is($factory_context->{anchor_tracks}[0]{track}, $handoff_seed, 'anchor identity is bound to the original track');
is($factory_context->{candidate_tracks}[0]{lms_urlmd5}, 'ccdd', 'candidate binding exposes its LMS URL-MD5');
is($factory_context->{anchor_tracks}[0]{lms_urlmd5}, 'aabb', 'anchor binding exposes its LMS URL-MD5');
is($factory_context->{selected_channels}[0]{channel}, 'personal_rating', 'factory sees selected guidance policies');
is_deeply($wire_request->{selected_channels}, $factory_context->{selected_channels},
    'native scoring receives the same frozen selected policies as provider preparation');
my $second_handoff = Plugins::BlissMixerLab::GuidanceProviderAdapter::build_job_context([], [], []);
isnt($second_handoff->{job_id}, $handoff->{job_id}, 'concurrent mixes receive distinct job identities');
my $mutation_track = TestTrack->new('file:///original.flac', '1234', 'Artist', 'Title');
my $mutation_job = Plugins::BlissMixerLab::GuidanceProviderAdapter::build_job_context([], [$mutation_track], []);
my $mutated_request;
Plugins::BlissMixerLab::GuidanceProviderAdapter::score_from_provider_async(
    [], [$mutation_track], {provider_id=>'third-party'}, {valid=>1, enabled=>1, effective=>{}},
    {job_context=>$mutation_job, native_config=>sub {
        $_[2]{candidates}[0]{candidate_id} = 'file:///substituted.flac';
        $mutation_track->{url} = 'file:///changed.flac';
        return {id=>'third-party'};
     }, score_batch_async=>sub { my ($config, $request, $callback) = @_; $mutated_request=$request; $callback->({valid=>1}) }},
    sub {});
is($mutated_request->{candidates}[0]{candidate_id}, 'file:///original.flac',
    'provider and live track mutations cannot replace the frozen native candidate');
my $missing_hash = TestTrack->new('file:///missing.flac', undef, 'Artist', 'Title');
ok(!eval { Plugins::BlissMixerLab::GuidanceProviderAdapter::build_job_context([], [$missing_hash], [], {strict=>1}); 1 },
    'strict handoff rejects a candidate without an LMS identity instead of dropping it');
ok(!eval { Plugins::BlissMixerLab::GuidanceProviderAdapter::build_job_context([], [$handoff_track, $handoff_track], [], {strict=>1}); 1 },
    'strict handoff rejects ambiguous duplicate candidate IDs');
ok(!eval { Plugins::BlissMixerLab::GuidanceProviderAdapter::build_job_context([$missing_hash], [$handoff_track], [], {strict=>1}); 1 },
    'strict handoff rejects an anchor without an LMS identity');
my $other_seed = TestTrack->new('file:///other.flac', 'eeff', 'Other', 'Other');
my $multi_job = Plugins::BlissMixerLab::GuidanceProviderAdapter::build_job_context(
    [$handoff_seed, $other_seed], [$handoff_track], [], {strict=>1});
is_deeply([map { $_->{anchor_id} } @{$multi_job->{anchors}}], ['seed-1', 'seed-2'],
    'multiple anchors retain their distinct host IDs and order');
is($multi_job->{anchor_tracks}[1]{track}, $other_seed, 'second anchor binds to its original track');

my $generic_result;
Plugins::BlissMixerLab::GuidanceProviderAdapter::score_from_provider_async(
    [TestTrack->new('file:///seed.flac', 'aabb', 'Seed', 'Seed')],
    [TestTrack->new('file:///candidate.flac', 'ccdd', 'Artist', 'Title')],
    {provider_id=>'third-party'}, {valid=>1, enabled=>1, effective=>{}},
    {native_config=>sub { return {id=>'third-party-native'} },
     score_batch_async=>sub { my ($config, $request, $callback) = @_;
        $callback->({valid=>1, v3_signals=>[{candidate_id=>'file:///candidate.flac',
            channel=>'personal_rating', scope=>'global', score=>0.8, confidence=>1}]}); }},
    sub { $generic_result = shift },
);
is($generic_result->{v3_signals}[0]{channel}, 'personal_rating',
    'generic provider scoring returns opaque channels without Last.fm interpretation');

is_deeply(Plugins::BlissMixerLab::GuidanceProviderAdapter::trusted_context_from_mix_request(
    '{"artist_identity_snapshot":"/trusted/identities.sqlite"}'),
    { track_identity_snapshot => '/trusted/identities.sqlite' },
    'the provider receives the identity snapshot already prepared for the mix');
is_deeply(Plugins::BlissMixerLab::GuidanceProviderAdapter::trusted_context_from_mix_request('{invalid'), {},
    'a malformed mix request cannot supply a snapshot path');

ok(Plugins::BlissMixerLab::GuidanceProviderAdapter::has_active_influence({ album_playcount_influence => -60 }),
    'aggregate-only settings still request a rerankable Bliss candidate pool');
ok(!Plugins::BlissMixerLab::GuidanceProviderAdapter::has_active_influence({ album_playcount_influence => 0, last_played_horizon_days => 180 }),
    'disabled influences and non-influence options do not activate reranking');

my $profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_signals(
    [TestTrack->new('track-a'), TestTrack->new('track-b')],
    {
        playcount_influence => -80,
        last_played_influence => -60,
        last_played_horizon_days => 180,
        library_age_influence => 70,
        library_age_horizon_days => 365,
    },
    [
        { candidate_id => 'track-a', channel => 'playcount', score => -0.5, observation => { playcount => 3 } },
        { candidate_id => 'track-b', channel => 'playcount', score => 0.5, observation => { playcount => 12 } },
        { candidate_id => 'track-a', channel => 'last_played', score => -1, observation => { last_played => 0 } },
        { candidate_id => 'track-b', channel => 'last_played', score => 0.5, observation => { last_played => 100 } },
        { candidate_id => 'track-a', channel => 'library_age', score => -0.75, observation => { added => 50 } },
        { candidate_id => 'track-b', channel => 'library_age', score => 0.25, observation => { added => 200 } },
    ],
    1_000,
);

ok($profile->{active}, 'provider profile activates when configured channels vary');
is($profile->{by_url}->{'track-a'}->{playcount}, 3, 'raw play count is retained for the existing log line');
is($profile->{by_url}->{'track-a'}->{last_played}, 0, 'raw never-played value is retained for the existing log line');
is($profile->{by_url}->{'track-b'}->{added}, 200, 'raw added timestamp is retained for the existing log line');
ok($profile->{by_url}->{'track-a'}->{playcount_weight} > 1,
    'negative play-count influence boosts a lower provider signal');
ok($profile->{by_url}->{'track-a'}->{last_played_weight} > 1,
    'negative last-played influence boosts a never-played provider signal');
ok($profile->{by_url}->{'track-a'}->{library_age_weight} < 1,
    'positive library-age influence penalizes an older provider signal');

my $family_profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_signals(
    [TestTrack->new('track-a'), TestTrack->new('track-b')],
    { playcount_influence => -80, album_playcount_influence => -80, artist_playcount_influence => -80 },
    [
        (map { +{ candidate_id => 'track-a', channel => $_, score => -1, confidence => 1, observation => { guidance_family_v1 => 'listening_playcount' } } } qw(playcount album_playcount artist_playcount)),
        (map { +{ candidate_id => 'track-b', channel => $_, score => 1, confidence => 1, observation => { guidance_family_v1 => 'listening_playcount' } } } qw(playcount album_playcount artist_playcount)),
    ], 1000,
);
ok($family_profile->{active}, 'aggregate guidance activates when family scores vary');
cmp_ok(abs($family_profile->{by_url}{'track-a'}{combined_weight} - 10), '<', 1e-9,
    'three overlapping signals produce one bounded family multiplier');
cmp_ok(abs($family_profile->{by_url}{'track-b'}{combined_weight} - 0.1), '<', 1e-9,
    'opposite family signals produce the inverse bounded multiplier');
my $traced_profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_native_result(
    [TestTrack->new('track-a'), TestTrack->new('track-b')],
    { playcount_influence => -80, album_playcount_influence => -80 },
    { valid => 1, signals => [
        { candidate_id => 'track-a', channel => 'playcount', score => -1, observation => { guidance_family_v1 => 'listening_playcount' } },
        { candidate_id => 'track-b', channel => 'playcount', score => 1, observation => { guidance_family_v1 => 'listening_playcount' } },
      ], selection_trace => { trace_version => 'selection_trace_v1', candidates => [
        { candidate_id => 'track-a', guidance => [ { channel => 'playcount', contribution => 0.25, observation => { guidance_family_v1 => 'listening_playcount' } }, { channel => 'album_playcount', contribution => 0.25, observation => { guidance_family_v1 => 'listening_playcount' } } ] },
      ] } }, 1000,
);
cmp_ok(abs($traced_profile->{by_url}{'track-a'}{combined_weight} - sqrt(10)), '<', 1e-9,
    'Lab applies the native trace family contribution rather than reconstructing it');
is($traced_profile->{by_url}{'track-a'}{aggregate_guidance}{album_playcount}{contribution}, 0.25,
    'aggregate trace contributions remain available for separate debug diagnostics');
is($profile->{last_played_horizon_days}, 180, 'effective last-played horizon is retained');
is($profile->{library_age_horizon_days}, 365, 'effective library-age horizon is retained');

my $artifact_dir = tempdir(CLEANUP => 1);
my $artifact = Plugins::BlissMixerLab::GuidanceProviderAdapter::write_candidate_identity_artifact(
    [
        TestTrack->new('file:///library/a.flac', 'a1'),
        TestTrack->new('file:///library/b.flac', 'b2'),
        TestTrack->new('file:///missing-md5.flac'),
    ],
    $artifact_dir,
);
is($artifact->{kind}, 'eligible-candidate-identities-v1',
    'provider identity artifact declares the trusted eligible-candidate schema');
like($artifact->{sha256}, qr/^[a-f0-9]{64}$/,
    'provider identity artifact is integrity-addressable');
my $artifact_json = do {
    local $/;
    open my $fh, '<', $artifact->{path} or die "cannot read identity artifact: $!";
    <$fh>;
};
my $payload = decode_json($artifact_json);
is_deeply(
    $payload->{candidates},
    [
        { candidate_id => 'file:///library/a.flac', lms_urlmd5 => 'a1' },
        { candidate_id => 'file:///library/b.flac', lms_urlmd5 => 'b2' },
    ],
    'identity artifact contains only DSTM candidates with trusted LMS identities',
);

my ($native_context, $score_request);
my $provider_profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_provider(
    [
        TestTrack->new('file:///library/a.flac', 'a1'),
        TestTrack->new('file:///library/b.flac', 'b2'),
    ],
    { provider_id => 'library-signals' },
    {
        valid => 1,
        enabled => 1,
        effective => {
            playcount_influence => -80,
            last_played_influence => -60,
            last_played_horizon_days => 180,
            library_age_influence => 70,
            library_age_horizon_days => 365,
        },
    },
    1_000,
    {
        trusted_context => { track_identity_snapshot => '/trusted/identity.sqlite',
            as_of_unix_seconds => 9999 },
        host_capabilities => sub { return { bounded_signal_families_v1 => 1 } },
        native_config => sub {
            (undef, undef, $native_context) = @_;
            return { id => 'library-signals-guidance', program => '/trusted/provider' };
        },
        score_batch => sub {
            (undef, $score_request) = @_;
            return {
                valid => 1,
                signals => [
                    { candidate_id => 'file:///library/a.flac', channel => 'playcount', score => -0.5, observation => { playcount => 3 } },
                    { candidate_id => 'file:///library/b.flac', channel => 'playcount', score => 0.5, observation => { playcount => 12 } },
                    { candidate_id => 'file:///library/a.flac', channel => 'last_played', score => -1, observation => { last_played => 0 } },
                    { candidate_id => 'file:///library/b.flac', channel => 'last_played', score => 0.5, observation => { last_played => 100 } },
                    { candidate_id => 'file:///library/a.flac', channel => 'library_age', score => -0.75, observation => { added => 50 } },
                    { candidate_id => 'file:///library/b.flac', channel => 'library_age', score => 0.25, observation => { added => 200 } },
                ],
            };
        },
    },
);
is($native_context->{candidate_identity_artifact}{kind}, 'eligible-candidate-identities-v1',
    'native provider receives only the trusted bounded candidate artifact');
is($native_context->{as_of_unix_seconds}, 1000,
    'native provider receives the host-frozen observation time');
is($native_context->{track_identity_snapshot}, '/trusted/identity.sqlite',
    'native provider receives the already prepared trusted host identity snapshot');
is($native_context->{bounded_signal_families_v1}, 1,
    'provider receives the negotiated mixer family capability');
is($score_request->{deadline_ms}, 500,
    'Lab enforces its 500ms complete provider session deadline');
is_deeply(
    $score_request->{candidates},
    [
        { candidate_id => 'file:///library/a.flac', lms_urlmd5 => 'a1' },
        { candidate_id => 'file:///library/b.flac', lms_urlmd5 => 'b2' },
    ],
    'native provider scores the DSTM candidate pool with its trusted Lyrion identities',
);
is($provider_profile->{by_url}{'file:///library/a.flac'}{playcount}, 3,
    'provider results are normalized into the existing local profile');
is($provider_profile->{by_url}{'file:///library/b.flac'}{last_played}, 100,
    'provider last-played observations are retained for the selection log');
is($provider_profile->{by_url}{'file:///library/b.flac'}{added}, 200,
    'provider library-age observations are retained for the selection log');

{
    my $current = 1;
    my $scored = 0;
    my $profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_provider(
        [TestTrack->new('file:///library/a.flac', 'a1')],
        { provider_id => 'fixture' },
        { valid => 1, enabled => 1, effective => { playcount_influence => -80 } },
        1000,
        {
            native_config => sub {
                my $context = $_[2];
                $context->{register_freshness_lease_v1}->({
                    guard => bless({}, 'TestGuard'), is_current => sub { $current },
                });
                return { id => 'fixture', program => '/trusted/provider' };
            },
            score_batch => sub {
                $scored++;
                $current = 0;
                return { valid => 1, signals => [{ candidate_id => 'file:///library/a.flac',
                    channel => 'playcount', score => -0.5, observation => { playcount => 3 } }] };
            },
        },
    );
    is($scored, 1, 'a current provider lease permits native scoring');
    ok(!defined($profile->{by_url}{'file:///library/a.flac'}{playcount}),
        'provider signals are discarded if the guarded sources change during scoring');
}
{
    my $scored = 0;
    my $profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_provider(
        [TestTrack->new('file:///library/a.flac', 'a1')],
        { provider_id => 'fixture' },
        { valid => 1, enabled => 1, effective => { playcount_influence => -80 } }, 1000,
        { native_config => sub {
            $_[2]{register_freshness_lease_v1}->({ guard => bless({}, 'TestGuard'), is_current => sub { 0 } });
            return { id => 'fixture', program => '/trusted/provider' };
          }, score_batch => sub { $scored++; return { valid => 1, signals => [] } } },
    );
    is($scored, 0, 'stale provider sources prevent native scoring');
    ok(!$profile->{active}, 'stale provider sources leave guidance neutral');
}
{
    my ($calls, $retried_without_index) = (0, 0);
    my $profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_provider(
        [TestTrack->new('file:///library/a.flac', 'a1')], {provider_id=>'fixture'},
        {valid=>1,enabled=>1,effective=>{playcount_influence=>-80}}, 1000,
        { native_config => sub {
            my $context = $_[2];
            if ($context->{disable_exact_credit_index_v1}) { $retried_without_index = 1 }
            else { $context->{register_freshness_lease_v1}->({guard=>bless({},'TestGuard'),is_current=>sub {1}}) }
            return {id=>'fixture',program=>'/trusted/provider'};
          }, score_batch => sub {
            return {valid=>0,signals=>[]} if ++$calls == 1;
            return {valid=>1,signals=>[{candidate_id=>'file:///library/a.flac',channel=>'playcount',score=>-0.5,observation=>{playcount=>3}}]};
          } },
    );
    ok($retried_without_index, 'a failed indexed session retries without the expensive index');
    is($profile->{by_url}{'file:///library/a.flac'}{playcount}, 3, 'the retry preserves independent track guidance');
}

my $native_host_profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_native_result(
    [
        TestTrack->new('file:///library/a.flac', 'a1'),
        TestTrack->new('file:///library/b.flac', 'b2'),
    ],
    {
        playcount_influence => -80,
        last_played_influence => -60,
        last_played_horizon_days => 180,
        library_age_influence => 70,
        library_age_horizon_days => 365,
    },
    {
        valid => 1,
        signals => [
            { candidate_id => 'file:///library/a.flac', channel => 'playcount', score => -0.5, observation => { playcount => 3 } },
            { candidate_id => 'file:///library/b.flac', channel => 'playcount', score => 0.5, observation => { playcount => 12 } },
            { candidate_id => 'file:///library/a.flac', channel => 'last_played', score => -1, observation => { last_played => 0 } },
            { candidate_id => 'file:///library/b.flac', channel => 'last_played', score => 0.5, observation => { last_played => 100 } },
            { candidate_id => 'file:///library/a.flac', channel => 'library_age', score => -0.75, observation => { added => 50 } },
            { candidate_id => 'file:///library/b.flac', channel => 'library_age', score => 0.25, observation => { added => 200 } },
        ],
        selection_trace => {
            trace_version => 'selection_trace_v1',
            provider_id => 'library-signals-guidance',
            host => 'bliss-mixer',
            policy => {},
            candidates => [],
        },
    },
    1_000,
);
is_deeply(
    $native_host_profile,
    $provider_profile,
    'native host response yields byte-for-byte identical Lab profile data for the existing formatter',
);

my $apc_profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_native_result(
    [TestTrack->new('file:///library/a.flac', 'a1')],
    { playcount_influence => -80 },
    {
        valid => 1,
        signals => [
            { candidate_id => 'file:///library/a.flac', channel => 'playcount', score => -0.5, observation => { playcount => 3 } },
        ],
        diagnostics => {
            details => {
                source_by_channel => {
                    playcount => 'alternative_play_count',
                    last_played => 'alternative_play_count',
                    library_age => 'lyrion',
                },
            },
        },
        selection_trace => {
            trace_version => 'selection_trace_v1',
            provider_id => 'library-signals-guidance',
            host => 'bliss-mixer',
            policy => {},
            candidates => [],
        },
    },
    1_000,
);
is_deeply(
    $apc_profile->{guidance_source_provenance},
    {
        provider_id => 'library-signals-guidance',
        source_by_channel => {
            playcount => 'alternative_play_count',
            last_played => 'alternative_play_count',
            library_age => 'lyrion',
        },
    },
    'native provider source provenance is retained for the Lab debug formatter',
);

my ($lastfm_native_context, $lastfm_score_request);
my $lastfm_evidence = Plugins::BlissMixerLab::GuidanceProviderAdapter::lastfm_evidence_from_provider(
    [TestTrack->new(
        'file:///library/seed.flac', 'seed1', 'Seed Artist', 'Seed Song',
        '11111111-1111-4111-8111-111111111111',
        '22222222-2222-4222-8222-222222222222',
    )],
    [TestTrack->new(
        'file:///library/candidate.flac', 'candidate1', 'Candidate Artist',
        'Candidate Song', '33333333-3333-4333-8333-333333333333',
        '44444444-4444-4444-8444-444444444444',
    )],
    { provider_id => 'lastfm' },
    {
        valid => 1,
        enabled => 1,
        effective => {
            source => 'api_key',
            lastfm_track_influence => 75,
            lastfm_artist_mode => 'bounded_influence',
            lastfm_artist_level => 75,
        },
    },
    {
        trusted_context => {
        },
        native_config => sub {
            (undef, undef, $lastfm_native_context) = @_;
            return {
                id => 'lastfm-guidance', program => '/trusted/provider',
                timeout_ms => 5000,
            };
        },
        score_batch => sub {
            (undef, $lastfm_score_request) = @_;
            return {
                valid => 1,
                signals => [
                    {
                        candidate_id => 'file:///library/candidate.flac',
                        channel => 'lastfm_artist', score => 0.8,
                    },
                    {
                        candidate_id => 'file:///library/candidate.flac',
                        channel => 'lastfm_track', score => 0.6,
                    },
                ],
                diagnostics => { state => 'fresh', request_count => 2, failure_count => 0 },
            };
        },
    },
);
is_deeply($lastfm_native_context, {},
    'the generic host no longer owns or supplies Last.fm persistence paths');
is_deeply(
    $lastfm_score_request->{context}{context_track_ids},
    ['seed-1'],
    'direct Last.fm scoring uses the frozen seed anchors as global context',
);
is($lastfm_score_request->{anchors}[0]{recording_mbid},
    '11111111-1111-4111-8111-111111111111',
    'direct Last.fm prepare receives the seed recording MBID');
is_deeply($lastfm_score_request->{anchors}[0]{artist_mbids},
    ['22222222-2222-4222-8222-222222222222'],
    'direct Last.fm prepare receives the seed artist MBID');
is($lastfm_score_request->{candidates}[0]{recording_mbid},
    '33333333-3333-4333-8333-333333333333',
    'direct Last.fm scoring receives candidate identity metadata');
is($lastfm_evidence->{artist_candidates}{'file:///library/candidate.flac'}, 0.8,
    'direct Last.fm artist evidence remains candidate-specific');
is($lastfm_evidence->{track_candidates}{'file:///library/candidate.flac'}, 0.6,
    'direct Last.fm track evidence remains candidate-specific');

{
    my ($pending, $completed, $profile, $artifact_path);
    my $tracks = [TestTrack->new('file:///library/a.flac', 'a1')];
    Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_provider_async(
        $tracks, {provider_id=>'fixture'},
        {valid=>1,enabled=>1,effective=>{playcount_influence=>-80}}, 1000,
        {host_capabilities_async => sub { $_[0]->({bounded_signal_families_v1=>1}) },
         native_config => sub { $artifact_path=$_[2]{candidate_identity_artifact}{path}; return {id=>'fixture'} },
         score_batch_async => sub { $pending=$_[2] }},
        sub { $completed++; $profile=shift },
    );
    ok(!$completed && ref($pending) eq 'CODE', 'asynchronous scoring returns before provider completes');
    ok(-f $artifact_path, 'candidate artifact remains available during asynchronous scoring');
    $pending->({valid=>1,signals=>[{candidate_id=>'file:///library/a.flac',channel=>'playcount',score=>-0.5,observation=>{playcount=>3}}]});
    is($completed, 1, 'asynchronous provider completes exactly once');
    is($profile->{by_url}{'file:///library/a.flac'}{playcount}, 3, 'asynchronous scoring preserves provider data');
    ok(!-e $artifact_path, 'temporary candidate artifact is removed once scoring completes');
    $pending->({valid=>0});
    is($completed, 1, 'duplicate provider callbacks do not complete twice');
}

{
    my ($pending, $result);
    Plugins::BlissMixerLab::GuidanceProviderAdapter::lastfm_evidence_from_provider_async(
        [], [TestTrack->new('file:///library/a.flac', 'a1')], {provider_id=>'fixture'},
        {valid=>1,enabled=>1,effective=>{}}, {
            native_config=>sub { return {id=>'fixture'} },
            score_batch_async=>sub { $pending=$_[2] },
        }, sub { $result=shift },
    );
    ok(!$result && $pending, 'Last.fm scoring is deferred');
    $pending->({valid=>1,signals=>[{candidate_id=>'file:///library/a.flac',channel=>'lastfm_artist',score=>0.75}]});
    is($result->{artist_candidates}{'file:///library/a.flac'}, 0.75, 'asynchronous Last.fm evidence preserves artist support');
}

{
    my ($pending, $result, $current) = (undef, undef, 1);
    Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_provider_async(
        [TestTrack->new('file:///library/a.flac','a1')], {provider_id=>'fixture'},
        {valid=>1,enabled=>1,effective=>{playcount_influence=>-80}}, 1000,
        {native_config=>sub { $_[2]{register_freshness_lease_v1}->({guard=>bless({},'TestGuard'), is_current=>sub {$current}}); return {id=>'fixture'} },
         score_batch_async=>sub {$pending=$_[2]}}, sub {$result=shift},
    );
    $current=0;
    $pending->({valid=>1,signals=>[{candidate_id=>'file:///library/a.flac',channel=>'playcount',score=>-0.5,observation=>{playcount=>3}}]});
    ok(!$result->{active}, 'asynchronous scoring rejects a stale source lease');
}
{
    my ($pending, $result, $calls) = (undef, undef, 0);
    Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_provider_async(
        [TestTrack->new('file:///library/a.flac','a1')], {provider_id=>'fixture'},
        {valid=>1,enabled=>1,effective=>{playcount_influence=>-80}}, 1000,
        {native_config=>sub { $_[2]{register_freshness_lease_v1}->({guard=>bless({},'TestGuard'),is_current=>sub {1}}) unless $_[2]{disable_exact_credit_index_v1}; return {id=>'fixture'} },
         score_batch_async=>sub { $calls++; $pending=$_[2] }}, sub {$result=shift},
    );
    my $first=$pending;
    $first->({valid=>0});
    is($calls,2,'failed indexed request starts asynchronous fallback once');
    $first->({valid=>0});
    is($calls,2,'duplicate failure does not start another fallback');
    $pending->({valid=>1,signals=>[{candidate_id=>'file:///library/a.flac',channel=>'playcount',score=>-0.5,observation=>{playcount=>3}}]});
    is($result->{by_url}{'file:///library/a.flac'}{playcount},3,'fallback retains track guidance');
}

{
    my ($stamp,$library) = (123.25,'jazz');
    my $matches = sub { Plugins::BlissMixerLab::GuidanceProviderAdapter::mix_context_is_current(
        123.25, 'jazz', sub {$stamp}, sub {$library}) };
    ok($matches->(), 'matching queue revision and library remain current');
    $stamp=124;
    ok(!$matches->(), 'queue changes invalidate deferred selection');
    $stamp=123.25; $library='christmas';
    ok(!$matches->(), 'library changes invalidate deferred selection');
    $library='jazz';
    ok(!Plugins::BlissMixerLab::GuidanceProviderAdapter::mix_context_is_current(
        123.25, 'jazz', sub {die 'disconnected'}, sub {$library}), 'failed context lookup is treated as stale');
}

my $listenbrainz_evidence = Plugins::BlissMixerLab::GuidanceProviderAdapter::_lastfm_evidence_from_result(
    { valid => 1, signals => [
        { candidate_id => 'artist-match', channel => 'listenbrainz_artist', score => 0.8 },
        { candidate_id => 'track-match', channel => 'listenbrainz_track', score => 0.6 },
    ] }, { valid => 0 },
);
is($listenbrainz_evidence->{artist_candidates}{'artist-match'}, 0.8, 'ListenBrainz artist evidence is retained');
is($listenbrainz_evidence->{track_candidates}{'track-match'}, 0.6, 'ListenBrainz track evidence is retained');

my $scientific_evidence = Plugins::BlissMixerLab::GuidanceProviderAdapter::_lastfm_evidence_from_result(
    decode_json('{"valid":1,"signals":[{"candidate_id":"a","channel":"lastfm_artist","score":1e-8},{"candidate_id":"b","channel":"listenbrainz_track","score":2e-8}]}'),
    { valid => 0 },
);
cmp_ok($scientific_evidence->{artist_candidates}{a} || 0, '==', 1e-8,
    'Last.fm scientific-notation score is retained');
cmp_ok($scientific_evidence->{track_candidates}{b} || 0, '==', 2e-8,
    'ListenBrainz scientific-notation score is retained');

my $scientific_profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_signals(
    [$handoff_track], {playcount_influence => 80},
    decode_json('[{"candidate_id":"file:///candidate.flac","channel":"playcount","score":-1e-8}]'), 123,
);
ok(exists $scientific_profile->{by_url}{'file:///candidate.flac'}{playcount_signal},
    'Library Signals scientific-notation score is retained');
my $trace_profile = Plugins::BlissMixerLab::GuidanceProviderAdapter::profile_from_native_result(
    [$handoff_track], {playcount_influence => 80}, decode_json(<<'JSON'), 123,
{"valid":1,"signals":[],"selection_trace":{"trace_version":"selection_trace_v1","candidates":[{"candidate_id":"file:///candidate.flac","guidance":[{"channel":"album_playcount","contribution":1e-8,"observation":{"guidance_family_v1":"listening_playcount"}}]}]}}
JSON
);
cmp_ok($trace_profile->{by_url}{'file:///candidate.flac'}{aggregate_guidance}{album_playcount}{contribution} || 0,
    '==', 1e-8, 'scientific-notation family contributions survive the native trace');
my $history_adapter = Plugins::BlissMixerLab::GuidanceProviderAdapter->can('profile_from_generic_history');
ok($history_adapter, 'generic listening-history presentation is available without a provider-name branch');
my $generic_history = $history_adapter ? $history_adapter->({
    channels=>{playcount=>'third_party_count'}, controls=>{playcount_influence=>'count_bias'},
    families=>{custom_counts=>'listening_playcount'},
}, [$handoff_track], {count_bias=>-80}, decode_json(<<'JSON'), 123) : undef;
{"valid":1,"signals":[{"candidate_id":"file:///candidate.flac","channel":"third_party_count","score":-1,"confidence":1,"observation":{"playcount":2,"guidance_family_v1":"custom_counts"}}],"selection_trace":{"trace_version":"selection_trace_v1","provider_id":"third-party-native","candidates":[{"candidate_id":"file:///candidate.flac","guidance":[{"channel":"third_party_count","contribution":0.8,"observation":{"playcount":2,"guidance_family_v1":"custom_counts"}}]}]}}
JSON
is($generic_history && $generic_history->{by_url}{'file:///candidate.flac'}{playcount}, 2,
    'provider-declared observation role preserves raw history for the existing formatter');
cmp_ok(abs(($generic_history->{by_url}{'file:///candidate.flac'}{playcount_weight} || 0) - 10 ** 0.8), '<', 1e-9,
    'provider-declared family role preserves the native bounded weight');
for my $invalid ('NaN', 'Inf', '1e', '1x', [], undef) {
    ok(!Plugins::BlissMixerLab::GuidanceProviderAdapter::_is_numeric_score($invalid),
        'invalid score is rejected');
}
done_testing();
