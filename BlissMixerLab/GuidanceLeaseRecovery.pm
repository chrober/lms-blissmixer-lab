package Plugins::BlissMixerLab::GuidanceLeaseRecovery;
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use File::Basename qw(basename);
use File::Spec ();
use Fcntl qw(O_RDONLY :flock);
use JSON::PP ();
use Plugins::BlissGuidance::LeaseJournal;
use Plugins::BlissGuidance::ResourceLease;

sub _open_checked {
    my ($path, $limit, $lock) = @_;
    return if -l $path || !-f $path;
    my @before = lstat($path);
    return unless @before && $before[7] <= $limit;
    sysopen(my $fh, $path, O_RDONLY) or return;
    binmode $fh, ':raw';
    my @opened = stat($fh);
    return unless @opened && $before[0] == $opened[0] && $before[1] == $opened[1];
    return if $lock && !flock($fh, LOCK_EX|LOCK_NB);
    return $fh;
}

sub recover {
    my ($dir, $resolve) = @_;
    return 0 if $^O eq 'MSWin32';
    return 0 unless defined($dir) && !ref($dir) && ref($resolve) eq 'CODE'
        && basename($dir) =~ /\Abliss-guidance-[A-Za-z0-9_]+\z/ && -d $dir && !-l $dir;
    my $root = File::Spec->catdir($dir, 'leases');
    return 0 if !-d $root || -l $root;
    my $journal = eval { Plugins::BlissGuidance::LeaseJournal->new($root) } or return 0;
    my $record = $journal->read('lease') or return 0;
    my $input = _open_checked(File::Spec->catfile($dir, 'request.json'), 2*1024*1024, 0) or return 0;
    local $/;
    my $bytes = <$input>;
    return 0 unless defined($bytes) && length($bytes) <= 2*1024*1024
        && sha256_hex($bytes) eq $record->{binding}{request_sha256};
    my $request = eval { JSON::PP->new->utf8->decode($bytes) };
    return 0 unless ref($request) eq 'HASH' && ($request->{job_id} || '') eq $record->{binding}{job_id}
        && ref($request->{provider}) eq 'HASH'
        && ($request->{provider}{provider_id} || '') eq $record->{native_provider_id};
    my $json = JSON::PP->new->canonical;
    return 0 unless eval { $json->encode($request->{provider}{resources_v3} || []) eq $json->encode($record->{resources})
        && $json->encode($request->{provider}{artifacts} || []) eq $json->encode($record->{artifacts}) };
    my $output = _open_checked(File::Spec->catfile($dir, 'response.json'), 8*1024*1024, 1) or return 0;
    my $response_bytes = <$output>;
    return 0 unless defined($response_bytes) && length($response_bytes) <= 8*1024*1024;
    my $response = eval { JSON::PP->new->utf8->decode($response_bytes) };
    return 0 unless ref($response) eq 'HASH' && ($response->{response_version} || '') eq 'guidance_host_response_v1'
        && ($response->{reader_lifecycle_v1} || '') =~ /\A(?:reaped|not_started)\z/;
    my $lease = eval { $resolve->($record->{provider_id}, $record->{native_provider_id},
        $record->{resources}, $record->{artifacts}) } or return 0;
    my $registry = Plugins::BlissGuidance::ResourceLease->new;
    return 0 unless $registry->hold('recovered', $lease, $record->{resources}, $record->{artifacts}, $record->{binding})
        && $registry->settle('recovered', $response->{reader_lifecycle_v1});
    return 0 unless $journal->remove('lease');
    return 0 unless rmdir($root);
    for my $name (qw(request.json response.json error.log)) {
        my $path = File::Spec->catfile($dir, $name);
        return 0 if (-e $path || -l $path) && !unlink($path);
    }
    return rmdir($dir) ? 1 : 0;
}
1;
