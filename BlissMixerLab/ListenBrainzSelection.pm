package Plugins::BlissMixerLab::ListenBrainzSelection;
use strict;
use warnings;
sub prepare {
    my ($tracks, $evidence, $policy) = @_;
    return {} unless ref($evidence) eq 'HASH' && $evidence->{valid};
    $policy ||= {};
    my $artist = ref($evidence->{artist_candidates}) eq 'HASH' ? $evidence->{artist_candidates} : {};
    my $recordings = ref($evidence->{track_candidates}) eq 'HASH' ? $evidence->{track_candidates} : {};
    my $level = _percent($policy->{artist_level});
    my $track_level = _percent($policy->{track_guidance});
    my $artist_boost = exp(log(10) * $level / 100);
    if (($policy->{artist_strategy} || '') eq 'target_share') {
        my ($matched, $other) = (0, 0);
        my $n = scalar @$tracks;
        for my $i (0 .. $#$tracks) {
            my $url = eval { $tracks->[$i]->url } || '';
            my $base = exp(-log(10) * ($n > 1 ? $i / ($n - 1) : 0));
            ($artist->{$url} ? $matched : $other) += $base;
        }
        $artist_boost = 1;
        if ($level && $matched && $other) {
            $artist_boost = $level == 100 ? 1000000
                : ($level / (100 - $level)) * $other / $matched;
            $artist_boost = 0.000001 if $artist_boost < 0.000001;
        }
    }
    return { artist => $artist, tracks => $recordings, artist_level => $level,
        artist_strategy => $policy->{artist_strategy} || 'bounded_influence',
        artist_boost => $artist_boost, track_level => $track_level };
}
sub weight {
    my ($profile, $track, $entry) = @_;
    return 1 unless $profile && $profile->{artist};
    my $url = eval { $track->url } || '';
    my $artist_match = $profile->{artist_level} && ($profile->{artist}{$url} || 0) > 0;
    my $support = $profile->{tracks}{$url} || 0;
    $support = 0 if $support < 0;
    $support = 1 if $support > 1;
    $entry->{listenbrainz_artist_match} = $artist_match ? 1 : 0;
    $entry->{listenbrainz_track_match} = $profile->{track_level} && $support > 0 ? 1 : 0;
    my $artist_weight = $artist_match ? $profile->{artist_boost} : 1;
    my $track_weight = exp(log(10) * $profile->{track_level} / 100 * $support);
    $entry->{listenbrainz_artist_weight} = $artist_weight;
    $entry->{listenbrainz_track_weight} = $track_weight;
    return $artist_weight * $track_weight;
}
sub _percent {
    my $n = int($_[0] || 0);
    return $n < 0 ? 0 : $n > 100 ? 100 : $n;
}
1;
