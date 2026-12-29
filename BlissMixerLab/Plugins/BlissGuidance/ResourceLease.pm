package Plugins::BlissGuidance::ResourceLease;
use strict;
use warnings;
use JSON::PP ();

sub new { return bless {pending=>{}}, shift }

# The caller must establish that it has not attempted to launch any reader.
# Failed release callbacks remain pinned so cleanup can be retried safely.
sub settle_all_unstarted {
    my $self = shift;
    my $ok = 1;
    for my $id (sort keys %{$self->{pending}}) {
        $ok = 0 unless $self->settle($id, 'not_started');
    }
    return $ok && !keys %{$self->{pending}} ? 1 : 0;
}

sub _valid_optimizer_binding {
    my $binding = shift;
    return ref($binding) eq 'HASH'
        && defined($binding->{job_id}) && !ref($binding->{job_id}) && length($binding->{job_id})
        && defined($binding->{provider_id}) && !ref($binding->{provider_id}) && length($binding->{provider_id})
        && defined($binding->{request_sha256}) && !ref($binding->{request_sha256})
        && $binding->{request_sha256} =~ /\A[0-9a-f]{64}\z/;
}

# The provider owns durable storage and must not remove it on process exit.
# This registry only invokes its release callback after explicit reader proof.
sub hold {
    my ($self, $id, $lease, $resources, $artifacts, $binding) = @_;
    return 0 unless defined($id) && !ref($id) && $id =~ /\A[A-Za-z0-9._-]{1,128}\z/
        && ref($lease) eq 'HASH' && defined($lease->{durable}) && !ref($lease->{durable})
        && "$lease->{durable}" eq '1' && ref($lease->{guard})
        && ref($lease->{release}) eq 'CODE' && !exists($self->{pending}{$id});
    return 0 unless ref($resources) eq 'ARRAY' && ref($artifacts) eq 'ARRAY'
        && ref($lease->{resources}) eq 'ARRAY' && ref($lease->{artifacts}) eq 'ARRAY';
    my $json = JSON::PP->new->canonical;
    return 0 if defined($binding) && !_valid_optimizer_binding($binding);
    my $matches = eval {
        $json->encode($resources) eq $json->encode($lease->{resources})
            && $json->encode($artifacts) eq $json->encode($lease->{artifacts});
    };
    return 0 unless $matches;
    my $binding_json = defined($binding) ? eval { $json->encode($binding) } : undef;
    return 0 if defined($binding) && !defined($binding_json);
    $self->{pending}{$id} = {lease=>$lease,
        resources_json=>$json->encode($resources), artifacts_json=>$json->encode($artifacts),
        binding_json=>$binding_json};
    return 1;
}

# Bind once after the exact request bytes exist, and before the process starts.
sub bind_optimizer {
    my ($self, $id, $binding) = @_;
    return 0 unless defined($id) && exists($self->{pending}{$id})
        && !defined($self->{pending}{$id}{binding_json}) && _valid_optimizer_binding($binding);
    my $encoded = eval { JSON::PP->new->canonical->encode($binding) };
    return 0 unless defined $encoded;
    $self->{pending}{$id}{binding_json} = $encoded;
    return 1;
}

# Only a complete, trusted optimizer result bound at acquisition can prove a
# reader has exited or was never started. A timeout or partial result is not proof.
sub settle_from_optimizer {
    my ($self, $id, $binding, $artifact) = @_;
    return 0 unless defined($id) && exists($self->{pending}{$id})
        && ref($binding) eq 'HASH' && ref($artifact) eq 'HASH';
    my $expected = $self->{pending}{$id}{binding_json};
    return 0 unless defined $expected;
    my $json = JSON::PP->new->canonical;
    return 0 unless eval { $json->encode($binding) eq $expected };
    return 0 unless defined($artifact->{schema_version}) && !ref($artifact->{schema_version})
        && "$artifact->{schema_version}" eq '1'
        && defined($artifact->{artifact_kind}) && !ref($artifact->{artifact_kind})
        && $artifact->{artifact_kind} =~ /\A(?:adaptive-route-v1|contextual-bridge-analysis-v1)\z/
        && defined($artifact->{job_id}) && !ref($artifact->{job_id})
        && $artifact->{job_id} eq $binding->{job_id}
        && defined($artifact->{request_sha256}) && !ref($artifact->{request_sha256})
        && $artifact->{request_sha256} eq $binding->{request_sha256}
        && ref($artifact->{guidance_reader_lifecycle}) eq 'ARRAY';
    my @matching = grep { ref($_) eq 'HASH' && defined($_->{provider_id})
        && !ref($_->{provider_id}) && $_->{provider_id} eq $binding->{provider_id} }
        @{$artifact->{guidance_reader_lifecycle}};
    return 0 unless @matching == 1 && defined($matching[0]{state})
        && !ref($matching[0]{state}) && $matching[0]{state} =~ /\A(?:reaped|not_started)\z/;
    return $self->settle($id, $matching[0]{state});
}

# Reconstruct only from a provider-owned trusted lease and a previously saved
# request binding. The ordinary verifier remains the sole authority to release.
sub recover_optimizer {
    my ($self, $id, $lease, $resources, $artifacts, $binding, $result) = @_;
    return 0 unless defined($id) && _valid_optimizer_binding($binding);
    return 0 if $self->{recovered_done}{$id};
    if (exists $self->{pending}{$id}) {
        return 0 unless $self->matches($id, $resources, $artifacts);
    } else {
        return 0 unless $self->hold($id, $lease, $resources, $artifacts, $binding);
    }
    my $settled = $self->settle_from_optimizer($id, $binding, $result);
    $self->{recovered_done}{$id} = 1 if $settled;
    return $settled;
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
