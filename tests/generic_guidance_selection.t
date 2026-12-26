use strict;
use warnings;
use Test::More;
require './BlissMixerLab/GenericGuidanceSelection.pm';

my $policy = [{channel=>'personal_rating', policy=>'bounded_influence', weight=>0.5}];
my $result = {valid=>1, v3_signals=>[
    {candidate_id=>'a', channel=>'personal_rating', scope=>'global', score=>0.8, confidence=>0.5,
        explanations=>[{message_key=>'rating.observed', parameters=>{stars=>4}}]},
    {candidate_id=>'b', channel=>'personal_rating', scope=>'global', score=>-0.8, confidence=>1},
    {candidate_id=>'intruder', channel=>'personal_rating', scope=>'global', score=>1, confidence=>1},
    {candidate_id=>'a', channel=>'unselected', scope=>'global', score=>1, confidence=>1},
]};
my $profile = Plugins::BlissMixerLab::GenericGuidanceSelection::profile(
    'third-party', ['a','b','c'], $policy, $result);
cmp_ok(abs($profile->{by_candidate}{a}{weight} - 10 ** 0.2), '<', 1e-10,
    'positive bounded evidence boosts the admitted candidate');
cmp_ok(abs($profile->{by_candidate}{b}{weight} - 10 ** -0.4), '<', 1e-10,
    'negative evidence lowers the admitted candidate weight');
ok(!exists $profile->{by_candidate}{c}, 'missing evidence remains neutral');
ok(!exists $profile->{by_candidate}{intruder}, 'provider cannot add an ineligible candidate');
is($profile->{by_candidate}{a}{contributions}[0]{explanations}[0]{message_key}, 'rating.observed',
    'structured provider explanation is retained for reporting');
my $trace = $profile->{by_candidate}{a}{contributions}[0];
is_deeply([@$trace{qw(policy interpretation confidence_handling combination effective_score policy_weight)}],
    ['bounded_influence', 'signed_score', 'multiply', 'bounded_sum', 0.8, 0.5],
    'bounded contribution retains its scoring semantics for generic diagnostics');
ok(!exists $trace->{applied_multiplier},
    'a jointly clamped bounded sum does not claim an independent multiplier');
is_deeply(Plugins::BlissMixerLab::GenericGuidanceSelection::profile(
    'third-party', ['a'], $policy, {valid=>0}), {provider_id=>'third-party', by_candidate=>{}},
    'failed provider is neutral');

my $after_invalid = Plugins::BlissMixerLab::GenericGuidanceSelection::profile(
    'third-party', ['a', 'b'], $policy, {valid=>1, v3_signals=>[
        {candidate_id=>'a', channel=>'personal_rating', scope=>'global', score=>'invalid', confidence=>1},
        {candidate_id=>'a', channel=>'personal_rating', scope=>'global', score=>0.8, confidence=>1},
        {candidate_id=>'b', channel=>'personal_rating', scope=>'global', score=>0.4, confidence=>-1},
        {candidate_id=>'b', channel=>'personal_rating', scope=>'global', score=>0.6, confidence=>1},
        {candidate_id=>'b', channel=>'personal_rating', scope=>'global', score=>-1, confidence=>1},
    ]});
cmp_ok(abs(($after_invalid->{by_candidate}{a}{weight} || 0) - 10 ** 0.4), '<', 1e-10,
    'invalid score does not suppress a later valid signal for the same candidate and channel');
cmp_ok(abs(($after_invalid->{by_candidate}{b}{weight} || 0) - 10 ** 0.3), '<', 1e-10,
    'invalid confidence does not suppress a later valid signal, and subsequent duplicates are ignored');
my $target_helper = Plugins::BlissMixerLab::GenericGuidanceSelection->can('target_share_multiplier');
my $target_weight = $target_helper ? $target_helper->([qw(a b c)], {b=>1, outside=>1}, 75) : 0;
cmp_ok(abs($target_weight - 3.3 / sqrt(0.1)), '<', 1e-10,
    'target share uses the ranked admitted pool, not provider-only candidates');
is($target_helper ? $target_helper->([qw(a b c)], {b=>1}, 100) : undef,
    1_000_000, 'a 100 percent target uses a bounded maximum multiplier');
is($target_helper ? $target_helper->([qw(a b c)], {a=>1,b=>1,c=>1}, 75) : undef,
    1, 'a pool with no alternative stays neutral');
is($target_helper ? $target_helper->([qw(a b c)], {outside=>1}, 75) : undef,
    1, 'no admitted support stays neutral');
is($target_helper ? $target_helper->([qw(a b c)], {b=>1}, 0) : undef,
    1, 'a zero target stays neutral');
my $target_profile = Plugins::BlissMixerLab::GenericGuidanceSelection::profile(
    'third-party', [qw(a b c)], [
        {channel=>'related', policy=>'target_share', weight=>0.75, target_percent=>75},
        {channel=>'rating', policy=>'bounded_influence', weight=>0.5},
    ], {valid=>1, v3_signals=>[
        {candidate_id=>'a', channel=>'related', scope=>'global', score=>-0.8, confidence=>1},
        {candidate_id=>'b', channel=>'related', scope=>'global', score=>0.8, confidence=>1},
        {candidate_id=>'c', channel=>'related', scope=>'global', score=>0.8, confidence=>0},
        {candidate_id=>'outside', channel=>'related', scope=>'global', score=>1, confidence=>1},
        {candidate_id=>'b', channel=>'rating', scope=>'global', score=>0.4, confidence=>1},
    ]});
cmp_ok(abs(($target_profile->{by_candidate}{b}{contributions}[1]{applied_multiplier} || 0)
    - 3.3 / sqrt(0.1)), '<', 1e-10,
    'target-share trace retains the applied multiplier for generic diagnostics');
cmp_ok(abs(($target_profile->{by_candidate}{b}{weight} || 0) - (3.3 / sqrt(0.1)) * 10 ** 0.2),
    '<', 1e-10, 'generic target share combines with bounded guidance inside the admitted pool');
ok(!exists $target_profile->{by_candidate}{outside}, 'target share cannot add an ineligible candidate');
ok(!exists($target_profile->{by_candidate}{a}) || $target_profile->{by_candidate}{a}{weight} == 1,
    'negative target evidence does not confer positive support');
ok(!exists($target_profile->{by_candidate}{c}) || $target_profile->{by_candidate}{c}{weight} == 1,
    'zero-confidence target evidence is neutral');
my $zero_target = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('third-party', [qw(a b)],
    [{channel=>'related', policy=>'target_share', weight=>0, target_percent=>75}],
    {valid=>1, v3_signals=>[{candidate_id=>'b', channel=>'related', scope=>'global', score=>1, confidence=>1}]});
ok(!exists($zero_target->{by_candidate}{b}) || $zero_target->{by_candidate}{b}{weight} == 1,
    'zero-weight target guidance cannot affect selection');
my $target_ignoring_confidence = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('fixture', [qw(a b c)],
    [{channel=>'related', policy=>'target_share', weight=>0.75, target_percent=>75, confidence_handling=>'ignore'}],
    {valid=>1, v3_signals=>[{candidate_id=>'b', channel=>'related', scope=>'global', score=>0.2, confidence=>0}]});
cmp_ok(abs(($target_ignoring_confidence->{by_candidate}{b}{weight} || 0) - 3.3 / sqrt(0.1)),
    '<', 1e-10, 'an explicitly declared target policy may preserve legacy confidence handling');
my $conflicting_targets = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('third-party', [qw(a b)], [
    {channel=>'related', policy=>'target_share', weight=>0.75, target_percent=>75},
    {channel=>'other', policy=>'target_share', weight=>0.5, target_percent=>50},
    {channel=>'rating', policy=>'bounded_influence', weight=>0.5},
], {valid=>1, v3_signals=>[
    {candidate_id=>'b', channel=>'related', scope=>'global', score=>1, confidence=>1},
    {candidate_id=>'b', channel=>'other', scope=>'global', score=>1, confidence=>1},
    {candidate_id=>'b', channel=>'rating', scope=>'global', score=>0.4, confidence=>1},
]});
cmp_ok(abs(($conflicting_targets->{by_candidate}{b}{weight} || 0) - 10 ** 0.2), '<', 1e-10,
    'conflicting target shares are neutral while independent bounded guidance remains active');
ok($conflicting_targets->{target_conflict}, 'conflicting targets remain visible for host diagnostics');
for my $option (
    {signal_interpretation=>'unknown'}, {confidence_handling=>'unknown'}, {combination=>'unknown'},
) {
    my $invalid = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('fixture', ['a'],
        [{channel=>'rating', policy=>'bounded_influence', weight=>0.5, %$option}],
        {valid=>1, v3_signals=>[{candidate_id=>'a', channel=>'rating', scope=>'global', score=>1, confidence=>1}]});
    ok(!exists($invalid->{by_candidate}{a}), 'unknown scoring semantics are neutral rather than guessed');
}
my $invalid_target = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('fixture', [qw(a b)],
    [{channel=>'related', policy=>'target_share', weight=>0.75, target_percent=>75, confidence_handling=>'unknown'}],
    {valid=>1, v3_signals=>[{candidate_id=>'b', channel=>'related', scope=>'global', score=>1, confidence=>1}]});
ok(!exists($invalid_target->{by_candidate}{b}), 'unknown target confidence handling is neutral');
my $family_profile = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('independent-provider', ['a'], [
    {channel=>'track_count', policy=>'bounded_influence', weight=>-0.8, combination=>'bounded_family'},
    {channel=>'album_count', policy=>'bounded_influence', weight=>-0.6, combination=>'bounded_family'},
    {channel=>'recent', policy=>'bounded_influence', weight=>-0.4, combination=>'bounded_family'},
    {channel=>'age', policy=>'bounded_influence', weight=>0.3, combination=>'independent'},
], {valid=>1, v3_signals=>[
    {candidate_id=>'a', channel=>'track_count', scope=>'global', score=>-0.5, confidence=>1, observation=>{guidance_family_v1=>'counts', count=>3}},
    {candidate_id=>'a', channel=>'album_count', scope=>'global', score=>-0.5, confidence=>1, observation=>{guidance_family_v1=>'counts'}},
    {candidate_id=>'a', channel=>'recent', scope=>'global', score=>-1, confidence=>1, observation=>{guidance_family_v1=>'recency'}},
    {candidate_id=>'a', channel=>'age', scope=>'global', score=>0.5, confidence=>1},
]});
cmp_ok(abs(($family_profile->{by_candidate}{a}{weight} || 0) - 10 ** 1.05), '<', 1e-10,
    'bounded families normalize within each family and combine independently');
is($family_profile->{by_candidate}{a}{contributions}[0]{observation}{count}, 3,
    'provider observations survive into the generic selection trace');
my $missing_family = Plugins::BlissMixerLab::GenericGuidanceSelection::profile('fixture', ['a'],
    [{channel=>'count', policy=>'bounded_influence', weight=>0.8, combination=>'bounded_family'}],
    {valid=>1, v3_signals=>[{candidate_id=>'a', channel=>'count', scope=>'global', score=>1, confidence=>1}]});
ok(!exists($missing_family->{by_candidate}{a}), 'a family policy without a valid family stays neutral');
done_testing();
