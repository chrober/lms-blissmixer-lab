package Plugins::BlissGuidance::ResourceLease;
use strict;
use warnings;
use JSON::PP ();

sub new { return bless {pending=>{}}, shift }

# The provider owns durable storage and must not remove it on process exit.
# This registry only invokes its release callback after explicit reader proof.
sub hold {
    my ($self, $id, $lease, $resources, $artifacts) = @_;
    return 0 unless defined($id) && !ref($id) && $id =~ /\A[A-Za-z0-9._-]{1,128}\z/
        && ref($lease) eq 'HASH' && defined($lease->{durable}) && !ref($lease->{durable})
        && "$lease->{durable}" eq '1' && ref($lease->{guard})
        && ref($lease->{release}) eq 'CODE' && !exists($self->{pending}{$id});
    return 0 unless ref($resources) eq 'ARRAY' && ref($artifacts) eq 'ARRAY'
        && ref($lease->{resources}) eq 'ARRAY' && ref($lease->{artifacts}) eq 'ARRAY';
    my $json = JSON::PP->new->canonical;
    my $matches = eval {
        $json->encode($resources) eq $json->encode($lease->{resources})
            && $json->encode($artifacts) eq $json->encode($lease->{artifacts});
    };
    return 0 unless $matches;
    $self->{pending}{$id} = {lease=>$lease,
        resources_json=>$json->encode($resources), artifacts_json=>$json->encode($artifacts)};
    return 1;
}

sub settle {
    my ($self, $id, $lifecycle) = @_;
    return 0 unless defined($id) && exists($self->{pending}{$id})
        && defined($lifecycle) && !ref($lifecycle)
        && ($lifecycle eq 'reaped' || $lifecycle eq 'not_started');
    my $lease = $self->{pending}{$id}{lease};
    return 0 if $self->{settling}{$id};
    $self->{settling}{$id} = 1;
    my $ok = eval { $lease->{release}->(); 1 };
    delete $self->{settling}{$id};
    return 0 unless $ok;
    delete $self->{pending}{$id};
    return 1;
}

sub matches {
    my ($self, $id, $resources, $artifacts) = @_;
    return 0 unless defined($id) && exists($self->{pending}{$id})
        && ref($resources) eq 'ARRAY' && ref($artifacts) eq 'ARRAY';
    my $entry = $self->{pending}{$id};
    my $json = JSON::PP->new->canonical;
    return eval { $json->encode($resources) eq $entry->{resources_json}
        && $json->encode($artifacts) eq $entry->{artifacts_json} } ? 1 : 0;
}

1;

