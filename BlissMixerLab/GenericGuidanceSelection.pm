package Plugins::BlissMixerLab::GenericGuidanceSelection;

use strict;
use warnings;

sub _number {
    my $value = shift;
    return unless defined($value) && !ref($value)
        && $value =~ /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/;
    my $number = 0 + $value;
    return if $number < -1 || $number > 1;
    return $number;
}

sub profile {
    my ($provider_id, $candidates, $policies, $result) = @_;
    my $profile = {provider_id=>$provider_id, by_candidate=>{}};
    return $profile unless ref($result) eq 'HASH' && $result->{valid}
        && ref($result->{v3_signals}) eq 'ARRAY';
    my %admitted = map { $_ => 1 } @{ref($candidates) eq 'ARRAY' ? $candidates : []};
    my %weights;
    for my $policy (@{ref($policies) eq 'ARRAY' ? $policies : []}) {
        next unless ref($policy) eq 'HASH' && ($policy->{policy} || '') eq 'bounded_influence';
        my $weight = _number($policy->{weight});
        next unless defined($weight) && defined($policy->{channel}) && !ref($policy->{channel});
        $weights{$policy->{channel}} = $weight;
    }
    my %seen;
    for my $signal (@{$result->{v3_signals}}) {
        next unless ref($signal) eq 'HASH';
        my ($candidate, $channel) = @$signal{qw(candidate_id channel)};
        next unless defined($candidate) && !ref($candidate) && $admitted{$candidate}
            && defined($channel) && !ref($channel) && exists($weights{$channel})
            && ($signal->{scope} || '') eq 'global';
        next if $seen{$candidate}{$channel}++;
        my $score = _number($signal->{score});
        my $confidence = _number($signal->{confidence});
        next unless defined($score) && defined($confidence) && $confidence >= 0;
        my $contribution = $score * $confidence * $weights{$channel};
        my $entry = $profile->{by_candidate}{$candidate} ||= {contributions=>[], adjustment=>0};
        $entry->{adjustment} += $contribution;
        push @{$entry->{contributions}}, {channel=>$channel, score=>$score, confidence=>$confidence,
            contribution=>$contribution, explanations=>ref($signal->{explanations}) eq 'ARRAY'
                ? $signal->{explanations} : []};
    }
    for my $entry (values %{$profile->{by_candidate}}) {
        my $adjustment = $entry->{adjustment};
        $adjustment = 1 if $adjustment > 1;
        $adjustment = -1 if $adjustment < -1;
        $entry->{weight} = exp(log(10) * $adjustment);
    }
    return $profile;
}

1;
