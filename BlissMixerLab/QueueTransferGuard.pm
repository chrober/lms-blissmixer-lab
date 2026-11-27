package Plugins::BlissMixerLab::QueueTransferGuard;

use strict;
use warnings;

sub new { return bless { players => {} }, shift }

sub hold {
    my ($self, $player, $token, $now, $duration) = @_;
    $self->{players}{$player}{$token} = $now + $duration;
}

sub release {
    my ($self, $player, $token) = @_;
    return unless $self->{players}{$player};
    my $removed = delete $self->{players}{$player}{$token};
    delete $self->{players}{$player} unless keys %{$self->{players}{$player}};
    return defined($removed) ? 1 : 0;
}

sub active {
    my ($self, $player, $now) = @_;
    my $holds = $self->{players}{$player} || return 0;
    for my $token (keys %$holds) {
        delete $holds->{$token} if $holds->{$token} <= $now;
    }
    delete $self->{players}{$player} unless keys %$holds;
    return scalar keys %$holds ? 1 : 0;
}

1;
