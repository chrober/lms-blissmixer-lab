package Plugins::BlissMixerLab::GuidanceOneShot;
use strict;
use warnings;
use Fcntl qw(O_CREAT O_EXCL O_WRONLY);
use File::Spec;
use File::Temp ();
use File::Basename qw(basename);
use Digest::SHA qw(sha256_hex);
use IO::Handle ();
use JSON::PP ();
use Scalar::Util qw(blessed);

my $MAX_REQUEST = 2 * 1024 * 1024;
my $MAX_RESPONSE = 8 * 1024 * 1024;

sub _json_pp_compatible {
    my $value = shift;
    my $type = blessed($value) || '';
    return $value ? JSON::PP::true : JSON::PP::false
        if $type eq 'JSON::XS::Boolean' || $type eq 'Cpanel::JSON::XS::Boolean'
            || $type eq 'Types::Serialiser::Boolean';
    return [map { _json_pp_compatible($_) } @$value] if ref($value) eq 'ARRAY';
    return {map { $_ => _json_pp_compatible($value->{$_}) } keys %$value} if ref($value) eq 'HASH';
    return $value;
}

sub start {
    my ($class, %args) = @_;
    die 'Guidance work directory is unavailable' unless defined($args{work_dir}) && -d $args{work_dir};
    die 'Guidance mixer program is unavailable' unless defined($args{program}) && !ref($args{program}) && length($args{program});
    die 'Guidance request is invalid' unless ref($args{request}) eq 'HASH';
    my $environment = $args{environment} || {};
    die 'Guidance process environment is invalid' unless ref($environment) eq 'HASH';
    for my $key (keys %$environment) {
        die 'Guidance process environment is invalid' unless $key =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
            && defined($environment->{$key}) && !ref($environment->{$key}) && index($environment->{$key}, "\0") < 0;
    }
    my $bytes = JSON::PP->new->utf8->canonical->encode(_json_pp_compatible($args{request}));
    die 'Guidance request exceeds size limit' if length($bytes) > $MAX_REQUEST;
    my $directory = File::Temp::tempdir('bliss-guidance-XXXXXXXX', DIR=>$args{work_dir});
    die 'Guidance directory callback is invalid' if exists($args{on_directory_created})
        && ref($args{on_directory_created}) ne 'CODE';
    $args{on_directory_created}->($directory) if $args{on_directory_created};
    my $request = File::Spec->catfile($directory, 'request.json');
    my $stdout = File::Spec->catfile($directory, 'response.json');
    my $stderr = File::Spec->catfile($directory, 'error.log');
    sysopen(my $fh, $request, O_WRONLY | O_CREAT | O_EXCL, 0600) or die 'Cannot create private guidance request';
    binmode $fh, ':raw';
    print {$fh} $bytes or die 'Cannot write private guidance request';
    $fh->sync or die 'Cannot sync private guidance request' if $args{before_spawn};
    close $fh or die 'Cannot close private guidance request';
    if ($args{before_spawn}) {
        die 'Invalid guidance preparation callback' unless ref($args{before_spawn}) eq 'CODE';
        if ($^O ne 'MSWin32') {
            sysopen(my $dir_fh, $directory, 0) or die 'Cannot open private guidance directory';
            $dir_fh->sync or die 'Cannot sync private guidance directory';
            close $dir_fh or die 'Cannot close private guidance directory';
        }
        $args{before_spawn}->({directory=>$directory, request_path=>$request,
            stdout_path=>$stdout, request_sha256=>sha256_hex($bytes)})
            or die 'Cannot persist the guidance lease';
    }
    my $spawn = $args{spawn} || sub {
        require Plugins::BlissLibrary::Worker;
        return Plugins::BlissLibrary::Worker->start(@_);
    };
    die 'Guidance worker launcher is invalid' unless ref($spawn) eq 'CODE';
    die 'Guidance launch callback is invalid' if exists($args{on_spawn_attempt})
        && ref($args{on_spawn_attempt}) ne 'CODE';
    my $worker;
    {
        local %ENV = (%ENV, %$environment);
        $args{on_spawn_attempt}->() if $args{on_spawn_attempt};
        $worker = $spawn->(command=>[$args{program}, '--guidance-request', $request],
            stdout_path=>$stdout, stderr_path=>$stderr,
            lock_stdout=>($args{retain_files} && $^O ne 'MSWin32' ? 1 : 0));
    }
    die 'Guidance worker did not start' unless ref($worker);
    return bless {worker=>$worker, directory=>$directory, request=>$request, stdout=>$stdout, stderr=>$stderr,
        retain_files=>$args{retain_files} ? 1 : 0}, $class;
}

# Only the launching host may call this, and only before attempting a spawn.
# Refuse unexpected files rather than recursively deleting an altered directory.
sub cleanup_unstarted {
    my ($class, $dir, $journal) = @_;
    return 0 unless defined($dir) && !ref($dir) && -d $dir && !-l $dir
        && basename($dir) =~ /\Abliss-guidance-[A-Za-z0-9_]+\z/;
    my $root = File::Spec->catdir($dir, 'leases');
    return 0 if -l $root;
    if (-d $root) {
        my $record = File::Spec->catfile($root, 'lease.json');
        return 0 if (-e $record || -l $record) && (!$journal || !$journal->remove('lease'));
        return 0 unless rmdir($root);
    }
    for my $name (qw(response.json error.log)) {
        my $path = File::Spec->catfile($dir, $name);
        return 0 if -e $path || -l $path;
    }
    my $request = File::Spec->catfile($dir, 'request.json');
    return 0 if -l $request;
    return 0 if -e $request && !unlink($request);
    return rmdir($dir) ? 1 : 0;
}

sub poll {
    my $self = shift;
    return $self->{terminal} if $self->{terminal};
    my $status = $self->{worker}->poll;
    return $status if ($status->{state} || '') eq 'running' || ($status->{state} || '') eq 'cancelling';
    my $response;
    if (-f $self->{stdout} && !-l $self->{stdout} && -s $self->{stdout} <= $MAX_RESPONSE
            && open(my $fh, '<:raw', $self->{stdout})) {
        my $bytes = do { local $/; <$fh> };
        close $fh;
        $response = eval { JSON::PP::decode_json($bytes) };
        $response = undef unless ref($response) eq 'HASH'
            && ($response->{response_version} || '') eq 'guidance_host_response_v1';
    }
    # Never infer a provider's reader lifecycle from the worker process status.
    # An absent/incomplete response leaves the provider's durable lease held.
    if ($response && ($status->{state} || '') ne 'completed' && !$status->{exit_status_unknown}) {
        $response->{valid} = 0;
    }
    my $terminal = $self->{terminal} = $response
        ? {state=>'completed', response=>$response}
        : {state=>'failed', error=>'Guidance worker returned no complete response'};
    unless ($self->{retain_files}) {
        unlink $self->{request}, $self->{stdout}, $self->{stderr};
        rmdir $self->{directory};
    }
    return $terminal;
}

sub cleanup {
    my $self = shift;
    my $response = $self->{terminal} && $self->{terminal}{response};
    return 0 unless $self->{retain_files} && ref($response) eq 'HASH'
        && ($response->{reader_lifecycle_v1} || '') =~ /\A(?:reaped|not_started)\z/;
    for my $path ($self->{request}, $self->{stdout}, $self->{stderr}) {
        return 0 if (-e $path || -l $path) && !unlink($path);
    }
    return 0 if -l $self->{directory};
    return rmdir($self->{directory}) ? 1 : 0;
}

1;
