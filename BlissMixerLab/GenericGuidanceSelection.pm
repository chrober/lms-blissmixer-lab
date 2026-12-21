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

# Calibrate one target against the already ranked, host-admitted pool.
sub target_share_multiplier {
    my ($candidates, $supported, $target) = @_;
    return 1 unless ref($candidates) eq 'ARRAY' && @$candidates
        && ref($supported) eq 'HASH' && defined($target) && !ref($target)
        && $target =~ /\A\d+\z/ && $target > 0 && $target <= 100;
    my ($matched, $other) = (0, 0);
    for my $i (0 .. $#$candidates) {
        my $base = exp(-log(10) * (@$candidates > 1 ? $i / $#$candidates : 0));
        ($supported->{$candidates->[$i]} ? $matched : $other) += $base;
    }
    return 1 unless $matched && $other;
    return 1_000_000 if $target == 100;
    my $multiplier = ($target / (100 - $target)) * $other / $matched;
    return $multiplier < 0.000001 ? 0.000001 : $multiplier;
}

sub profile {
    my ($provider_id, $candidates, $policies, $result) = @_;
    my $profile = {provider_id=>$provider_id, by_candidate=>{}};
    return $profile unless ref($result) eq 'HASH' && $result->{valid}
        && ref($result->{v3_signals}) eq 'ARRAY';
    my %admitted = map { $_ => 1 } @{ref($candidates) eq 'ARRAY' ? $candidates : []};
    my (%weights, %targets);
    for my $policy (@{ref($policies) eq 'ARRAY' ? $policies : []}) {
        next unless ref($policy) eq 'HASH' && defined($policy->{channel}) && !ref($policy->{channel});
        if (($policy->{policy} || '') eq 'bounded_influence') {
            my $weight = _number($policy->{weight});
            $weights{$policy->{channel}} = $weight if defined $weight;
        } elsif (($policy->{policy} || '') eq 'target_share') {
            my $target = $policy->{target_percent};
            my $weight = _number($policy->{weight});
            $targets{$policy->{channel}} = 0 + $target if defined($weight) && $weight > 0
                && defined($target) && !ref($target)
                && $target =~ /\A\d+\z/ && $target > 0 && $target <= 100;
        }
    }
    # Until joint target semantics exist, never combine multiple target goals.
    if (keys(%targets) > 1) {
        $profile->{target_conflict} = 1;
        %targets = ();
    }
    my (%seen, %target_signals);
    for my $signal (@{$result->{v3_signals}}) {
        next unless ref($signal) eq 'HASH';
        my ($candidate, $channel) = @$signal{qw(candidate_id channel)};
        next unless defined($candidate) && !ref($candidate) && $admitted{$candidate}
            && defined($channel) && !ref($channel) && (exists($weights{$channel}) || exists($targets{$channel}))
            && ($signal->{scope} || '') eq 'global';
        my $score = _number($signal->{score});
        my $confidence = _number($signal->{confidence});
        next unless defined($score) && defined($confidence) && $confidence >= 0;
        next if $seen{$candidate}{$channel}++;
        if (exists $targets{$channel}) {
            $target_signals{$channel}{$candidate} = $signal if $score > 0 && $confidence > 0;
            next unless exists $weights{$channel};
        }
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
    for my $channel (keys %targets) {
        my $signals = $target_signals{$channel} || {};
        my $multiplier = target_share_multiplier($candidates, $signals, $targets{$channel});
        for my $candidate (keys %$signals) {
            my $signal = $signals->{$candidate};
            my $entry = $profile->{by_candidate}{$candidate} ||= {contributions=>[], adjustment=>0, weight=>1};
            $entry->{weight} *= $multiplier;
            push @{$entry->{contributions}}, {channel=>$channel, score=>0 + $signal->{score},
                confidence=>0 + $signal->{confidence}, contribution=>log($multiplier) / log(10),
                policy=>'target_share', target_percent=>$targets{$channel},
                explanations=>ref($signal->{explanations}) eq 'ARRAY' ? $signal->{explanations} : []};
        }
    }
    return $profile;
}

1;
