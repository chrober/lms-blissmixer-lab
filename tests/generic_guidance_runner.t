use strict;
use warnings;
use Test::More;
BEGIN {
    require './BlissMixerLab/GenericGuidanceSelection.pm';
    $INC{'Plugins/BlissMixerLab/GenericGuidanceSelection.pm'} = __FILE__;
}
require './BlissMixerLab/GenericGuidanceRunner.pm';

my @contexts = map { {provider=>{provider_id=>$_}, resolved=>{effective=>{}},
    policies=>[{channel=>'rating', policy=>'bounded_influence', weight=>0.5}]} } qw(first failing second);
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
done_testing();
