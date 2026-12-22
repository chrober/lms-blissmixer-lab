use strict;
use warnings;
use Test::More;
BEGIN {
    require './BlissMixerLab/GenericGuidanceSelection.pm';
    $INC{'Plugins/BlissMixerLab/GenericGuidanceSelection.pm'} = __FILE__;
}
require './BlissMixerLab/ListenBrainzSelection.pm';
{
    package LocalTrack;
    sub new { bless { url => $_[1] }, $_[0] }
    sub url { $_[0]->{url} }
}
my @tracks = map { LocalTrack->new($_) } qw(a b c);
my $evidence = { valid => 1, artist_candidates => { b => 1 }, track_candidates => { c => 0.5 } };
my $profile = Plugins::BlissMixerLab::ListenBrainzSelection::prepare(\@tracks, $evidence,
    { artist_strategy => 'bounded_influence', artist_level => 80, track_guidance => 75 });
my %entry;
my $artist_weight = Plugins::BlissMixerLab::ListenBrainzSelection::weight($profile, $tracks[1], \%entry);
cmp_ok($artist_weight, '>', 1, 'similar artist boosts an admitted candidate');
ok($entry{listenbrainz_artist_match}, 'artist support retained for logs');
my %track_entry;
cmp_ok(Plugins::BlissMixerLab::ListenBrainzSelection::weight($profile, $tracks[2], \%track_entry), '>', 1,
    'similar recording boosts an admitted candidate');
ok($track_entry{listenbrainz_track_match}, 'track support retained for logs');
is(Plugins::BlissMixerLab::ListenBrainzSelection::weight($profile, $tracks[0], {}), 1,
    'unsupported candidate remains neutral');
my $neutral = Plugins::BlissMixerLab::ListenBrainzSelection::prepare(\@tracks, { valid => 0 },
    { artist_strategy => 'bounded_influence', artist_level => 80, track_guidance => 75 });
is(Plugins::BlissMixerLab::ListenBrainzSelection::weight($neutral, $tracks[1], {}), 1,
    'failed provider is neutral');
my $target = Plugins::BlissMixerLab::ListenBrainzSelection::prepare(\@tracks, $evidence,
    { artist_strategy => 'target_share', artist_level => 75, track_guidance => 0 });
cmp_ok(Plugins::BlissMixerLab::ListenBrainzSelection::weight($target, $tracks[1], {}), '>', 1,
    'target share boosts a minority of supported artists');
cmp_ok(abs(Plugins::BlissMixerLab::ListenBrainzSelection::weight($target, $tracks[1], {})
    - 3.3 / sqrt(0.1)), '<', 1e-10, 'target-share calibration preserves the existing ranked-pool calculation');
my $disabled = Plugins::BlissMixerLab::ListenBrainzSelection::prepare(\@tracks, $evidence,
    { artist_strategy => 'bounded_influence', artist_level => 0, track_guidance => 0 });
is(Plugins::BlissMixerLab::ListenBrainzSelection::weight($disabled, $tracks[1], {}), 1,
    'zero influences remain neutral');

my $legacy = Plugins::BlissMixerLab::ListenBrainzSelection::prepare(\@tracks,
    {valid=>1, artist_candidates=>{b=>0.2}, track_candidates=>{b=>0.5}},
    {artist_strategy=>'bounded_influence', artist_level=>80, track_guidance=>75});
my $generic = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('fixture', [qw(a b c)], [
    {channel=>'artist', policy=>'bounded_influence', weight=>0.8,
        signal_interpretation=>'positive_presence', confidence_handling=>'ignore', combination=>'independent'},
    {channel=>'track', policy=>'bounded_influence', weight=>0.75,
        signal_interpretation=>'positive_score', confidence_handling=>'ignore', combination=>'independent'},
], {valid=>1, v3_signals=>[
    {candidate_id=>'b', channel=>'artist', scope=>'global', score=>0.2, confidence=>0.8},
    {candidate_id=>'b', channel=>'track', scope=>'global', score=>0.5, confidence=>0.8},
]});
my %legacy_combined_entry;
my $legacy_weight = Plugins::BlissMixerLab::ListenBrainzSelection::weight($legacy, $tracks[1], \%legacy_combined_entry);
cmp_ok(abs(($generic->{by_candidate}{b}{weight} || 0) - $legacy_weight), '<', 1e-10,
    'declared presence and independent score policies reproduce the existing combined artist and track weight');
my %contributions = map { $_->{channel} => $_ } @{$generic->{by_candidate}{b}{contributions}};
cmp_ok(abs(($contributions{artist}{applied_multiplier} || 0) - $legacy_combined_entry{listenbrainz_artist_weight}),
    '<', 1e-10, 'generic artist trace retains the legacy per-channel multiplier');
cmp_ok(abs(($contributions{track}{applied_multiplier} || 0) - $legacy_combined_entry{listenbrainz_track_weight}),
    '<', 1e-10, 'generic track trace retains the legacy per-channel multiplier');
my $generic_target = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('fixture', [qw(a b c)], [
    {channel=>'artist', policy=>'target_share', weight=>0.75, target_percent=>75, confidence_handling=>'ignore'},
], {valid=>1, v3_signals=>[
    {candidate_id=>'b', channel=>'artist', scope=>'global', score=>0.2, confidence=>0.8},
]});
my %legacy_target_entry;
Plugins::BlissMixerLab::ListenBrainzSelection::weight($target, $tracks[1], \%legacy_target_entry);
cmp_ok(abs(($generic_target->{by_candidate}{b}{contributions}[0]{applied_multiplier} || 0)
    - $legacy_target_entry{listenbrainz_artist_weight}), '<', 1e-10,
    'generic target-share trace retains the legacy artist multiplier');
done_testing();
