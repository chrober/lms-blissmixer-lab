use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use JSON::PP ();
use FindBin;
use lib "$FindBin::Bin/..";
use Plugins::BlissMixerLab::GuidanceOneShot;

{
    package LocalWorker;
    sub new { bless {args=>$_[1], polls=>0}, $_[0] }
    sub poll {
        my $self = shift;
        return {state=>'running'} unless $self->{polls}++;
        open my $out, '>:raw', $self->{args}{stdout_path} or die $!;
        print {$out} JSON::PP::encode_json({response_version=>'guidance_host_response_v1',
            valid=>1, reader_lifecycle_v1=>'reaped', signals=>[]});
        close $out;
        return {state=>'completed'};
    }
}

my $parent = tempdir(CLEANUP=>1);
my ($request_file, $worker_args, $seen_secret);
local $ENV{BLISS_TEST_PRIVATE_VALUE} = 'previous';
my $job = Plugins::BlissMixerLab::GuidanceOneShot->start(
    work_dir=>$parent, program=>'trusted-mixer', request=>{job_id=>'j'},
    environment=>{BLISS_TEST_PRIVATE_VALUE=>'private-value'},
    spawn=>sub {
        $worker_args = {@_};
        $request_file = $worker_args->{command}[2];
        $seen_secret = $ENV{BLISS_TEST_PRIVATE_VALUE};
        return LocalWorker->new($worker_args);
    });
is($seen_secret, 'private-value', 'provider environment exists while spawning');
is($ENV{BLISS_TEST_PRIVATE_VALUE}, 'previous', 'provider environment is restored immediately');
is_deeply([@{$worker_args->{command}}[0,1]], ['trusted-mixer','--guidance-request'], 'starts the bounded one-shot mode');
ok(-f $request_file, 'request is available to the child');
open my $in, '<:raw', $request_file or die $!;
my $payload = do { local $/; <$in> };
close $in;
unlike($payload, qr/private-value/, 'request file contains no environment credentials');
is($job->poll->{state}, 'running', 'does not block while native reader is running');
my $result = $job->poll;
is($result->{state}, 'completed', 'reads completed native response');
is($result->{response}{reader_lifecycle_v1}, 'reaped', 'preserves reader lifecycle proof');
ok(!-e $request_file, 'removes request only after worker completion');
my ($retained_request, $retained_worker_args, $prepared_before_spawn);
my $retained = Plugins::BlissMixerLab::GuidanceOneShot->start(
    work_dir=>$parent, program=>'trusted-mixer', request=>{job_id=>'retained'},
    retain_files=>1, before_spawn=>sub {
        my ($context) = @_;
        $prepared_before_spawn = $context;
        return 1;
    }, spawn=>sub {
        my %args = @_;
        die 'must prepare before launch' unless $prepared_before_spawn;
        $retained_worker_args = \%args;
        $retained_request = $args{command}[2];
        return LocalWorker->new(\%args);
    });
ok($prepared_before_spawn && -f $prepared_before_spawn->{request_path},
    'durable lease can be journalled before the worker starts');
is($retained_worker_args->{lock_stdout}, ($^O eq 'MSWin32' ? 0 : 1),
    'leased worker requests an inherited output lock where supported');
$retained->poll;
is($retained->poll->{state}, 'completed', 'leased worker completes normally');
ok(-f $retained_request, 'leased request and proof remain until explicitly settled');
ok($retained->cleanup, 'settled worker files can be removed explicitly');
ok(!-e $retained_request, 'explicit cleanup removes the private request');
my $unconfirmed_dir = tempdir(DIR=>$parent, CLEANUP=>1);
my $unconfirmed_file = File::Spec->catfile($unconfirmed_dir, 'request.json');
open my $unknown_fh, '>:raw', $unconfirmed_file or die $!; print {$unknown_fh} '{}'; close $unknown_fh;
my $unconfirmed = bless {retain_files=>1,directory=>$unconfirmed_dir,request=>$unconfirmed_file,
    stdout=>File::Spec->catfile($unconfirmed_dir,'response.json'),
    stderr=>File::Spec->catfile($unconfirmed_dir,'error.log'),
    terminal=>{response=>{reader_lifecycle_v1=>'unconfirmed'}}}, 'Plugins::BlissMixerLab::GuidanceOneShot';
ok(!$unconfirmed->cleanup, 'unconfirmed reader cannot authorize cleanup');
ok(-f $unconfirmed_file, 'unconfirmed request remains available for recovery');
my ($spawn_attempts, $before_attempts, $failed_directory) = (0,0,undef);
my $before_failed = eval { Plugins::BlissMixerLab::GuidanceOneShot->start(
    work_dir=>$parent, program=>'trusted-mixer', request=>{job_id=>'failure'},
    on_directory_created=>sub {$failed_directory=shift},
    before_spawn=>sub { die 'journal creation failed' },
    on_spawn_attempt=>sub {$before_attempts++},
    spawn=>sub {$spawn_attempts++; die 'must not spawn'}); 1 };
ok(!$before_failed, 'journal failure aborts one-shot preparation');
is($before_attempts,0,'journal failure never crosses the spawn boundary');
is($spawn_attempts,0,'journal failure never calls the process launcher');
ok(defined($failed_directory) && -d $failed_directory,
    'host can identify its private pre-launch directory after preparation failure');
ok(Plugins::BlissMixerLab::GuidanceOneShot->cleanup_unstarted($failed_directory),
    'private files from a proven unstarted worker can be cleaned');
ok(!-e $failed_directory, 'unstarted worker directory is removed');
my $ambiguous = eval { Plugins::BlissMixerLab::GuidanceOneShot->start(
    work_dir=>$parent, program=>'trusted-mixer', request=>{job_id=>'ambiguous'},
    on_spawn_attempt=>sub {$before_attempts++},
    spawn=>sub {$spawn_attempts++; die 'launcher lost its result'}); 1 };
ok(!$ambiguous, 'an ambiguous launcher error is reported');
is($before_attempts,1,'the spawn boundary is recorded before invoking the launcher');
is($spawn_attempts,1,'the ambiguous launcher was invoked');
SKIP: {
    skip 'JSON::XS is not installed', 4 unless eval { require JSON::XS; 1 };
    my $boolean_request;
    my $boolean_job = eval { Plugins::BlissMixerLab::GuidanceOneShot->start(
        work_dir=>$parent, program=>'trusted-mixer', request=>{observation_only=>JSON::XS::true(),
            nested=>[{enabled=>JSON::XS::false()}]},
        environment=>{}, spawn=>sub {
            my %args = @_;
            open my $fh, '<:raw', $args{command}[2] or die $!;
            $boolean_request = do { local $/; <$fh> };
            close $fh;
            return LocalWorker->new(\%args);
        }) };
    ok($boolean_job, 'one-shot request supports the host JSON boolean type');
    if ($boolean_job) {
        ok(JSON::PP::decode_json($boolean_request)->{observation_only}, 'observation remains a JSON boolean');
        my $false = JSON::PP::decode_json($boolean_request)->{nested}[0]{enabled};
        ok(JSON::PP::is_bool($false), 'nested false remains a JSON boolean');
        ok(!$false, 'nested false retains its false value');
        $boolean_job->poll;
        $boolean_job->poll;
    } else { fail('observation remains a JSON boolean'); fail('nested false remains a JSON boolean'); fail('nested false retains its false value') }
}
done_testing();
