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
my $stale;
Plugins::BlissMixerLab::GenericGuidanceRunner::run(\@contexts, ['a'], {
    score=>sub { die 'stale mix must not start another provider' }, is_current=>sub { 0 },
}, sub { $stale = shift });
is_deeply($stale, [], 'queue or library changes stop further scoring');
done_testing();
