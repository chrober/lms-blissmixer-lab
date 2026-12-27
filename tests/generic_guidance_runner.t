use strict;
use warnings;
use Test::More;
BEGIN {
    require './BlissMixerLab/GenericGuidanceSelection.pm';
    $INC{'Plugins/BlissMixerLab/GenericGuidanceSelection.pm'} = __FILE__;
    require './BlissMixerLab/GenericSimilarityPresentation.pm';
    $INC{'Plugins/BlissMixerLab/GenericSimilarityPresentation.pm'} = __FILE__;
}
require './BlissMixerLab/GenericGuidanceRunner.pm';

my $budget = Plugins::BlissMixerLab::GenericGuidanceRunner->can('deadline_ms') || sub { undef };
is($budget->({}), 2000,
    'a provider without a budget declaration retains the default deadline');
is($budget->({provider=>{descriptor=>{
    native_spi=>{host_budget_ms=>12000}}}}), 12000,
    'a provider can request a bounded end-to-end budget covering native preparation');
is($budget->({provider=>{descriptor=>{
    native_spi=>{host_budget_ms=>999999}}}}), 15000,
    'the host caps an excessive provider budget');
is($budget->({provider=>{descriptor=>{
    native_spi=>{host_budget_ms=>'invalid'}}}}), 2000,
    'an invalid budget cannot remove the host deadline');
is($budget->({provider=>{descriptor=>{
    native_spi=>{host_budget_ms=>'000010'}}}}), 10,
    'leading zeroes do not turn a small requested budget into the maximum');
my $native_deadline = Plugins::BlissMixerLab::GenericGuidanceRunner->can('native_deadline_ms') || sub { undef };
is($native_deadline->({provider=>{descriptor=>{native_spi=>{realtime_score_deadline_ms=>500}}}}), 500,
    'provider-declared real-time native score budget is available to the host');
ok(!defined($native_deadline->({provider=>{descriptor=>{native_spi=>{realtime_score_deadline_ms=>0}}}})),
    'zero cannot disable the native deadline');
is($native_deadline->({provider=>{descriptor=>{native_spi=>{realtime_score_deadline_ms=>999999}}}}), 15000,
    'real-time native deadlines are bounded by the host');

my @contexts = map { {provider=>{provider_id=>$_}, resolved=>{effective=>{}},
    policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.5}]} } qw(first failing second);
my $similarity_context = {provider=>{provider_id=>'third-party', descriptor=>{presentation=>{
    similarity_logging=>{source_label=>'Example', compact_label=>'example',
        channel_roles=>{related_performer=>'artist'}}}}},
    policies=>[{channel=>'related_performer', policy=>'bounded_influence', weight=>0.8}],
    scoring_options=>{related_performer=>{signal_interpretation=>'positive_presence',
        confidence_handling=>'ignore', combination=>'independent'}}};
my $no_match_profiles;
Plugins::BlissMixerLab::GenericGuidanceRunner::run([$similarity_context], [qw(a b)], {
    score=>sub { $_[1]->({valid=>1, v3_signals=>[]}) },
}, sub { $no_match_profiles = shift });
is(scalar @$no_match_profiles, 1, 'a successful similarity provider remains visible even when there are no matches');
is_deeply(Plugins::BlissMixerLab::GenericSimilarityPresentation::summary(
    $no_match_profiles->[0]{similarity_report}, 2), ['Example artists=0/2 (bounded-influence=80%)'],
    'zero-match summary uses provider-owned roles and the selected policy');
my $with_history;
Plugins::BlissMixerLab::GenericGuidanceRunner::run([$similarity_context], [qw(a b)], {
    score=>sub { $_[1]->({valid=>1, v3_signals=>[{candidate_id=>'a', channel=>'related_performer',
        scope=>'global', score=>1, confidence=>1}]}) },
    history_profile=>sub { return {active=>1, marker=>'history-presentation'} },
}, sub { $with_history=shift });
is($with_history->[0]{history_report}{marker}, 'history-presentation',
    'provider-neutral history presentation is attached without replacing generic scoring');
cmp_ok(abs($with_history->[0]{by_candidate}{a}{weight} - 10 ** 0.8), '<', 1e-10,
    'history presentation does not add a second adjustment');
my (@called, $answer, $callbacks);
Plugins::BlissMixerLab::GenericGuidanceRunner::run(\@contexts, ['a'], {
    score=>sub {
        my ($context, $done) = @_;
        my $id = $context->{provider}{provider_id};
        push @called, $id;
        $done->($id eq 'failing' ? {valid=>0} : {valid=>1, v3_signals=>[
            {candidate_id=>'a', channel=>'rating', scope=>'global', score=>1, confidence=>1}]});
        $done->({valid=>0});
    },
    is_current=>sub { 1 },
}, sub { $answer = shift; $callbacks++ });
is_deeply(\@called, [qw(first failing second)], 'providers are scored once and a failure does not stop others');
is(scalar @$answer, 2, 'successful provider profiles are retained');
is($callbacks, 1, 'completion is delivered once despite duplicate provider callbacks');
my $interpreted_context = {provider=>{provider_id=>'custom'},
    policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.8}],
    scoring_options=>{rating=>{signal_interpretation=>'positive_presence',
        confidence_handling=>'ignore', combination=>'independent', weight=>-1}}};
my $interpreted_profiles;
Plugins::BlissMixerLab::GenericGuidanceRunner::run([$interpreted_context], ['a'], {
    score=>sub { $_[1]->({valid=>1, v3_signals=>[
        {candidate_id=>'a', channel=>'rating', scope=>'global', score=>0.2, confidence=>0.8}]}) },
}, sub { $interpreted_profiles = shift });
cmp_ok(abs(($interpreted_profiles->[0]{by_candidate}{a}{weight} || 0) - 10 ** 0.8), '<', 1e-10,
    'host scoring interpretation is applied without changing the native wire policy');
is_deeply($interpreted_context->{policies}, [{channel=>'rating', policy=>'bounded_influence', weight=>0.8}],
    'host-only scoring options cannot replace or mutate the native wire policy');
my $recovered_profile;
Plugins::BlissMixerLab::GenericGuidanceRunner::run([$contexts[0]], ['a'], {
    score=>sub { $_[1]->({valid=>1, v3_signals=>[
        {candidate_id=>'a', channel=>'rating', scope=>'global', score=>'invalid', confidence=>1},
        {candidate_id=>'a', channel=>'rating', scope=>'global', score=>1, confidence=>1},
    ]}) },
}, sub { $recovered_profile = shift });
is(scalar @$recovered_profile, 1, 'a malformed signal does not discard a later valid provider result');
cmp_ok(abs(($recovered_profile->[0]{by_candidate}{a}{weight} || 0) - 10 ** 0.5), '<', 1e-10,
    'the valid signal reaches the candidate selection profile');
my ($active_only, $with_observation, $observations);
my $active_context = {provider=>{provider_id=>'active'},
    policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.5}]};
my $observer_context = {provider=>{provider_id=>'observer'}, mode=>'observe',
    policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0}]};
my $score_fixture = sub {
    my ($context, $done) = @_;
    $done->({valid=>1, diagnostics=>{state=>'ok'}, v3_signals=>[
        {candidate_id=>'a', channel=>'rating', scope=>'global', score=>0.8, confidence=>1},
        {candidate_id=>'outside', channel=>'rating', scope=>'global', score=>1, confidence=>1},
    ]});
};
Plugins::BlissMixerLab::GenericGuidanceRunner::run([$active_context], ['a'], {score=>$score_fixture},
    sub { $active_only=shift });
Plugins::BlissMixerLab::GenericGuidanceRunner::run([$active_context, $observer_context], ['a'], {score=>$score_fixture},
    sub { ($with_observation, $observations)=@_ });
is_deeply($with_observation, $active_only, 'observed signals do not alter active selection profiles');
is($observations->[0]{provider_id}, 'observer', 'observation identifies the scored provider');
is($observations->[0]{by_candidate}{a}{contributions}[0]{score}, 0.8,
    'observation returns the actual validated nonzero signal');
ok(!exists $observations->[0]{by_candidate}{outside}, 'observation excludes non-admitted candidates');
is($observations->[0]{diagnostics}{state}, 'ok', 'observation retains provider diagnostics separately');
my ($observer_only_profiles, $observer_only_results);
Plugins::BlissMixerLab::GenericGuidanceRunner::run([$observer_context], ['a'], {score=>$score_fixture},
    sub { ($observer_only_profiles, $observer_only_results)=@_ });
is_deeply($observer_only_profiles, [], 'an observer alone produces no selection profile');
is($observer_only_results->[0]{by_candidate}{a}{contributions}[0]{score}, 0.8,
    'an observer alone still produces its signal');
my $target_observer = {provider=>{provider_id=>'observer'}, mode=>'observe',
    policies=>[{channel=>'rating', policy=>'target_share', weight=>0, target_percent=>75}]};
my ($target_profiles, $target_observations);
Plugins::BlissMixerLab::GenericGuidanceRunner::run([$target_observer], ['a'], {score=>$score_fixture},
    sub { ($target_profiles, $target_observations)=@_ });
is_deeply($target_profiles, [], 'observed target-share policy never affects candidate selection');
is($target_observations->[0]{by_candidate}{a}{contributions}[0]{score}, 0.8,
    'observed target-share policy retains the actual provider signal');
my ($failure_profiles, $failure_observations);
Plugins::BlissMixerLab::GenericGuidanceRunner::run([$observer_context, $active_context], ['a'], {
    score=>sub { my ($context, $done)=@_; $context->{mode} ? $done->({valid=>0}) : $score_fixture->($context, $done) },
}, sub { ($failure_profiles, $failure_observations)=@_ });
is_deeply($failure_profiles, $active_only, 'a failed observer does not disable active guidance');
is_deeply($failure_observations, [], 'a failed observer does not fabricate observations');
srand(9127);
my $expected_random = rand();
srand(9127);
Plugins::BlissMixerLab::GenericGuidanceRunner::run([$observer_context], ['a'], {score=>$score_fixture}, sub {});
is(rand(), $expected_random, 'observation processing does not consume selection random numbers');
my $metadata_context = [{provider=>{provider_id=>'custom', descriptor=>{presentation=>{
    channel_labels=>{rating=>'RATING_LABEL'}}}}, resolved=>{effective=>{}},
    policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.5}]}];
my $presented;
Plugins::BlissMixerLab::GenericGuidanceRunner::run($metadata_context, ['a'], {
    score=>sub { $_[1]->({valid=>1, v3_signals=>[{candidate_id=>'a', channel=>'rating', scope=>'global', score=>1, confidence=>1}]}) },
}, sub { $presented = shift });
is($presented->[0]{presentation}{channel_labels}{rating}, 'RATING_LABEL',
    'provider presentation metadata follows scored candidates for logging');
my $stale;
Plugins::BlissMixerLab::GenericGuidanceRunner::run(\@contexts, ['a'], {
    score=>sub { die 'stale mix must not start another provider' }, is_current=>sub { 0 },
}, sub { $stale = shift });
is_deeply($stale, [], 'queue or library changes stop further scoring');
my ($timeout, $after_timeout, $late_callback, @timeouts);
Plugins::BlissMixerLab::GenericGuidanceRunner::run([@contexts[0,2]], ['a'], {
    is_current=>sub { 1 },
    start_deadline=>sub { my ($cb) = @_; $timeout = $cb; return sub { push @timeouts, 'cancelled' } },
    score=>sub { my ($context, $done) = @_; if ($context->{provider}{provider_id} eq 'first') { $late_callback = $done; return }
        $done->({valid=>1, v3_signals=>[{candidate_id=>'a', channel=>'rating', scope=>'global', score=>1, confidence=>1}]}); },
}, sub { $after_timeout = shift });
ok(!defined $after_timeout, 'asynchronous provider is awaited only until its deadline');
$timeout->();
is(scalar @$after_timeout, 1, 'a timed-out provider does not prevent later providers from scoring');
is(scalar @timeouts, 2, 'per-provider deadlines are cancelled after completion or timeout');
$late_callback->({valid=>1, v3_signals=>[{candidate_id=>'a', channel=>'rating', scope=>'global', score=>1, confidence=>1}]});
is(scalar @$after_timeout, 1, 'a late provider response cannot alter a completed mix');

{
    my ($answer, $completed, @cancelled);
    Plugins::BlissMixerLab::GenericGuidanceRunner::run([@contexts[0,2]], ['a'], {
        start_deadline=>sub { my ($callback,$context)=@_; my $id=$context->{provider}{provider_id};
            return sub { push @cancelled, $id } },
        score=>sub { my ($context,$done)=@_;
            die 'provider transport failed' if $context->{provider}{provider_id} eq 'first';
            $done->({valid=>1,v3_signals=>[
                {candidate_id=>'a',channel=>'rating',scope=>'global',score=>1,confidence=>1}]});
        },
    }, sub { $answer=shift; $completed++ });
    is($completed,1,'provider exception does not prevent or duplicate completion');
    is(scalar @$answer,1,'healthy guidance survives another provider exception');
    is($answer->[0]{provider_id},'second','only the healthy provider contributes');
    is_deeply(\@cancelled,[qw(first second)],'both deadlines are cancelled after exception and success');
}

# Two players can have provider calls in flight at once. A queue/library
# change invalidating one must not clear, complete, or contaminate the other.
{
    my (%replies, %results, %completions);
    my $first_current = 1;
    for my $player (qw(first-player second-player)) {
        my $candidate = $player eq 'first-player' ? 'first-track' : 'second-track';
        my $context = {provider=>{provider_id=>$player},
            policies=>[{channel=>'rating',policy=>'bounded_influence',weight=>0.5}]};
        Plugins::BlissMixerLab::GenericGuidanceRunner::run([$context], [$candidate], {
            is_current=>sub { $player eq 'first-player' ? $first_current : 1 },
            score=>sub { $replies{$player} = $_[1] },
        }, sub { $results{$player} = shift; $completions{$player}++ });
    }
    $first_current = 0;
    $replies{'first-player'}->({valid=>1,v3_signals=>[
        {candidate_id=>'first-track',channel=>'rating',scope=>'global',score=>1,confidence=>1}]});
    is_deeply($results{'first-player'}, [], 'stale first player receives no guidance');
    ok(!exists $results{'second-player'}, 'first player completion does not complete the second');
    $replies{'second-player'}->({valid=>1,v3_signals=>[
        {candidate_id=>'second-track',channel=>'rating',scope=>'global',score=>1,confidence=>1},
        {candidate_id=>'first-track',channel=>'rating',scope=>'global',score=>1,confidence=>1}]});
    is(scalar @{$results{'second-player'}}, 1, 'second player retains its healthy guidance');
    ok(exists $results{'second-player'}[0]{by_candidate}{'second-track'}, 'second player receives its own candidate');
    ok(!exists $results{'second-player'}[0]{by_candidate}{'first-track'}, 'other player candidate is not admitted');
    is_deeply(\%completions, {'first-player'=>1,'second-player'=>1}, 'both player requests complete exactly once');
}
done_testing();
