package Plugins::BlissGuidance::Presentation;

use strict;
use warnings;
use JSON::PP ();

sub _text {
    my ($value) = @_;
    return '' if !defined($value) || ref($value);
    $value =~ s/[\x00-\x1f\x7f]+/ /g;
    return substr($value, 0, 256);
}

sub _translated {
    my ($token, $translate) = @_;
    return unless defined($token) && ref($translate) eq 'CODE';
    my $value = eval { $translate->($token) };
    return if $@ || !defined($value) || ref($value) || $value eq '' || $value eq $token;
    return _text($value);
}

sub channel_label {
    my ($metadata, $channel, $translate) = @_;
    $metadata = {} unless ref($metadata) eq 'HASH';
    my $labels = ref($metadata->{channel_labels}) eq 'HASH' ? $metadata->{channel_labels} : {};
    return _translated($labels->{$channel}, $translate) || _text($channel);
}

sub explanation {
    my ($metadata, $explanation, $translate) = @_;
    return '' unless ref($explanation) eq 'HASH';
    my $key = _text($explanation->{message_key});
    return '' unless length $key;
    $metadata = {} unless ref($metadata) eq 'HASH';
    my $messages = ref($metadata->{explanations}) eq 'HASH' ? $metadata->{explanations} : {};
    my $parameters = ref($explanation->{parameters}) eq 'HASH' ? $explanation->{parameters} : {};
    my %safe;
    for my $name (sort keys %$parameters) {
        next if $name =~ /password|secret|credential|api.?key|access.?token/i;
        next unless $name =~ /\A[A-Za-z0-9_.-]{1,128}\z/;
        my $value = $parameters->{$name};
        if (JSON::PP::is_bool($value)) { $safe{$name} = $value ? 'true' : 'false'; }
        elsif (defined($value) && !ref($value)) { $safe{$name} = _text($value); }
        last if keys(%safe) >= 16;
    }
    my $rendered = _translated($messages->{$key}, $translate);
    if (defined $rendered) {
        my @required = ($rendered =~ /%\{([A-Za-z0-9_.-]+)\}/g);
        if (!grep { !exists $safe{$_} } @required) {
            $rendered =~ s/%\{([A-Za-z0-9_.-]+)\}/$safe{$1}/ge;
            return $rendered;
        }
    }
    return $key unless keys %safe;
    return $key . ' (' . join(', ', map { "$_=$safe{$_}" } sort keys %safe) . ')';
}

1;

