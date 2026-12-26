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
SKIP: {
    skip 'JSON::XS is not installed', 2 unless eval { require JSON::XS; 1 };
    my $boolean_request;
    my $boolean_job = eval { Plugins::BlissMixerLab::GuidanceOneShot->start(
        work_dir=>$parent, program=>'trusted-mixer', request=>{observation_only=>JSON::XS::true()},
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
        $boolean_job->poll;
        $boolean_job->poll;
    } else { fail('observation remains a JSON boolean') }
}
done_testing();
