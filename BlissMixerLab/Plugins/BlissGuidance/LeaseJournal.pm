package Plugins::BlissGuidance::LeaseJournal;
use strict;
use warnings;
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_EXCL :flock);
use File::Spec ();
use IO::Handle ();
use JSON::PP ();

my $MAX_RECORD = 256 * 1024;

# Hold the same handle through verification and settlement. On Windows,
# deny sharing instead of relying on flock surviving a process launch.
sub recovery_supported {
    return 1 unless $^O eq 'MSWin32';
    return eval { require Win32API::File; require Symbol; 1 } || 0;
}

sub open_completed_output {
    my ($self, $path, $limit) = @_;
    return unless defined($path) && !ref($path) && !-l $path && -f $path;
    my @before = lstat($path);
    return unless @before && $before[7] <= $limit;
    my $fh;
    if ($^O eq 'MSWin32') {
        return unless recovery_supported();
        my $attrs = Win32API::File::GetFileAttributes($path);
        return if !defined($attrs) || ($attrs & 0x400); # reparse point
        my $handle = Win32API::File::createFile($path, 're', '') or return;
        $fh = Symbol::gensym();
        unless (Win32API::File::OsFHandleOpen($fh, $handle, 'rb')) {
            Win32API::File::CloseHandle($handle);
            return;
        }
    } else {
        sysopen($fh, $path, O_RDONLY) or return;
        flock($fh, LOCK_EX | LOCK_NB) or return;
    }
    binmode $fh, ':raw' or return;
    my @opened = stat($fh);
    return unless @opened && $opened[7] <= $limit
        && $before[0] == $opened[0] && $before[1] == $opened[1];
    return $fh;
}

sub new {
    my ($class, $root) = @_;
    die 'invalid lease journal directory' unless defined($root) && !ref($root)
        && -d $root && !-l $root;
    my @stat = lstat($root);
    die 'cannot inspect lease journal directory' unless @stat;
    return bless {root=>$root, device=>$stat[0], inode=>$stat[1]}, $class;
}
sub _path {
    my ($self, $id) = @_;
    return unless defined($id) && !ref($id) && $id =~ /\A[A-Za-z0-9._-]{1,128}\z/
        && $id ne '.' && $id ne '..' && -d $self->{root} && !-l $self->{root};
    my @stat = lstat($self->{root});
    return unless @stat && $stat[0] == $self->{device} && $stat[1] == $self->{inode};
    return File::Spec->catfile($self->{root}, "$id.json");
}
sub _sync_root {
    my $self = shift;
    # Native Windows does not permit opening a directory through Perl's
    # ordinary file interface. The flushed file survives a process restart,
    # but power-loss durability is not claimed on that platform.
    return 1 if $^O eq 'MSWin32';
    return 0 unless sysopen(my $dh, $self->{root}, O_RDONLY);
    my $synced = eval { $dh->sync };
    close $dh;
    return $synced ? 1 : 0;
}
sub _keys {
    my ($value, $allowed) = @_;
    return 0 unless ref($value) eq 'HASH';
    my %allowed = map { $_=>1 } @$allowed;
    return !grep { !$allowed{$_} } keys %$value;
}
sub _valid {
    my $r = shift;
    return 0 unless _keys($r, [qw(provider_id native_provider_id resources artifacts binding)]);
    for my $key (qw(provider_id native_provider_id)) {
        return 0 unless defined($r->{$key}) && !ref($r->{$key}) && $r->{$key} =~ /\A[a-z][a-z0-9-]{1,63}\z/;
    }
    my $b = $r->{binding};
    return 0 unless _keys($b, [qw(job_id provider_id request_sha256)])
        && defined($b->{job_id}) && !ref($b->{job_id}) && $b->{job_id} =~ /\A[A-Za-z0-9._-]{1,128}\z/
        && defined($b->{provider_id}) && !ref($b->{provider_id}) && $b->{provider_id} eq $r->{native_provider_id}
        && defined($b->{request_sha256}) && !ref($b->{request_sha256}) && $b->{request_sha256} =~ /\A[0-9a-f]{64}\z/;
    return 0 unless ref($r->{resources}) eq 'ARRAY' && ref($r->{artifacts}) eq 'ARRAY';
    for my $a (@{$r->{artifacts}}) {
        return 0 unless _keys($a, [qw(kind path sha256)]) && defined($a->{kind}) && !ref($a->{kind}) && length($a->{kind})
            && defined($a->{path}) && !ref($a->{path}) && length($a->{path}) && index($a->{path}, "\0") < 0
            && defined($a->{sha256}) && !ref($a->{sha256}) && $a->{sha256} =~ /\A[0-9a-f]{64}\z/;
    }
    for my $resource (@{$r->{resources}}) {
        return 0 unless _keys($resource, [qw(kind path access consistency)])
            && defined($resource->{kind}) && !ref($resource->{kind}) && length($resource->{kind})
            && defined($resource->{path}) && !ref($resource->{path}) && length($resource->{path}) && index($resource->{path}, "\0") < 0
            && ($resource->{access} || '') eq 'read_only'
            && _keys($resource->{consistency}, [qw(kind generation)])
            && ($resource->{consistency}{kind} || '') =~ /\A(?:live|snapshot|generation_guard)\z/;
        return 0 if $resource->{consistency}{kind} ne 'live' && (!defined($resource->{consistency}{generation})
            || ref($resource->{consistency}{generation}) || $resource->{consistency}{generation} !~ /\S/);
    }
    return 1;
}
sub create {
    my ($self, $id, $record) = @_;
    my $path = $self->_path($id);
    return 0 unless defined($path) && _valid($record);
    my $bytes = eval { JSON::PP->new->utf8->canonical->encode({version=>1, record=>$record}) };
    return 0 unless defined($bytes) && length($bytes) <= $MAX_RECORD;
    return 0 unless sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL, 0600);
    binmode $fh, ':raw';
    my $written = print {$fh} $bytes;
    my $synced = $written && eval { $fh->sync };
    my $closed = close $fh;
    # A partial file is left in place and rejected on read, rather than
    # pretending it proves that no reader can exist.
    return 0 unless $written && $synced && $closed;
    # Persist the directory entry as well on Unix. A journal that cannot be
    # made durable must not authorize the reader to start.
    return $self->_sync_root;
}
sub read {
    my ($self, $id) = @_;
    my $path = $self->_path($id);
    return unless defined($path) && !-l $path && -f $path;
    my @before = lstat($path);
    return unless @before && $before[7] <= $MAX_RECORD;
    return unless sysopen(my $fh, $path, O_RDONLY);
    binmode $fh, ':raw';
    my @opened = stat($fh);
    return unless @opened && $opened[0] == $before[0] && $opened[1] == $before[1];
    local $/;
    my $bytes = <$fh>;
    close $fh;
    return unless defined($bytes) && length($bytes) <= $MAX_RECORD;
    my $envelope = eval { JSON::PP->new->utf8->decode($bytes) };
    return unless _keys($envelope, [qw(version record)]) && defined($envelope->{version})
        && !ref($envelope->{version}) && "$envelope->{version}" eq '1';
    return _valid($envelope->{record}) ? $envelope->{record} : undef;
}
sub remove {
    my ($self, $id) = @_;
    my $path = $self->_path($id);
    return 0 unless defined($path) && !-l $path && -f $path;
    return 0 unless unlink($path);
    return $self->_sync_root;
}
sub ids {
    my $self = shift;
    return unless defined $self->_path('probe');
    opendir(my $dh, $self->{root}) or return;
    my @ids = sort map { /\A([A-Za-z0-9._-]{1,128})\.json\z/ ? $1 : () } readdir($dh);
    closedir $dh;
    # Include invalid or incomplete records: callers must not mistake a
    # corrupt journal for proof that no lease is pending.
    return \@ids;
}
1;
