package Plugins::BlissMixerLab::GenericGuidanceRunner;
use strict;
use warnings;
use Plugins::BlissMixerLab::GenericGuidanceSelection;

sub run {
    my ($contexts, $candidate_ids, $ops, $callback) = @_;
    $contexts = [] unless ref($contexts) eq 'ARRAY';
    $ops = {} unless ref($ops) eq 'HASH';
    my @profiles;
    my ($index, $done) = (0, 0);
    my $next;
    $next = sub {
        return if $done;
        my $current = ref($ops->{is_current}) eq 'CODE' ? eval { $ops->{is_current}->() } : 1;
        if (!$current || $index >= @$contexts || ref($ops->{score}) ne 'CODE') {
            $done = 1;
            undef $next;
            $callback->($current ? \@profiles : []);
            return;
        }
        my $context = $contexts->[$index++];
        my $delivered = 0;
        my $receive = sub {
            return if $done || $delivered++;
            my $result = shift;
            if (ref($result) eq 'HASH' && $result->{valid}) {
                my $profile = Plugins::BlissMixerLab::GenericGuidanceSelection::profile(
                    $context->{provider}{provider_id}, $candidate_ids, $context->{policies}, $result);
                push @profiles, $profile if keys %{$profile->{by_candidate}};
            }
            $next->() if $next;
        };
        eval { $ops->{score}->($context, $receive); 1 } or $receive->({valid=>0});
    };
    $next->();
    return;
}
1;
