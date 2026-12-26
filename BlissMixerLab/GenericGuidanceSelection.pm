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
            # Host-side scoring choices; defaults preserve the existing generic
            # behavior. These are not native wire-policy fields.
            my $interpretation = exists($policy->{signal_interpretation}) ? $policy->{signal_interpretation} : 'signed_score';
            my $confidence = exists($policy->{confidence_handling}) ? $policy->{confidence_handling} : 'multiply';
            my $combination = exists($policy->{combination}) ? $policy->{combination} : 'bounded_sum';
            next unless defined($weight) && defined($interpretation) && !ref($interpretation)
                && $interpretation =~ /\A(?:signed_score|positive_score|positive_presence)\z/
                && defined($confidence) && !ref($confidence) && $confidence =~ /\A(?:multiply|ignore)\z/
                && defined($combination) && !ref($combination) && $combination =~ /\A(?:bounded_sum|independent|bounded_family)\z/;
            $weights{$policy->{channel}} = {weight=>$weight, interpretation=>$interpretation,
                confidence=>$confidence, combination=>$combination};
        } elsif (($policy->{policy} || '') eq 'target_share') {
            my $target = $policy->{target_percent};
            my $weight = _number($policy->{weight});
            my $confidence = exists($policy->{confidence_handling}) ? $policy->{confidence_handling} : 'multiply';
            $targets{$policy->{channel}} = {percent=>0 + $target, confidence=>$confidence}
                if defined($weight) && $weight > 0
                && defined($target) && !ref($target)
                && $target =~ /\A\d+\z/ && $target > 0 && $target <= 100
                && defined($confidence) && !ref($confidence) && $confidence =~ /\A(?:multiply|ignore)\z/;
        }
    }
    # Until joint target semantics exist, never combine multiple target goals.
    if (keys(%targets) > 1) {
        $profile->{target_conflict} = 1;
        %targets = ();
    }
    my (%family_weights, %family_seen);
    for my $signal (@{$result->{v3_signals}}) {
        next unless ref($signal) eq 'HASH';
        my ($candidate, $channel) = @$signal{qw(candidate_id channel)};
        next unless defined($candidate) && !ref($candidate) && $admitted{$candidate}
            && defined($channel) && !ref($channel) && ref($weights{$channel}) eq 'HASH'
            && $weights{$channel}{combination} eq 'bounded_family' && ($signal->{scope} || '') eq 'global';
        my $score = _number($signal->{score});
        my $confidence = _number($signal->{confidence});
        next unless defined($score) && defined($confidence) && $confidence >= 0;
        next if $family_seen{$candidate}{$channel}++;
        my $family = ref($signal->{observation}) eq 'HASH' ? $signal->{observation}{guidance_family_v1} : undef;
        next unless defined($family) && !ref($family) && $family =~ /\A[a-z0-9_]{1,64}\z/;
        $family_weights{$candidate}{$family} += abs($weights{$channel}{weight})
            if $confidence > 0 || $weights{$channel}{confidence} eq 'ignore';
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
            $target_signals{$channel}{$candidate} = $signal if $score > 0
                && ($confidence > 0 || $targets{$channel}{confidence} eq 'ignore');
            next unless exists $weights{$channel};
        }
        my $scoring = $weights{$channel};
        my $family;
        if ($scoring->{combination} eq 'bounded_family') {
            $family = ref($signal->{observation}) eq 'HASH' ? $signal->{observation}{guidance_family_v1} : undef;
            next unless defined($family) && !ref($family) && $family =~ /\A[a-z0-9_]{1,64}\z/;
        }
        my $interpreted = $scoring->{interpretation} eq 'positive_presence' ? ($score > 0 ? 1 : 0)
            : $scoring->{interpretation} eq 'positive_score' ? ($score > 0 ? $score : 0) : $score;
        my $contribution = $interpreted * ($scoring->{confidence} eq 'multiply' ? $confidence : 1)
            * $scoring->{weight};
        if (defined $family) {
            my $denominator = $family_weights{$candidate}{$family} || 0;
            $contribution /= $denominator if $denominator > 1;
        }
        my $entry = $profile->{by_candidate}{$candidate} ||= {contributions=>[], adjustment=>0};
        if ($scoring->{combination} eq 'independent' || $scoring->{combination} eq 'bounded_family') {
            $entry->{independent_adjustment} += $contribution;
        } else {
            $entry->{adjustment} += $contribution;
        }
        my $trace = {channel=>$channel, score=>$score, confidence=>$confidence,
            policy=>'bounded_influence', interpretation=>$scoring->{interpretation},
            confidence_handling=>$scoring->{confidence}, combination=>$scoring->{combination},
            effective_score=>$interpreted, policy_weight=>$scoring->{weight},
            contribution=>$contribution, explanations=>ref($signal->{explanations}) eq 'ARRAY'
                ? $signal->{explanations} : []};
        $trace->{observation} = {%{$signal->{observation}}} if ref($signal->{observation}) eq 'HASH';
        $trace->{family} = $family if defined $family;
        # A bounded sum is clamped as a whole; only independent adjustments
        # have a meaningful per-channel multiplier.
        $trace->{applied_multiplier} = exp(log(10) * $contribution)
            if $scoring->{combination} eq 'independent' || $scoring->{combination} eq 'bounded_family';
        push @{$entry->{contributions}}, $trace;
    }
    for my $entry (values %{$profile->{by_candidate}}) {
        my $adjustment = $entry->{adjustment};
        $adjustment = 1 if $adjustment > 1;
        $adjustment = -1 if $adjustment < -1;
        $entry->{weight} = exp(log(10) * ($adjustment + ($entry->{independent_adjustment} || 0)));
    }
    for my $channel (keys %targets) {
        my $signals = $target_signals{$channel} || {};
        my $multiplier = target_share_multiplier($candidates, $signals, $targets{$channel}{percent});
        for my $candidate (keys %$signals) {
            my $signal = $signals->{$candidate};
            my $entry = $profile->{by_candidate}{$candidate} ||= {contributions=>[], adjustment=>0, weight=>1};
            $entry->{weight} *= $multiplier;
            push @{$entry->{contributions}}, {channel=>$channel, score=>0 + $signal->{score},
                confidence=>0 + $signal->{confidence}, contribution=>log($multiplier) / log(10),
                policy=>'target_share', target_percent=>$targets{$channel}{percent},
                confidence_handling=>$targets{$channel}{confidence}, applied_multiplier=>$multiplier,
                explanations=>ref($signal->{explanations}) eq 'ARRAY' ? $signal->{explanations} : []};
        }
    }
    return $profile;
}

1;
