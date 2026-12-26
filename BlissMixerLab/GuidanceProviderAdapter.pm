package Plugins::BlissMixerLab::GuidanceProviderAdapter;

use strict;
use warnings;

use Digest::SHA qw(sha256_hex);
use File::Temp ();
use File::Spec;
use JSON::PP qw(encode_json decode_json);
use Time::HiRes ();

my $job_serial = 0;

sub build_job_context {
    my ($seeds, $tracks, $policies, $options) = @_;
    $seeds = [] unless ref($seeds) eq 'ARRAY';
    $tracks = [] unless ref($tracks) eq 'ARRAY';
    my $strict = ref($options) eq 'HASH' && $options->{strict};
    my (@anchors, @anchor_tracks, @candidates, @candidate_tracks);
    for my $index (0 .. $#$seeds) {
        my $identity = _candidate_for_track($seeds->[$index]);
        die 'anchor lacks a trusted LMS identity' if $strict && (!$identity || !$identity->{lms_urlmd5});
        next unless $identity;
        my $id = 'seed-' . ($index + 1);
        push @anchors, { anchor_id => $id, %$identity };
        push @anchor_tracks, { anchor_id => $id, candidate_id => $identity->{candidate_id},
            lms_urlmd5 => $identity->{lms_urlmd5}, track => $seeds->[$index] };
    }
    my %seen;
    for my $track (@$tracks) {
        my $identity = _candidate_for_track($track);
        die 'candidate lacks a trusted LMS identity' if $strict && (!$identity || !$identity->{lms_urlmd5});
        next unless $identity;
        die 'duplicate candidate identity' if $strict && $seen{$identity->{candidate_id}}++;
        push @candidates, $identity;
        push @candidate_tracks, { candidate_id => $identity->{candidate_id},
            lms_urlmd5 => $identity->{lms_urlmd5}, track => $track };
    }
    return {
        job_id => join('-', 'lab', $$, int(Time::HiRes::time() * 1000000), ++$job_serial),
        anchors => \@anchors, candidates => \@candidates,
        anchor_tracks => \@anchor_tracks, candidate_tracks => \@candidate_tracks,
        selected_channels => ref($policies) eq 'ARRAY' ? $policies : [],
    };
}

sub provider_job_context {
    my ($job, $policies) = @_;
    return {
        job_id => $job->{job_id},
        anchors => decode_json(encode_json($job->{anchors})),
        candidates => decode_json(encode_json($job->{candidates})),
        anchor_tracks => [map { +{%$_} } @{$job->{anchor_tracks}}],
        candidate_tracks => [map { +{%$_} } @{$job->{candidate_tracks}}],
        selected_channels => decode_json(encode_json(ref($policies) eq 'ARRAY' ? $policies : $job->{selected_channels})),
    };
}

sub mix_context_is_current {
    my ($stamp, $library, $read_stamp, $read_library) = @_;
    return 0 unless defined($stamp) && ref($read_stamp) eq 'CODE' && ref($read_library) eq 'CODE';
    my ($now, $current_library);
    return 0 unless eval { $now=$read_stamp->(); $current_library=$read_library->(); 1 };
    return 0 unless defined($now) && "$now" eq "$stamp";
    return (defined($current_library) ? "$current_library" : '') eq (defined($library) ? "$library" : '');
}

sub trusted_context_from_mix_request {
    my ($payload) = @_;
    my $request = eval { decode_json($payload) };
    return {} unless ref($request) eq 'HASH';
    my $path = $request->{artist_identity_snapshot};
    return {} unless defined($path) && !ref($path) && length($path);
    return { track_identity_snapshot => $path };
}

sub write_candidate_identity_artifact {
    my ($tracks, $directory) = @_;
    die 'candidate identity artifact directory is required'
        unless defined $directory && length $directory;
    $tracks = [] unless ref($tracks) eq 'ARRAY';
    my @candidates;
    for my $track (@$tracks) {
        my $candidate_id = eval { $track->url };
        my $urlmd5 = eval { $track->urlmd5 };
        next unless defined $candidate_id && length $candidate_id;
        next unless defined $urlmd5 && $urlmd5 =~ /^[a-f0-9]+$/i;
        push @candidates, {
            candidate_id => "$candidate_id",
            lms_urlmd5 => "$urlmd5",
        };
    }
    my $payload = encode_json({
        schema_version => 1,
        schema_identity => 'eligible-candidate-identities-v1',
        candidates => \@candidates,
    });
    my $path = File::Spec->catfile($directory, 'eligible-candidate-identities.json');
    open my $fh, '>', $path or die "cannot write candidate identity artifact: $!";
    print {$fh} $payload or die "cannot write candidate identity artifact: $!";
    close $fh or die "cannot close candidate identity artifact: $!";
    return {
        kind => 'eligible-candidate-identities-v1',
        path => $path,
        sha256 => sha256_hex($payload),
    };
}

sub profile_from_provider {
    my ($tracks, $provider, $resolved_policy, $as_of, $operations) = @_;
    $operations = {} unless ref($operations) eq 'HASH';
    my $result;
    profile_from_provider_async($tracks, $provider, $resolved_policy, $as_of, {
        %$operations,
        host_capabilities_async => sub {
            my $cb = shift;
            $cb->(ref($operations->{host_capabilities}) eq 'CODE' ? $operations->{host_capabilities}->() : {});
        },
        score_batch_async => sub {
            my ($config, $request, $cb) = @_;
            $cb->($operations->{score_batch}->($config, $request));
        },
    }, sub { $result = shift });
    return $result;
}

sub profile_from_provider_async {
    my ($tracks, $provider, $resolved_policy, $as_of, $operations, $callback) = @_;
    $tracks = [] unless ref($tracks) eq 'ARRAY';
    $resolved_policy = {} unless ref($resolved_policy) eq 'HASH';
    $operations = {} unless ref($operations) eq 'HASH';
    my $effective = ref($resolved_policy->{effective}) eq 'HASH' ? $resolved_policy->{effective} : {};
    my $done = 0;
    my $directory;
    my $finish = sub {
        return if $done++;
        if (defined $directory) {
            my $path = File::Spec->catfile($directory, 'eligible-candidate-identities.json');
            unlink $path if -f $path;
            rmdir $directory;
        }
        undef $directory;
        $callback->(profile_from_native_result($tracks, $effective, $_[0], $as_of));
    };
    my $native_config = $operations->{native_config};
    my $score_batch = $operations->{score_batch_async};
    unless ($resolved_policy->{valid} && $resolved_policy->{enabled} && ref($provider) eq 'HASH'
        && ref($native_config) eq 'CODE' && ref($score_batch) eq 'CODE') {
        $finish->(undef); return;
    }
    $directory = eval { File::Temp::tempdir(CLEANUP => 1) };
    unless ($directory) { $finish->(undef); return }
    my $artifact = eval { write_candidate_identity_artifact($tracks, $directory) };
    unless ($artifact) { $finish->(undef); return }
    my $capabilities_received = 0;
    my $on_capabilities = sub {
        return if $done || $capabilities_received++;
        my $capabilities = ref($_[0]) eq 'HASH' ? $_[0] : {};
        my $trusted_context = ref($operations->{trusted_context}) eq 'HASH' ? $operations->{trusted_context} : {};
        my $lease;
        my $context = {
            %$trusted_context, candidate_identity_artifact => $artifact,
            as_of_unix_seconds => int($as_of),
            bounded_signal_families_v1 => $capabilities->{bounded_signal_families_v1} ? 1 : 0,
            realtime_budget_ms => 500,
            register_freshness_lease_v1 => sub {
                my ($candidate) = @_;
                die 'invalid guidance freshness lease' if $lease || ref($candidate) ne 'HASH'
                    || !ref($candidate->{guard}) || ref($candidate->{is_current}) ne 'CODE';
                $lease = $candidate; return 1;
            },
        };
        my $config = eval { $native_config->($provider, $effective, $context) };
        unless ($config && (!$lease || eval { $lease->{is_current}->() })) { $finish->(undef); return }
        my @candidates = map {
            my $id = eval { $_->url }; my $hash = eval { $_->urlmd5 };
            defined($id) && length($id) && defined($hash) && $hash =~ /^[a-f0-9]+$/i
                ? ({candidate_id=>"$id", lms_urlmd5=>"$hash"}) : ()
        } @$tracks;
        my $request = {job_id=>'blissmixerlab', request_id=>'dstm-candidate-pool', deadline_ms=>500,
            context=>{scope=>'global',left_anchor_id=>undef,right_anchor_id=>undef,context_track_ids=>[]}, candidates=>\@candidates};
        my $score_received = 0;
        my $on_score = sub {
            return if $done || $score_received++;
            my $result = shift;
            unless (!$lease || eval { $lease->{is_current}->() }) { $finish->(undef); return }
            if ($lease && (ref($result) ne 'HASH' || !$result->{valid})) {
                my $fallback = eval { $native_config->($provider, $effective, {
                    %$trusted_context, candidate_identity_artifact=>$artifact, as_of_unix_seconds=>int($as_of),
                    bounded_signal_families_v1=>$capabilities->{bounded_signal_families_v1} ? 1 : 0,
                    realtime_budget_ms=>500, disable_exact_credit_index_v1=>1,
                }) };
                unless ($fallback) { $finish->(undef); return }
                eval { $score_batch->($fallback, $request, sub { $finish->($_[0]) }); 1 } or $finish->(undef);
                return;
            }
            $finish->($result);
        };
        eval { $score_batch->($config, $request, $on_score); 1 } or $finish->(undef);
    };
    if (ref($operations->{host_capabilities_async}) eq 'CODE') {
        eval { $operations->{host_capabilities_async}->($on_capabilities); 1 } or $finish->(undef);
    } else { $on_capabilities->({}) }
    return;
}


sub lastfm_evidence_from_provider {
    my ($seeds, $tracks, $provider, $resolved, $operations) = @_;
    my $result;
    lastfm_evidence_from_provider_async($seeds, $tracks, $provider, $resolved, {
        %$operations, score_batch_async => sub {
            my ($config, $request, $cb) = @_;
            $cb->($operations->{score_batch}->($config, $request));
        },
    }, sub { $result = shift });
    return $result;
}

sub lastfm_evidence_from_provider_async {
    my ($seeds, $tracks, $provider, $resolved_policy, $operations, $callback) = @_;
    my $neutral = {valid=>0, artist_candidates=>{}, track_candidates=>{}, diagnostics=>{}};
    return score_from_provider_async($seeds, $tracks, $provider, $resolved_policy, $operations,
        sub { $callback->(_lastfm_evidence_from_result($_[0], $neutral)) });
}

sub score_from_provider_async {
    my ($seeds, $tracks, $provider, $resolved_policy, $operations, $callback) = @_;
    $seeds = [] unless ref($seeds) eq 'ARRAY';
    $tracks = [] unless ref($tracks) eq 'ARRAY';
    $resolved_policy = {} unless ref($resolved_policy) eq 'HASH';
    $operations = {} unless ref($operations) eq 'HASH';
    my $neutral = {
        valid => 0,
        artist_candidates => {},
        track_candidates => {},
        diagnostics => {},
    };
    unless ($resolved_policy->{valid} && $resolved_policy->{enabled} && ref($provider) eq 'HASH') {
        $callback->($neutral); return;
    }
    my $native_config = $operations->{native_config};
    my $score_batch = $operations->{score_batch_async};
    unless (ref($native_config) eq 'CODE' && ref($score_batch) eq 'CODE') { $callback->($neutral); return }

    my $done = 0;
    my $finish = sub { return if $done++; $callback->(ref($_[0]) eq 'HASH' ? $_[0] : $neutral) };
    eval {
        my $effective = ref($resolved_policy->{effective}) eq 'HASH'
            ? $resolved_policy->{effective} : {};
        my $job = ref($operations->{job_context}) eq 'HASH' ? $operations->{job_context}
            : build_job_context($seeds, $tracks, []);
        my $trusted_context = ref($operations->{trusted_context}) eq 'HASH'
            ? $operations->{trusted_context} : {};
        my $factory_context = ref($operations->{job_context}) eq 'HASH'
            ? {%$trusted_context, %{provider_job_context($job, $operations->{selected_channels})}}
            : $trusted_context;
        my $config = $native_config->($provider, $effective, $factory_context);
        my $wire = provider_job_context($job, $operations->{selected_channels});
        $score_batch->($config, {
            job_id => ref($operations->{job_context}) eq 'HASH' ? $job->{job_id} : 'blissmixerlab',
            request_id => 'dstm-candidate-pool',
            (ref($operations->{job_context}) eq 'HASH' ? (selected_channels => $wire->{selected_channels}) : ()),
            ($operations->{observe} ? (observation_channels => $wire->{selected_channels}) : ()),
            context => {
                scope => 'global',
                left_anchor_id => undef,
                right_anchor_id => undef,
                context_track_ids => [map { $_->{anchor_id} } @{$wire->{anchors}}],
            },
            anchors => $wire->{anchors},
            candidates => $wire->{candidates},
        }, $finish);
        1;
    } or $finish->(undef);
    return;
}

sub _lastfm_evidence_from_result {
    my ($result, $neutral) = @_;
    return $neutral
        unless ref($result) eq 'HASH' && $result->{valid}
            && ref($result->{signals}) eq 'ARRAY';

    my (%artist_candidates, %track_candidates);
    for my $signal (@{$result->{signals}}) {
        next unless ref($signal) eq 'HASH';
        my $candidate_id = $signal->{candidate_id};
        my $channel = $signal->{channel};
        my $score = $signal->{score};
        next unless defined $candidate_id && length $candidate_id;
        next unless _is_numeric_score($score);
        $score = _bounded_positive_score($score);
        next unless $score > 0;
        if (($channel || '') eq 'lastfm_artist' || ($channel || '') eq 'listenbrainz_artist') {
            $artist_candidates{$candidate_id} = $score
                if !defined $artist_candidates{$candidate_id}
                    || $score > $artist_candidates{$candidate_id};
        }
        elsif (($channel || '') eq 'lastfm_track' || ($channel || '') eq 'listenbrainz_track') {
            $track_candidates{$candidate_id} = $score
                if !defined $track_candidates{$candidate_id}
                    || $score > $track_candidates{$candidate_id};
        }
    }
    return {
        valid => 1,
        artist_candidates => \%artist_candidates,
        track_candidates => \%track_candidates,
        diagnostics => ref($result->{diagnostics}) eq 'HASH'
            ? $result->{diagnostics} : {},
    };
}

sub has_active_influence {
    my ($effective) = @_;
    return 0 unless ref($effective) eq 'HASH';
    return scalar grep {
        /_influence\z/ && defined($effective->{$_})
            && $effective->{$_} =~ /^-?\d+\z/ && $effective->{$_} != 0
    } keys %$effective;
}

# Optional standardized presentation for listening-history observations.
# Provider identifiers and channel/control names are deliberately not fixed.
sub profile_from_generic_history {
    my ($metadata, $tracks, $effective, $result, $as_of) = @_;
    return unless ref($metadata) eq 'HASH' && ref($metadata->{channels}) eq 'HASH'
        && ref($metadata->{controls}) eq 'HASH' && ref($result) eq 'HASH' && $result->{valid};
    my %channel_roles = map { $_=>1 } qw(playcount last_played library_age album_playcount
        artist_playcount album_last_played artist_last_played);
    my %control_roles = map { $_=>1 } qw(playcount_influence last_played_influence library_age_influence
        album_playcount_influence artist_playcount_influence album_last_played_influence
        artist_last_played_influence last_played_horizon_days library_age_horizon_days);
    my (%roles, %policy, %control_seen);
    for my $role (keys %{$metadata->{channels}}) {
        my $channel = $metadata->{channels}{$role};
        return unless $channel_roles{$role} && defined($channel) && !ref($channel)
            && $channel =~ /\A[a-z][a-z0-9_]{1,63}\z/ && !$roles{$channel};
        $roles{$channel} = $role;
    }
    return unless keys %roles;
    $effective = {} unless ref($effective) eq 'HASH';
    for my $role (keys %{$metadata->{controls}}) {
        my $key = $metadata->{controls}{$role};
        return unless $control_roles{$role} && defined($key) && !ref($key)
            && $key =~ /\A[a-z][a-z0-9_]{1,63}\z/ && !$control_seen{$key}++;
        $policy{$role} = $effective->{$key} if exists $effective->{$key};
    }
    my $families = $metadata->{families} || {};
    return unless ref($families) eq 'HASH';
    for my $key (keys %$families) {
        return unless $key =~ /\A[a-z0-9_]{1,64}\z/ && defined($families->{$key})
            && !ref($families->{$key}) && $families->{$key} =~ /\Alistening_(?:playcount|last_played)\z/;
    }
    my $remap = sub {
        my $item = shift;
        return unless ref($item) eq 'HASH' && defined($item->{channel}) && !ref($item->{channel})
            && $roles{$item->{channel}};
        my %copy = (%$item, channel=>$roles{$item->{channel}});
        if (ref($copy{observation}) eq 'HASH') {
            $copy{observation} = {%{$copy{observation}}};
            my $family = $copy{observation}{guidance_family_v1};
            $copy{observation}{guidance_family_v1} = $families->{$family}
                if defined($family) && !ref($family) && exists $families->{$family};
        }
        return \%copy;
    };
    my %mapped = %$result;
    $mapped{signals} = [grep { defined } map { $remap->($_) }
        @{ref($result->{signals}) eq 'ARRAY' ? $result->{signals} : []}];
    if (ref($result->{selection_trace}) eq 'HASH' && ref($result->{selection_trace}{candidates}) eq 'ARRAY') {
        $mapped{selection_trace} = {%{$result->{selection_trace}}, candidates=>[map {
            ref($_) eq 'HASH' ? {%$_, guidance=>[grep { defined } map { $remap->($_) }
                @{ref($_->{guidance}) eq 'ARRAY' ? $_->{guidance} : []}]} : $_
        } @{$result->{selection_trace}{candidates}}]};
    }
    if (ref($result->{diagnostics}) eq 'HASH' && ref($result->{diagnostics}{details}) eq 'HASH'
            && ref($result->{diagnostics}{details}{source_by_channel}) eq 'HASH') {
        my $sources = $result->{diagnostics}{details}{source_by_channel};
        $mapped{diagnostics} = {%{$result->{diagnostics}}, details=>{%{$result->{diagnostics}{details}},
            source_by_channel=>{map { $roles{$_} => $sources->{$_} } grep { $roles{$_} } keys %$sources}}};
    }
    return profile_from_native_result($tracks, \%policy, \%mapped, $as_of);
}

sub profile_from_native_result {
    my ($tracks, $effective, $result, $as_of) = @_;
    $tracks = [] unless ref($tracks) eq 'ARRAY';
    $effective = {} unless ref($effective) eq 'HASH';
    my $neutral = sub { return profile_from_signals($tracks, $effective, [], $as_of); };
    return $neutral->()
        unless ref($result) eq 'HASH' && $result->{valid};

    # A native host supplies data only. It must never supply rendered LMS log
    # text; the existing Lab selection formatter remains authoritative.
    my $trace = $result->{selection_trace};
    return $neutral->()
        if defined $trace && (
            ref($trace) ne 'HASH'
            || ($trace->{trace_version} || '') ne 'selection_trace_v1'
            || ref($trace->{candidates}) ne 'ARRAY'
        );
    my $profile = profile_from_signals($tracks, $effective, $result->{signals}, $as_of);
    if (ref($trace) eq 'HASH') {
        for my $candidate (@{$trace->{candidates}}) {
            next unless ref($candidate) eq 'HASH' && ref($candidate->{guidance}) eq 'ARRAY';
            my $entry = $profile->{by_url}->{$candidate->{candidate_id}} || next;
            my %families;
            for my $item (@{$candidate->{guidance}}) {
                next unless ref($item) eq 'HASH' && ref($item->{observation}) eq 'HASH';
                my $family = $item->{observation}->{guidance_family_v1} || '';
                next unless $family eq 'listening_playcount' || $family eq 'listening_last_played';
                next unless _is_numeric_score($item->{contribution});
                $families{$family} += _bounded_score($item->{contribution});
                my $channel = $item->{channel} || '';
                if ($channel =~ /^(?:album|artist)_(?:playcount|last_played)$/) {
                    $entry->{aggregate_guidance}->{$channel} = {
                        contribution => 0 + $item->{contribution},
                        observation => $item->{observation},
                    };
                }
            }
            if (exists $families{listening_playcount}) {
                $entry->{playcount_weight} = exp(log(10) * _bounded_score($families{listening_playcount}));
            }
            if (exists $families{listening_last_played}) {
                $entry->{last_played_weight} = exp(log(10) * _bounded_score($families{listening_last_played}));
            }
            $entry->{combined_weight} = ($entry->{playcount_weight} || 1)
                * ($entry->{last_played_weight} || 1) * ($entry->{library_age_weight} || 1);
        }
        $profile->{active} = 1 if _distinct_count([map { $_->{combined_weight} } values %{$profile->{by_url}}]) > 1;
    }
    my $details = ref($result->{diagnostics}) eq 'HASH'
        && ref($result->{diagnostics}->{details}) eq 'HASH'
        ? $result->{diagnostics}->{details} : {};
    my $sources = ref($details->{source_by_channel}) eq 'HASH'
        ? $details->{source_by_channel} : {};
    my $provider_id = ref($trace) eq 'HASH' ? ($trace->{provider_id} || '') : '';
    if ($provider_id =~ /^[A-Za-z0-9._-]+$/
        && _valid_source($sources->{playcount})
        && _valid_source($sources->{last_played})
        && _valid_source($sources->{library_age})) {
        $profile->{guidance_source_provenance} = {
            provider_id => $provider_id,
            source_by_channel => {
                playcount => $sources->{playcount},
                last_played => $sources->{last_played},
                library_age => $sources->{library_age},
            },
        };
    }
    return $profile;
}

sub profile_from_signals {
    my ($tracks, $policy, $signals, $as_of) = @_;
    $tracks = [] unless ref($tracks) eq 'ARRAY';
    $policy = {} unless ref($policy) eq 'HASH';
    $signals = [] unless ref($signals) eq 'ARRAY';
    $as_of = time() unless defined $as_of && $as_of =~ /^\d+(?:\.\d+)?$/;

    my %by_id;
    for my $signal (@$signals) {
        next unless ref($signal) eq 'HASH';
        my $candidate_id = $signal->{candidate_id};
        my $channel = $signal->{channel};
        next unless defined $candidate_id && length $candidate_id;
        next unless defined $channel && $channel =~ /^(?:playcount|last_played|library_age|album_playcount|artist_playcount|album_last_played|artist_last_played)$/;
        next unless _is_numeric_score($signal->{score});
        $by_id{$candidate_id}{$channel} = {
            score => _bounded_score($signal->{score}),
            confidence => defined($signal->{confidence}) ? _bounded_confidence($signal->{confidence}) : 1,
            observation => ref($signal->{observation}) eq 'HASH'
                ? $signal->{observation} : {},
        };
    }

    my %channel_scores;
    my (%by_url, %known);
    for my $track (@$tracks) {
        my $url = eval { $track->url };
        next unless defined $url && length $url;
        my $source = $by_id{$url} || {};
        my $entry = {};
        for my $channel (qw(playcount last_played library_age)) {
            my $signal = $source->{$channel} || next;
            push @{$channel_scores{$channel}}, $signal->{score};
            $known{$channel}++;
            my $weight = _weight(
                $signal->{score}, _influence($policy, $channel)
            );
            if ($channel eq 'playcount') {
                $entry->{playcount_signal} = $signal->{score};
                $entry->{playcount_weight} = $weight;
                $entry->{playcount} = _integer($signal->{observation}->{playcount})
                    if exists $signal->{observation}->{playcount};
            } elsif ($channel eq 'last_played') {
                $entry->{last_played_signal} = $signal->{score};
                $entry->{last_played_weight} = $weight;
                $entry->{last_played} = _integer($signal->{observation}->{last_played})
                    if exists $signal->{observation}->{last_played};
            } else {
                $entry->{library_age_signal} = $signal->{score};
                $entry->{library_age_weight} = $weight;
                $entry->{added} = _integer($signal->{observation}->{added})
                    if exists $signal->{observation}->{added};
            }
        }
        $entry->{playcount_weight} ||= 1;
        $entry->{last_played_weight} ||= 1;
        $entry->{library_age_weight} ||= 1;
        for my $family (
            ['listening_playcount', 'playcount_weight', [qw(playcount album_playcount artist_playcount)]],
            ['listening_last_played', 'last_played_weight', [qw(last_played album_last_played artist_last_played)]],
        ) {
            my ($family_name, $weight_key, $channels) = @$family;
            my ($sum, $denominator, $seen) = (0, 0, 0);
            for my $channel (@$channels) {
                my $signal = $source->{$channel} || next;
                next unless ($signal->{observation}->{guidance_family_v1} || '') eq $family_name;
                next unless $signal->{confidence} > 0;
                my $influence = _influence($policy, $channel) / 100;
                $sum += $influence * $signal->{score} * $signal->{confidence};
                $denominator += abs($influence);
                $seen++;
            }
            if ($seen) {
                $denominator = 1 if $denominator < 1;
                $entry->{$weight_key} = exp(log(10) * $sum / $denominator);
            }
        }
        $entry->{combined_weight} = $entry->{playcount_weight}
            * $entry->{last_played_weight} * $entry->{library_age_weight};
        $by_url{$url} = $entry;
    }

    my $playcount_influence = _influence($policy, 'playcount');
    my $last_played_influence = _influence($policy, 'last_played');
    my $library_age_influence = _influence($policy, 'library_age');
    my $playcount_distinct = _distinct_count($channel_scores{playcount});
    my $last_played_distinct = _distinct_count($channel_scores{last_played});
    my $library_age_distinct = _distinct_count($channel_scores{library_age});
    my $active = ($playcount_influence && $playcount_distinct > 1)
        || ($last_played_influence && $last_played_distinct > 1)
        || ($library_age_influence && $library_age_distinct > 1)
        || _distinct_count([map { $_->{combined_weight} } values %by_url]) > 1;

    return {
        active => $active ? 1 : 0,
        by_url => \%by_url,
        playcount_influence => $playcount_influence,
        last_played_influence => $last_played_influence,
        library_age_influence => $library_age_influence,
        known_playcount => $known{playcount} || 0,
        known_last_played => $known{last_played} || 0,
        known_library_age => $known{library_age} || 0,
        distinct_playcount => $playcount_distinct,
        distinct_last_played => $last_played_distinct,
        distinct_library_age => $library_age_distinct,
        as_of => 0 + $as_of,
        last_played_horizon_days => _horizon($policy->{last_played_horizon_days}, 180, 1825),
        library_age_horizon_days => _horizon($policy->{library_age_horizon_days}, 365, 3650),
    };
}

sub for_track {
    my ($profile, $track) = @_;
    my $url = eval { $track->url };
    return {} unless defined $url && ref($profile) eq 'HASH';
    return $profile->{by_url}{$url} || {};
}

sub _influence {
    my ($policy, $channel) = @_;
    my $key = $channel eq 'playcount' ? 'playcount_influence'
        : $channel eq 'last_played' ? 'last_played_influence'
        : $channel eq 'library_age' ? 'library_age_influence'
        : $channel . '_influence';
    my $value = int($policy->{$key} || 0);
    $value = -100 if $value < -100;
    $value = 100 if $value > 100;
    return $value;
}

sub _bounded_confidence {
    my $value = shift;
    return 0 unless defined $value && $value =~ /^(?:\d+(?:\.\d*)?|\.\d+)$/;
    return $value > 1 ? 1 : 0 + $value;
}

sub _horizon {
    my ($value, $default, $maximum) = @_;
    $value = int($value || $default);
    $value = 30 if $value < 30;
    $value = $maximum if $value > $maximum;
    return $value;
}

sub _weight {
    my ($signal, $influence) = @_;
    return exp(log(10) * ($influence / 100) * $signal);
}

sub _bounded_score {
    my $value = 0 + $_[0];
    $value = -1 if $value < -1;
    $value = 1 if $value > 1;
    return $value;
}

sub _is_numeric_score {
    my ($value) = @_;
    return defined($value) && !ref($value)
        && $value =~ /^-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/;
}

sub _bounded_positive_score {
    my $value = 0 + $_[0];
    $value = 0 if $value < 0;
    $value = 1 if $value > 1;
    return $value;
}

sub _candidate_for_track {
    my $track = shift;
    return undef unless $track;
    my $candidate_id = eval { $track->url };
    return undef unless defined $candidate_id && length $candidate_id;
    my $urlmd5 = eval { $track->urlmd5 };
    my $recording_mbid = eval { $track->musicbrainz_id };
    my $artist_mbid = eval {
        $track->artist ? $track->artist->musicbrainz_id : undef
    };
    return {
        candidate_id => "$candidate_id",
        (defined $urlmd5 && length $urlmd5 ? (lms_urlmd5 => "$urlmd5") : ()),
        database_file => undef,
        title => eval { $track->title } || undef,
        artist => eval { $track->artistName } || undef,
        album => eval { $track->albumname } || undef,
        recording_mbid => defined $recording_mbid && length $recording_mbid
            ? "$recording_mbid" : undef,
        artist_mbids => defined $artist_mbid && length $artist_mbid
            ? ["$artist_mbid"] : [],
    };
}

sub _valid_source {
    my $value = shift;
    return defined $value && $value =~ /^(?:lyrion|alternative_play_count)$/;
}

sub _integer {
    return undef unless defined $_[0] && $_[0] =~ /^-?\d+$/;
    return 0 + $_[0];
}

sub _distinct_count {
    my $values = shift || [];
    my %distinct;
    $distinct{sprintf('%.12f', $_)} = 1 for @$values;
    return scalar keys %distinct;
}

1;
