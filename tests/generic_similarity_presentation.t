use strict;
use warnings;
use Test::More;
require './BlissMixerLab/GenericGuidanceSelection.pm';
my $loaded = eval { require './BlissMixerLab/GenericSimilarityPresentation.pm'; 1 };
if (!$loaded) { plan tests => 1; fail('provider-neutral similarity reporting is available'); exit }

my $metadata = {source_label=>'Example', compact_label=>'example',
    channel_roles=>{related_performer=>'artist', related_recording=>'track'}};
my $policies = [
    {channel=>'related_performer', policy=>'bounded_influence', weight=>0.8,
        signal_interpretation=>'positive_presence', confidence_handling=>'ignore', combination=>'independent'},
    {channel=>'related_recording', policy=>'bounded_influence', weight=>0.75,
        signal_interpretation=>'positive_score', confidence_handling=>'ignore', combination=>'independent'},
];
my $selection = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('fixture', [qw(a b c)], $policies,
    {valid=>1, v3_signals=>[
        {candidate_id=>'b', channel=>'related_performer', scope=>'global', score=>0.2, confidence=>0.8},
        {candidate_id=>'b', channel=>'related_recording', scope=>'global', score=>0.5, confidence=>0.8},
    ]});
my $report = Plugins::BlissMixerLab::GenericSimilarityPresentation::profile($metadata, $policies, $selection);
is_deeply(Plugins::BlissMixerLab::GenericSimilarityPresentation::summary($report, 3), [
    'Example artists=1/3 (bounded-influence=80%)', 'Example tracks=1/3 (influence=75%)',
], 'provider-declared roles yield compact summary without provider-name branches');
is(Plugins::BlissMixerLab::GenericSimilarityPresentation::tier($report, 'b'), 'example (a+t)',
    'artist and recording evidence produce the compact combined tier');
is(Plugins::BlissMixerLab::GenericSimilarityPresentation::tier($report, 'a'), '',
    'an unsupported candidate has no evidence tier');
my $factors = Plugins::BlissMixerLab::GenericSimilarityPresentation::factors($report, 'b');
cmp_ok(abs($factors->{artist_weight} - 10 ** 0.8), '<', 1e-10,
    'artist factor retains the actual host weighting');
cmp_ok(abs($factors->{track_weight} - 10 ** 0.375), '<', 1e-10,
    'track factor retains the actual host weighting');
my $target_policies = [{channel=>'related_performer', policy=>'target_share', weight=>0.75,
    target_percent=>75, confidence_handling=>'ignore'}];
my $target_selection = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('fixture', [qw(a b c)], $target_policies,
    {valid=>1, v3_signals=>[{candidate_id=>'b', channel=>'related_performer', scope=>'global', score=>0.2, confidence=>0.8}]});
my $target_report = Plugins::BlissMixerLab::GenericSimilarityPresentation::profile($metadata, $target_policies, $target_selection);
is_deeply(Plugins::BlissMixerLab::GenericSimilarityPresentation::summary($target_report, 3),
    ['Example artists=1/3 (target-share=75%)'], 'target-share reporting is derived from the host policy');
my $neutral_policies = [{channel=>'related_performer', policy=>'bounded_influence', weight=>0.8,
    signal_interpretation=>'positive_presence', confidence_handling=>'multiply', combination=>'independent'}];
my $neutral_selection = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('fixture', [qw(a b)], $neutral_policies,
    {valid=>1, v3_signals=>[{candidate_id=>'b', channel=>'related_performer', scope=>'global', score=>0.2, confidence=>0}]});
my $neutral_report = Plugins::BlissMixerLab::GenericSimilarityPresentation::profile($metadata, $neutral_policies, $neutral_selection);
is(Plugins::BlissMixerLab::GenericSimilarityPresentation::tier($neutral_report, 'b'), '',
    'a zero-confidence signal with no adjustment is not presented as an applied match');
is_deeply(Plugins::BlissMixerLab::GenericSimilarityPresentation::summary($neutral_report, 2),
    ['Example artists=0/2 (bounded-influence=80%)'],
    'a configured provider remains visible when none of the candidates matched');
ok(!Plugins::BlissMixerLab::GenericSimilarityPresentation::profile(
    {%$metadata, source_label=>"Injected\nline"}, $policies, $selection),
    'untrusted control characters in a source label disable specialized presentation');
my $bounded_sum = [{channel=>'related_performer', policy=>'bounded_influence', weight=>0.8}];
ok(!Plugins::BlissMixerLab::GenericSimilarityPresentation::profile($metadata, $bounded_sum, $selection),
    'a jointly clamped policy falls back to generic reporting rather than inventing per-channel factors');
done_testing;
