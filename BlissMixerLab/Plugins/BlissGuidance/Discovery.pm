package Plugins::BlissGuidance::Discovery;

use strict;
use warnings;
use JSON::PP ();
use Slim::Utils::PluginManager;

use constant DESCRIPTOR_PROTOCOL_VERSION => 1;
use constant NATIVE_SPI_VERSION => 2;
use constant NATIVE_PROTOCOL => 'bliss-guidance-jsonl-v2';
use constant MAX_LOG_EVENTS => 64;
use constant MAX_LOG_EVENT_BYTES => 16 * 1024;

sub discover {
    my @entries;
    for my $module (sort Slim::Utils::PluginManager->enabledPlugins()) {
        next unless $module && $module->can('guidance_provider_descriptor_v1');
        my ($descriptor, $error);
        eval { $descriptor = $module->guidance_provider_descriptor_v1(); };
        $error = $@;
        my $validation = $error ? "descriptor call failed: $error"
            : _validate_descriptor($descriptor);
        my $entry = {
            module => $module,
            provider_id => ref($descriptor) eq 'HASH' ? ($descriptor->{provider_id} || '') : '',
            descriptor => $descriptor,
            available => $validation ? 0 : 1,
            diagnostic => $validation || '',
            defaults => {},
            status => {},
        };
        _load_runtime($entry) unless $validation;
        push @entries, $entry;
    }

    my %by_provider_id;
    push @{$by_provider_id{$_->{provider_id}}}, $_
        for grep { $_->{provider_id} ne '' } @entries;
    for my $provider_id (keys %by_provider_id) {
        my $matches = $by_provider_id{$provider_id};
        next unless @$matches > 1;
        for my $entry (@$matches) {
            $entry->{available} = 0;
            $entry->{diagnostic} = "duplicate guidance provider ID '$provider_id'";
        }
    }

    # Native IDs address sessions, private launch settings and diagnostics.
    my %by_native_id;
    for my $entry (@entries) {
        next unless $entry->{available};
        my $native_id = $entry->{descriptor}{native_spi}{provider_id} || next;
        push @{$by_native_id{$native_id}}, $entry;
    }
    for my $native_id (keys %by_native_id) {
        my $matches = $by_native_id{$native_id};
        next unless @$matches > 1;
        for my $entry (@$matches) {
            $entry->{available} = 0;
            $entry->{diagnostic} = "duplicate native provider ID '$native_id'";
        }
    }

    @entries = sort {
        ($a->{provider_id} || '~') cmp ($b->{provider_id} || '~')
            || $a->{module} cmp $b->{module}
    } @entries;
    return { providers => \@entries };
}

sub native_spi_config {
    my ($provider, $resolved_policy, $trusted_context) = @_;
    die 'guidance provider is unavailable'
        unless ref($provider) eq 'HASH' && $provider->{available};
    my $module = $provider->{module} || '';
    die 'guidance provider has no native SPI factory'
        unless $module && $module->can('guidance_provider_native_spi_config_v1');
    my $config = $module->guidance_provider_native_spi_config_v1(
        $resolved_policy, $trusted_context,
    );
    my $error = _validate_native_config($provider->{descriptor}, $config);
    die "invalid native SPI configuration: $error" if $error;
    return $config;
}

sub recover_artifact_lease {
    my ($provider, $artifacts) = @_;
    return recover_lease($provider, [], $artifacts);
}

sub recover_lease {
    my ($provider, $resources, $artifacts) = @_;
    return unless ref($provider) eq 'HASH' && $provider->{available}
        && ref($resources) eq 'ARRAY' && ref($artifacts) eq 'ARRAY';
    my $module = $provider->{module} || '';
    return unless $module;
    my $json = JSON::PP->new->canonical;
    my $encoded = eval { $json->encode([$resources, $artifacts]) };
    return unless defined $encoded;
    my $copy = eval { $json->decode($encoded) };
    return unless ref($copy) eq 'ARRAY' && ref($copy->[0]) eq 'ARRAY' && ref($copy->[1]) eq 'ARRAY';
    my $lease = eval {
        $module->can('guidance_provider_recover_lease_v1')
            ? $module->guidance_provider_recover_lease_v1($copy->[0], $copy->[1])
            : !@{$copy->[0]} && $module->can('guidance_provider_recover_artifact_lease_v1')
                ? $module->guidance_provider_recover_artifact_lease_v1($copy->[1]) : undef
    };
    return unless ref($lease) eq 'HASH' && defined($lease->{durable}) && !ref($lease->{durable})
        && "$lease->{durable}" eq '1' && ref($lease->{guard}) && ref($lease->{release}) eq 'CODE'
        && ref($lease->{resources}) eq 'ARRAY'
        && ref($lease->{artifacts}) eq 'ARRAY';
    return unless eval { $json->encode([$lease->{resources}, $lease->{artifacts}]) eq $encoded };
    return $lease;
}

sub process_environment {
    my ($provider, $resolved_policy, $trusted_context) = @_;
    die 'guidance provider is unavailable'
        unless ref($provider) eq 'HASH' && $provider->{available};
    my $module = $provider->{module} || '';
    return {} unless $module && $module->can('guidance_provider_process_environment_v1');

    my ($environment, $call_error);
    eval {
        $environment = $module->guidance_provider_process_environment_v1(
            $resolved_policy, $trusted_context,
        );
    };
    $call_error = $@;
    die 'invalid provider process environment' if $call_error;
    my $error = _validate_process_environment($environment);
    die 'invalid provider process environment' if $error;
    return { %$environment };
}

sub acquire_artifacts {
    my ($provider, $resolved_policy, $trusted_context, $callback) = @_;
    die 'guidance provider is unavailable'
        unless ref($provider) eq 'HASH' && $provider->{available};
    die 'provider acquisition callback is required' unless ref($callback) eq 'CODE';
    my $module = $provider->{module} || '';
    return $callback->({ available => 1, artifacts => [], diagnostic => '' })
        unless $module && $module->can('guidance_provider_acquire_artifacts_v1');

    my $delivered = 0;
    my $deliver = sub {
        return if $delivered++;
        my $result = shift;
        return $callback->({
            available => 0,
            artifacts => [],
            diagnostic => 'provider artifact acquisition returned an invalid result',
        }) if _validate_acquisition_result($result);
        return $callback->({
            available => $result->{available} ? 1 : 0,
            artifacts => [ @{$result->{artifacts}} ],
            diagnostic => defined $result->{diagnostic} ? $result->{diagnostic} : '',
            (exists($result->{artifact_lease_v1}) ? (artifact_lease_v1=>$result->{artifact_lease_v1}) : ()),
        });
    };
    my $call_error;
    eval {
        $module->guidance_provider_acquire_artifacts_v1(
            $resolved_policy, $trusted_context, $deliver,
        );
        1;
    } or $call_error = $@;
    return $deliver->({
        available => 0,
        artifacts => [],
        diagnostic => 'provider artifact acquisition failed',
    }) if $call_error;
    return;
}

sub dispatch_log_events {
    my ($provider, $events, $context) = @_;
    return 1 unless ref($provider) eq 'HASH' && $provider->{available};
    my $module = $provider->{module} || '';
    return 1 unless $module && $module->can('guidance_provider_log_events_v1');
    my @valid;
    for my $event (@{ref($events) eq 'ARRAY' ? $events : []}) {
        next unless _valid_log_event($event);
        push @valid, { %$event };
        last if @valid >= MAX_LOG_EVENTS;
    }
    return 1 unless @valid;
    eval {
        $module->guidance_provider_log_events_v1(
            \@valid,
            ref($context) eq 'HASH' ? { %$context } : {},
        );
        1;
    };
    return 1;
}

sub _load_runtime {
    my $entry = shift;
    my $module = $entry->{module};
    for my $method (qw(guidance_provider_defaults_v1 guidance_provider_status_v1)) {
        unless ($module->can($method)) {
            $entry->{available} = 0;
            $entry->{diagnostic} = "provider does not implement $method";
            return;
        }
    }
    my ($defaults, $status, $error);
    eval {
        $defaults = $module->guidance_provider_defaults_v1();
        $status = $module->guidance_provider_status_v1();
    };
    $error = $@;
    if ($error || ref($defaults) ne 'HASH' || ref($status) ne 'HASH') {
        $entry->{available} = 0;
        $entry->{diagnostic} = $error ? "provider runtime call failed: $error"
            : 'provider defaults or status is not an object';
        return;
    }
    my $validation = _validate_defaults($entry->{descriptor}, $defaults);
    if ($validation) {
        $entry->{available} = 0;
        $entry->{diagnostic} = "invalid provider defaults: $validation";
        return;
    }
    $entry->{defaults} = $defaults;
    $entry->{status} = $status;
    unless ($status->{available}) {
        $entry->{available} = 0;
        $entry->{diagnostic} = $status->{reason} || 'provider backend is unavailable';
    }
}

sub _validate_descriptor {
    my $descriptor = shift;
    return 'descriptor is not an object' unless ref($descriptor) eq 'HASH';
    return 'protocol_version must be 1'
        unless ($descriptor->{protocol_version} || 0) == DESCRIPTOR_PROTOCOL_VERSION;
    return 'provider_id is invalid'
        unless ($descriptor->{provider_id} || '') =~ /^[a-z][a-z0-9-]{1,63}$/;
    return 'display_name is required'
        unless defined $descriptor->{display_name} && length $descriptor->{display_name};
    return 'settings_uri is invalid'
        if exists $descriptor->{settings_uri} && $descriptor->{settings_uri}
            !~ m{^plugins/[A-Za-z0-9]+/settings/[A-Za-z0-9_-]+\.html$};
    return 'capabilities must be a non-empty array'
        unless ref($descriptor->{capabilities}) eq 'ARRAY' && @{$descriptor->{capabilities}};
    return 'scopes must be a non-empty array'
        unless ref($descriptor->{scopes}) eq 'ARRAY' && @{$descriptor->{scopes}};
    return 'settings_schema_version must be a positive integer'
        unless ($descriptor->{settings_schema_version} || 0) =~ /^\d+$/
            && $descriptor->{settings_schema_version} > 0;
    my $controls = $descriptor->{controls};
    return 'controls must be an array' unless ref($controls) eq 'ARRAY';
    my %keys;
    for my $control (@$controls) {
        return 'control is not an object' unless ref($control) eq 'HASH';
        return 'control key is invalid'
            unless ($control->{key} || '') =~ /^[a-z][a-z0-9_]{1,63}$/ && !$keys{$control->{key}}++;
        return 'control type is invalid'
            unless ($control->{type} || '') =~ /^(?:integer|boolean|enum)$/;
        return 'control host_overridable must be boolean'
            unless defined $control->{host_overridable} && $control->{host_overridable} =~ /^(?:0|1)$/;
        return 'control render_as is invalid'
            if exists $control->{render_as}
                && ($control->{type} ne 'integer' || $control->{render_as} !~ /^(?:slider|number)$/);
        if (exists $control->{option_labels}) {
            return 'control option_labels is invalid'
                unless $control->{type} eq 'enum'
                    && ref($control->{option_labels}) eq 'HASH';
            my %allowed = map { $_ => 1 } @{ref($control->{values}) eq 'ARRAY'
                ? $control->{values} : []};
            for my $value (keys %{$control->{option_labels}}) {
                return 'control option_labels contains an unknown option'
                    unless $allowed{$value};
                return 'control option_labels value is invalid'
                    unless defined $control->{option_labels}->{$value}
                        && length $control->{option_labels}->{$value};
            }
        }
        if (exists $control->{unavailable_value_fallbacks}) {
            return 'control fallback mapping is invalid'
                unless $control->{type} eq 'enum'
                    && ref($control->{unavailable_value_fallbacks}) eq 'HASH'
                    && ref($control->{values}) eq 'ARRAY';
            my %allowed = map { $_ => 1 } @{$control->{values}};
            for my $source (keys %{$control->{unavailable_value_fallbacks}}) {
                my $target = $control->{unavailable_value_fallbacks}->{$source};
                return 'control fallback mapping is invalid'
                    unless length($source) && !$allowed{$source}
                        && defined($target) && !ref($target) && $allowed{$target};
            }
        }
        if (exists $control->{unavailable_value_fallback_tokens}) {
            return 'control fallback tokens are invalid'
                unless ref($control->{unavailable_value_fallback_tokens}) eq 'HASH';
            for my $source (keys %{$control->{unavailable_value_fallback_tokens}}) {
                my $token = $control->{unavailable_value_fallback_tokens}->{$source};
                return 'control fallback tokens are invalid'
                    unless ref($control->{unavailable_value_fallbacks}) eq 'HASH'
                        && exists $control->{unavailable_value_fallbacks}->{$source}
                        && defined($token) && !ref($token) && $token =~ /^[A-Z0-9_]+$/;
            }
        }
        if ($control->{type} eq 'integer') {
            return 'integer control bounds/default are invalid'
                unless defined $control->{minimum} && defined $control->{maximum}
                    && defined $control->{factory_default}
                    && $control->{minimum} =~ /^-?\d+$/
                    && $control->{maximum} =~ /^-?\d+$/
                    && $control->{factory_default} =~ /^-?\d+$/
                    && $control->{minimum} <= $control->{factory_default}
                    && $control->{factory_default} <= $control->{maximum};
        }
        return 'control guidance_channel is invalid'
            if exists $control->{guidance_channel}
                && $control->{guidance_channel} !~ /^[a-z][a-z0-9_]{1,63}$/;
        my %scoring_fields = (
            guidance_signal_interpretation => qr/\A(?:signed_score|positive_score|positive_presence)\z/,
            guidance_confidence_handling => qr/\A(?:multiply|ignore)\z/,
            guidance_combination => qr/\A(?:bounded_sum|independent|bounded_family)\z/,
        );
        for my $field (keys %scoring_fields) {
            next unless exists $control->{$field};
            return 'control scoring metadata is invalid'
                unless $control->{type} eq 'integer' && exists($control->{guidance_channel})
                    && defined($control->{$field}) && !ref($control->{$field})
                    && $control->{$field} =~ $scoring_fields{$field};
        }
    }
    my $native = $descriptor->{native_spi};
    return 'native_spi is not an object' unless ref($native) eq 'HASH';
    if (exists $native->{realtime_score_deadline_ms}) {
        my $budget = $native->{realtime_score_deadline_ms};
        return 'native real-time score deadline is invalid' unless defined($budget) && !ref($budget)
            && $budget =~ /\A[0-9]+\z/ && $budget =~ /[1-9]/;
    }
    if (exists $native->{host_budget_ms}) {
        my $budget = $native->{host_budget_ms};
        return 'native host budget is invalid' unless defined($budget) && !ref($budget)
            && $budget =~ /\A[0-9]+\z/ && $budget =~ /[1-9]/;
    }
    return 'native provider ID is invalid'
        unless ($native->{provider_id} || '') =~ /^[a-z][a-z0-9-]{1,63}$/;
    return 'native SPI version is unsupported'
        unless ($native->{spi_version} || 0) == NATIVE_SPI_VERSION || ($native->{spi_version} || 0) == 3;
    return 'native protocol is unsupported'
        unless ($native->{protocol} || '') eq (($native->{spi_version} || 0) == 3
            ? 'bliss-guidance-jsonl-v3' : NATIVE_PROTOCOL);
    return 'native channel mapping is missing'
        unless ref($native->{channels}) eq 'HASH' && keys %{$native->{channels}};
    my %native_channels = map { $native->{channels}->{$_} => 1 } keys %{$native->{channels}};
    if (exists $descriptor->{presentation}) {
        my $presentation = $descriptor->{presentation};
        return 'presentation must be an object' unless ref($presentation) eq 'HASH';
        if (exists $presentation->{listening_history_logging}) {
            my $history = $presentation->{listening_history_logging};
            return 'history presentation is invalid' unless ref($history) eq 'HASH'
                && ref($history->{channels}) eq 'HASH' && keys %{$history->{channels}}
                && ref($history->{controls}) eq 'HASH' && ref($history->{families}) eq 'HASH';
            my %roles = map { $_=>1 } qw(playcount last_played library_age album_playcount
                artist_playcount album_last_played artist_last_played);
            my %control_roles = map { $_=>1 } qw(playcount_influence last_played_influence library_age_influence
                album_playcount_influence artist_playcount_influence album_last_played_influence
                artist_last_played_influence last_played_horizon_days library_age_horizon_days);
            my (%seen_channels, %seen_controls);
            for my $role (keys %{$history->{channels}}) {
                my $channel = $history->{channels}{$role};
                return 'history presentation channel is invalid' unless $roles{$role}
                    && defined($channel) && !ref($channel) && $native_channels{$channel} && !$seen_channels{$channel}++;
            }
            for my $role (keys %{$history->{controls}}) {
                my $key = $history->{controls}{$role};
                return 'history presentation control is invalid' unless $control_roles{$role}
                    && defined($key) && !ref($key) && $keys{$key} && !$seen_controls{$key}++;
            }
            for my $family (keys %{$history->{families}}) {
                my $role = $history->{families}{$family};
                return 'history presentation family is invalid' unless $family =~ /\A[a-z0-9_]{1,64}\z/
                    && defined($role) && !ref($role) && $role =~ /\Alistening_(?:playcount|last_played)\z/;
            }
        }
        if (exists $presentation->{similarity_logging}) {
            my $logging = $presentation->{similarity_logging};
            return 'similarity presentation must be an object' unless ref($logging) eq 'HASH';
            for my $field (qw(source_label compact_label)) {
                my $label = $logging->{$field};
                return 'similarity presentation label is invalid'
                    unless defined($label) && !ref($label) && length($label) && length($label) <= 80
                        && $label !~ /[\x00-\x1f\x7f]/;
            }
            return 'similarity presentation channel roles must be an object'
                unless ref($logging->{channel_roles}) eq 'HASH';
            for my $channel (keys %{$logging->{channel_roles}}) {
                return 'similarity presentation channel is not declared' unless $native_channels{$channel};
                my $role = $logging->{channel_roles}{$channel};
                return 'similarity presentation channel role is invalid'
                    unless defined($role) && !ref($role) && $role =~ /\A[a-z][a-z0-9_]{0,63}\z/;
            }
        }
        for my $kind (qw(channel_labels explanations)) {
            next unless exists $presentation->{$kind};
            return "presentation $kind must be an object" unless ref($presentation->{$kind}) eq 'HASH';
            for my $key (keys %{$presentation->{$kind}}) {
                my $token = $presentation->{$kind}->{$key};
                return "presentation $kind key is invalid"
                    unless length($key) <= 128 && $key =~ /\S/;
                return 'presentation channel is not declared by native_spi'
                    if $kind eq 'channel_labels' && !$native_channels{$key};
                return "presentation $kind token is invalid"
                    unless defined($token) && !ref($token) && $token =~ /^[A-Z0-9_]+$/ && length($token) <= 128;
            }
        }
    }
    for my $control (@$controls) {
        next unless exists $control->{guidance_channel};
        return 'control guidance_channel is not declared by native_spi'
            unless $native_channels{$control->{guidance_channel}};
    }
    for my $kind (qw(artifact_kinds resource_kinds)) {
        return "$kind must be an array" unless ref($native->{$kind}) eq 'ARRAY';
    }
    return '';
}

sub _validate_defaults {
    my ($descriptor, $defaults) = @_;
    for my $control (@{$descriptor->{controls} || []}) {
        my $key = $control->{key};
        my $value = exists $defaults->{$key} ? $defaults->{$key} : $control->{factory_default};
        return "missing default '$key'" unless defined $value;
        if ($control->{type} eq 'integer') {
            return "default '$key' is invalid" unless $value =~ /^-?\d+$/
                && $value >= $control->{minimum} && $value <= $control->{maximum};
        }
    }
    return '';
}

sub _validate_native_config {
    my ($descriptor, $config) = @_;
    return 'configuration is not an object' unless ref($config) eq 'HASH';
    return 'configuration ID does not match descriptor'
        unless ($config->{id} || '') eq $descriptor->{native_spi}->{provider_id};
    return 'configuration program is missing' unless $config->{program};
    return 'configuration options is not an object' unless ref($config->{options}) eq 'HASH';
    return 'configuration artifacts is not an array' unless ref($config->{artifacts}) eq 'ARRAY';
    return 'configuration resources is not an array' unless ref($config->{resources}) eq 'ARRAY';
    for my $resource (@{$config->{resources}}) {
        return 'legacy resource cannot carry v3 consistency'
            if ref($resource) eq 'HASH' && exists $resource->{consistency};
    }
    if (exists $config->{resources_v3}) {
        return 'v3 resources require v3 and cannot mix with legacy resources'
            unless ($descriptor->{native_spi}->{spi_version} || 0) == 3 && !@{$config->{resources}};
        return 'configuration resources_v3 is not an array' unless ref($config->{resources_v3}) eq 'ARRAY';
        for my $resource (@{$config->{resources_v3}}) {
            return 'invalid v3 resource' unless ref($resource) eq 'HASH'
                && defined($resource->{kind}) && !ref($resource->{kind}) && length($resource->{kind})
                && defined($resource->{path}) && !ref($resource->{path}) && length($resource->{path})
                && ($resource->{access} || '') eq 'read_only'
                && ref($resource->{consistency}) eq 'HASH';
            my $consistency = $resource->{consistency};
            my $kind = $consistency->{kind} || '';
            return 'invalid v3 resource consistency' unless $kind =~ /^(?:snapshot|generation_guard|live)$/;
            return 'v3 resource generation is required'
                if $kind ne 'live' && (!defined($consistency->{generation}) || ref($consistency->{generation}) || $consistency->{generation} !~ /\S/);
            return 'invalid v3 resource consistency fields'
                if grep { $_ ne 'kind' && !($kind ne 'live' && $_ eq 'generation') } keys %$consistency;
        }
    }
    if (($descriptor->{native_spi}->{spi_version} || 0) == 3) {
        return 'configuration SPI version does not match descriptor' unless ($config->{spi_version} || 0) == 3;
        return 'provider must not supply host channel selections' if exists $config->{selected_channels};
    }
    return '';
}

sub _validate_process_environment {
    my $environment = shift;
    return 'environment is not an object' unless ref($environment) eq 'HASH';
    for my $name (keys %$environment) {
        return 'environment variable name is invalid'
            unless defined $name && $name =~ /^[A-Za-z_][A-Za-z0-9_]*$/;
        return 'environment variable value is invalid'
            unless defined $environment->{$name} && !ref($environment->{$name});
    }
    return '';
}

sub _validate_acquisition_result {
    my $result = shift;
    return 'result is not an object' unless ref($result) eq 'HASH';
    return 'available is invalid'
        unless defined $result->{available} && $result->{available} =~ /^(?:0|1)$/;
    return 'artifacts is not an array' unless ref($result->{artifacts}) eq 'ARRAY';
    if (exists $result->{artifact_lease_v1}) {
        my $lease = $result->{artifact_lease_v1};
        return 'artifact lease is invalid' unless $result->{available} && @{$result->{artifacts}}
            && ref($lease) eq 'HASH' && defined($lease->{durable}) && !ref($lease->{durable})
            && "$lease->{durable}" eq '1' && ref($lease->{guard}) && ref($lease->{release}) eq 'CODE';
    }
    return 'diagnostic is invalid'
        if exists $result->{diagnostic} && (!defined $result->{diagnostic} || ref($result->{diagnostic}));
    for my $artifact (@{$result->{artifacts}}) {
        return 'artifact is not an object' unless ref($artifact) eq 'HASH';
        return 'artifact kind is invalid'
            unless ($artifact->{kind} || '') =~ /^[a-z][a-z0-9-]{1,63}$/;
        return 'artifact path is invalid'
            unless defined $artifact->{path} && length $artifact->{path} && !ref($artifact->{path});
    }
    return '';
}

sub _valid_log_event {
    my $event = shift;
    return 0 unless ref($event) eq 'HASH';
    return 0 unless ($event->{event_version} || '') eq 'guidance_log_event_v1';
    return 0 unless ($event->{level} || '') =~ /^(?:error|warning|info|debug)$/;
    return 0 unless defined $event->{phase} && length $event->{phase} && !ref($event->{phase});
    return 0 unless defined $event->{event} && length $event->{event} && !ref($event->{event});
    return 0 unless defined $event->{provider_id} && length $event->{provider_id}
        && !ref($event->{provider_id});
    my $encoded = eval {
        require JSON::PP;
        JSON::PP::encode_json($event);
    };
    return 0 unless defined $encoded && length($encoded) <= MAX_LOG_EVENT_BYTES;
    return 1;
}

1;
