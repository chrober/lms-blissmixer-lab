package Plugins::BlissMixerLab::GenericGuidanceRunner;
use strict;
use warnings;
use Plugins::BlissMixerLab::GenericGuidanceSelection;
use Plugins::BlissMixerLab::GenericSimilarityPresentation;

sub deadline_ms {
    my $context = shift;
    my $provider = ref($context) eq 'HASH' ? $context->{provider} : undef;
    my $descriptor = ref($provider) eq 'HASH' ? $provider->{descriptor} : undef;
    my $native = ref($descriptor) eq 'HASH' ? $descriptor->{native_spi} : undef;
    my $budget = ref($native) eq 'HASH' ? $native->{host_budget_ms} : undef;
    return 2000 unless defined($budget) && !ref($budget) && $budget =~ /\A[0-9]+\z/ && $budget =~ /[1-9]/;
    $budget =~ s/\A0+//;
    return 15000 if length($budget) > 5 || $budget > 15000;
    return 0 + $budget;
}

sub native_deadline_ms {
    my $context = shift;
    my $provider = ref($context) eq 'HASH' ? $context->{provider} : undef;
    my $descriptor = ref($provider) eq 'HASH' ? $provider->{descriptor} : undef;
    my $native = ref($descriptor) eq 'HASH' ? $descriptor->{native_spi} : undef;
    my $budget = ref($native) eq 'HASH' ? $native->{realtime_score_deadline_ms} : undef;
    return unless defined($budget) && !ref($budget) && $budget =~ /\A[0-9]+\z/ && $budget =~ /[1-9]/;
    $budget =~ s/\A0+//;
    return 15000 if length($budget) > 5 || $budget > 15000;
    return 0 + $budget;
}

sub run {
    my ($contexts, $candidate_ids, $ops, $callback) = @_;
    $contexts = [] unless ref($contexts) eq 'ARRAY';
    $ops = {} unless ref($ops) eq 'HASH';
    my (@profiles, @observations);
    my ($index, $done) = (0, 0);
    my $next;
    $next = sub {
        return if $done;
        my $current = ref($ops->{is_current}) eq 'CODE' ? eval { $ops->{is_current}->() } : 1;
        if (!$current || $index >= @$contexts || ref($ops->{score}) ne 'CODE') {
            $done = 1;
            undef $next;
            $callback->($current ? \@profiles : [], $current ? \@observations : []);
            return;
        }
        my $context = $contexts->[$index++];
        my $delivered = 0;
        my $cancel_deadline;
        my $receive = sub {
            return if $done || $delivered++;
            my $cancel = $cancel_deadline;
            undef $cancel_deadline;
            $cancel->() if ref($cancel) eq 'CODE';
            my $result = shift;
            if (ref($result) eq 'HASH' && $result->{valid}) {
                # The native request retains its real policy; this local copy
                # extracts raw observations without contributing to selection.
                my $policies = $context->{policies};
                my $options = $context->{scoring_options};
                if (ref($policies) eq 'ARRAY' && ref($options) eq 'HASH') {
                    $policies = [map {
                        my $policy = $_;
                        my $channel = ref($policy) eq 'HASH' ? $policy->{channel} : undef;
                        my $extra = defined($channel) && !ref($channel) ? $options->{$channel} : undef;
                        ref($policy) eq 'HASH' && ref($extra) eq 'HASH'
                            ? {%$policy, map { exists($extra->{$_}) ? ($_=>$extra->{$_}) : () }
                                qw(signal_interpretation confidence_handling combination)} : $policy
                    } @$policies];
                }
                if (($context->{mode} || '') eq 'observe' && ref($policies) eq 'ARRAY') {
                    $policies = [map {
                        ref($_) eq 'HASH' && ($_->{policy} || '') eq 'target_share'
                            ? {%$_, policy=>'bounded_influence', weight=>0} : $_
                    } @$policies];
                }
                my $profile = Plugins::BlissMixerLab::GenericGuidanceSelection::profile(
                    $context->{provider}{provider_id}, $candidate_ids, $policies, $result);
                my $descriptor = $context->{provider}{descriptor};
                $profile->{presentation} = $descriptor->{presentation}
                    if ref($descriptor) eq 'HASH' && ref($descriptor->{presentation}) eq 'HASH';
                my $similarity = ref($profile->{presentation}) eq 'HASH'
                    ? Plugins::BlissMixerLab::GenericSimilarityPresentation::profile(
                        $profile->{presentation}{similarity_logging}, $policies, $profile) : undef;
                $profile->{similarity_report} = $similarity if $similarity;
                if (ref($ops->{history_profile}) eq 'CODE') {
                    my $history = eval { $ops->{history_profile}->($context, $result) };
                    $profile->{history_report} = $history if ref($history) eq 'HASH';
                }
                # The second completion value is diagnostic only and must never
                # enter the selection profiles returned as the first value.
                if (($context->{mode} || '') eq 'observe') {
                    $profile->{diagnostics} = $result->{diagnostics}
                        if ref($result->{diagnostics}) eq 'HASH';
                    push @observations, $profile;
                } else {
                    push @profiles, $profile if keys(%{$profile->{by_candidate}}) || $similarity || $profile->{history_report};
                }
            }
            $next->() if $next;
        };
        if (ref($ops->{start_deadline}) eq 'CODE') {
            $cancel_deadline = eval { $ops->{start_deadline}->(sub { $receive->({valid=>0}) }, $context) };
            unless (ref($cancel_deadline) eq 'CODE') { $receive->({valid=>0}); return }
            return if $done || $delivered;
        }
        eval { $ops->{score}->($context, $receive, sub { !$done && !$delivered }); 1 } or $receive->({valid=>0});
    };
    $next->();
    return;
}
1;
