package Plugins::BlissMixerLab::LibraryTransition;

use strict;
use warnings;

sub new { bless { players => {} }, shift }

sub observe {
    my ($self, $player, $library) = @_;
    return unless defined $player && defined $library;
    my $state = $self->{players}{$player};
    unless ($state) {
        $self->{players}{$player} = { current => $library };
        return;
    }
    return if $state->{current} eq $library;
    $state->{current} = $library;
    $state->{generation} = ($state->{generation} || 0) + 1;
    $state->{pending} = $library;
}

sub changed {
    my ($self, $player, $old, $new) = @_;
    return unless defined($old) && defined($new);
    $self->observe($player, $old) unless $self->{players}{$player};
    $self->observe($player, $new);
}

sub generation {
    my ($self, $player) = @_;
    return ($self->{players}{$player} || {})->{generation} || 0;
}

sub pending {
    my ($self, $player, $library) = @_;
    my $state = $self->{players}{$player} || return 0;
    return defined($library) && defined($state->{pending}) && $state->{pending} eq $library ? 1 : 0;
}

sub success {
    my ($self, $player, $library, $generation) = @_;
    return unless $self->pending($player, $library);
    return if defined($generation) && $self->generation($player) != $generation;
    delete $self->{players}{$player}{pending};
}

sub should_retry {
    my ($self, $player, $library, $enabled, $filter_genres, $retried) = @_;
    return $enabled && $filter_genres && !$retried && $self->pending($player, $library) ? 1 : 0;
}

1;
