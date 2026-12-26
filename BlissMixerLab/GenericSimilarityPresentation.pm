package Plugins::BlissMixerLab::GenericSimilarityPresentation;

use strict;
use warnings;

# Optional presentation for providers declaring the standard artist/track
# similarity roles. Unknown roles do not affect scoring or generic reporting.
sub profile {
    my ($metadata, $policies, $selection) = @_;
    return unless ref($metadata) eq 'HASH' && ref($metadata->{channel_roles}) eq 'HASH'
        && ref($policies) eq 'ARRAY' && ref($selection) eq 'HASH';
    my ($source, $compact) = @$metadata{qw(source_label compact_label)};
    return unless defined($source) && !ref($source) && length($source) && length($source) <= 80
        && defined($compact) && !ref($compact) && length($compact) && length($compact) <= 80
        && $source !~ /[\x00-\x1f\x7f]/ && $compact !~ /[\x00-\x1f\x7f]/;
    my $report = {source=>$source, compact=>$compact, roles=>{}, candidates=>{}};
    for my $policy (@$policies) {
        next unless ref($policy) eq 'HASH' && defined($policy->{channel}) && !ref($policy->{channel});
        my $role = $metadata->{channel_roles}{$policy->{channel}} || '';
        next unless $role eq 'artist' || $role eq 'track';
        return if $report->{roles}{$role}; # ambiguous presentation; fall back to generic reporting
        my $kind = $policy->{policy} || '';
        next unless $kind eq 'bounded_influence' || ($role eq 'artist' && $kind eq 'target_share');
        return if $kind eq 'bounded_influence' && ($policy->{combination} || 'bounded_sum') ne 'independent';
        my $level = $kind eq 'target_share' ? $policy->{target_percent} : 100 * ($policy->{weight} || 0);
        next unless defined($level) && !ref($level) && $level > 0 && $level <= 100;
        $report->{roles}{$role} = {channel=>$policy->{channel}, policy=>$kind, level=>int($level + 0.5)};
    }
    return unless keys %{$report->{roles}};
    my $by_candidate = ref($selection->{by_candidate}) eq 'HASH' ? $selection->{by_candidate} : {};
    for my $candidate (keys %$by_candidate) {
        my $entry = $by_candidate->{$candidate};
        next unless ref($entry) eq 'HASH' && ref($entry->{contributions}) eq 'ARRAY';
        for my $signal (@{$entry->{contributions}}) {
            next unless ref($signal) eq 'HASH' && defined($signal->{channel}) && ($signal->{score} || 0) > 0;
            my $role = $metadata->{channel_roles}{$signal->{channel}} || '';
            next unless $report->{roles}{$role} && $report->{roles}{$role}{channel} eq $signal->{channel};
            next if ($signal->{policy} || '') eq 'bounded_influence' && !($signal->{contribution} || 0);
            next unless defined($signal->{applied_multiplier}) && !ref($signal->{applied_multiplier});
            $report->{candidates}{$candidate}{$role} = 0 + $signal->{applied_multiplier};
        }
    }
    return $report;
}

sub summary {
    my ($report, $pool) = @_;
    return [] unless ref($report) eq 'HASH' && ref($report->{roles}) eq 'HASH';
    my @lines;
    for my $role (qw(artist track)) {
        my $policy = $report->{roles}{$role} || next;
        my $matches = scalar grep { exists $report->{candidates}{$_}{$role} } keys %{$report->{candidates}};
        if ($role eq 'artist') {
            my $mode = $policy->{policy} eq 'target_share' ? 'target-share' : 'bounded-influence';
            push @lines, sprintf('%s artists=%d/%d (%s=%d%%)', $report->{source}, $matches, $pool, $mode, $policy->{level});
        } else {
            push @lines, sprintf('%s tracks=%d/%d (influence=%d%%)', $report->{source}, $matches, $pool, $policy->{level});
        }
    }
    return \@lines;
}

sub tier {
    my ($report, $candidate) = @_;
    return '' unless ref($report) eq 'HASH';
    my $entry = $report->{candidates}{$candidate} || {};
    my $role = exists($entry->{artist}) ? (exists($entry->{track}) ? 'a+t' : 'a')
        : exists($entry->{track}) ? 't' : '';
    return length($role) ? "$report->{compact} ($role)" : '';
}

sub factors {
    my ($report, $candidate) = @_;
    my $entry = ref($report) eq 'HASH' ? ($report->{candidates}{$candidate} || {}) : {};
    return {artist_weight=>exists($entry->{artist}) ? $entry->{artist} : 1,
        track_weight=>exists($entry->{track}) ? $entry->{track} : 1};
}

1;
