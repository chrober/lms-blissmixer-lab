use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use FindBin;
use Time::HiRes ();
use JSON::PP ();
use lib "$FindBin::Bin/..", "$FindBin::Bin/../BlissMixerLab/SharedInventory/lib",
    "$FindBin::Bin/../BlissMixerLab";
use Plugins::BlissMixerLab::GuidanceOneShot;
use Plugins::BlissMixerLab::GuidanceLeaseRecovery;

my $mixer = $ENV{BLISS_LAB_V3_MIXER};
my $python = $ENV{BLISS_LAB_V3_PYTHON};
plan skip_all => 'set the native mixer and Python paths for this integration test' unless $mixer && $python;
my $fixture = File::Spec->rel2abs("$FindBin::Bin/fixtures/generic-v3-provider.py");
my $request = {
    request_version=>'guidance_host_request_v1', job_id=>'job', request_id=>'request', deadline_ms=>5000,
    provider=>{provider_id=>'third-party-native', program=>$python, argv=>[$fixture], options=>{}, artifacts=>[], resources=>[]},
    policy=>{selected_channels=>[{channel=>'personal_rating', policy=>'bounded_influence', weight=>0.8}]},
    context=>{scope=>'global'}, candidates=>[{candidate_id=>'track-match'}],
};
$request->{provider}{options}{host_boolean} = JSON::XS::true()
    if eval { require JSON::XS; 1 };
my $directory = tempdir(CLEANUP=>1);
my $job = Plugins::BlissMixerLab::GuidanceOneShot->start(work_dir=>$directory, program=>$mixer,
    request=>$request, environment=>{BLISS_TEST_EXPECT_SECRET=>'1', BLISS_TEST_PRIVATE_VALUE=>'private-value'});
my $limit = Time::HiRes::time() + 15;
my $result;
while (Time::HiRes::time() < $limit) {
    $result = $job->poll;
    last unless ($result->{state} || '') eq 'running';
    Time::HiRes::sleep(0.05);
}
is($result->{state}, 'completed', 'real one-shot worker completes');
ok($result->{response}{valid}, 'native provider received its required private environment');
is($result->{response}{reader_lifecycle_v1}, 'reaped', 'native reader was reaped before response');
is($result->{response}{v3_signals}[0]{candidate_id}, 'track-match', 'real native signal returns');
unlike(JSON::PP::encode_json($result->{response}), qr/private-value/, 'credential is absent from the returned response');
my $bad_job = Plugins::BlissMixerLab::GuidanceOneShot->start(work_dir=>$directory, program=>$mixer,
    request=>$request, environment=>{BLISS_TEST_EXPECT_SECRET=>'1', BLISS_TEST_PRIVATE_VALUE=>'wrong-value'});
$limit = Time::HiRes::time() + 15;
while (Time::HiRes::time() < $limit) {
    $result = $bad_job->poll;
    last unless ($result->{state} || '') eq 'running';
    Time::HiRes::sleep(0.05);
}
is($result->{state}, 'completed', 'failed provider returns a complete native response');
ok(!$result->{response}{valid}, 'provider cannot succeed with the wrong private value');
is($result->{response}{reader_lifecycle_v1}, 'reaped', 'failed provider reader is still reaped');
unlike(JSON::PP::encode_json($result->{response}), qr/wrong-value/, 'failed request does not reveal the private value');
my $leased_job = Plugins::BlissMixerLab::GuidanceOneShot->start(work_dir=>$directory, program=>$mixer,
    request=>$request, retain_files=>1,
    before_spawn=>sub {
        my $ctx = shift;
        mkdir "$ctx->{directory}/leases" or die $!;
        my $journal = Plugins::BlissGuidance::LeaseJournal->new("$ctx->{directory}/leases");
        return $journal->create('lease', {provider_id=>'third-party',native_provider_id=>'third-party-native',
            resources=>[],artifacts=>[],binding=>{job_id=>'job',provider_id=>'third-party-native',
            request_sha256=>$ctx->{request_sha256}}});
    },
    environment=>{BLISS_TEST_EXPECT_SECRET=>'1', BLISS_TEST_PRIVATE_VALUE=>'private-value'});
$limit = Time::HiRes::time() + 15;
while (Time::HiRes::time() < $limit) {
    $result = $leased_job->poll;
    last unless ($result->{state} || '') eq 'running';
    Time::HiRes::sleep(0.05);
}
is($result->{response}{reader_lifecycle_v1}, 'reaped', 'leased native reader produces reap proof');
ok(-f $leased_job->{request} && -f $leased_job->{stdout}, 'leased request and proof remain after process exit');
my $released = 0;
if ($^O eq 'MSWin32') {
    ok(!Plugins::BlissMixerLab::GuidanceLeaseRecovery::recover($leased_job->{directory}, sub {}),
        'recovery fails closed without the Unix output lock');
} else {
    ok(Plugins::BlissMixerLab::GuidanceLeaseRecovery::recover($leased_job->{directory}, sub {
        return {durable=>1,guard=>{},resources=>[],artifacts=>[],release=>sub {$released++}};
    }), 'real native result can be reconciled after its process exits');
    is($released,1,'real native recovery invokes provider-owned release');
}
SKIP: {
    skip 'crash and inherited lock test requires Unix', 4 if $^O eq 'MSWin32';
    pipe(my $reader, my $writer) or die $!;
    my $pid = fork();
    skip 'fork unavailable', 4 unless defined $pid;
    if (!$pid) {
        close $reader;
        my $orphan = Plugins::BlissMixerLab::GuidanceOneShot->start(work_dir=>$directory, program=>$mixer,
            request=>$request, retain_files=>1, environment=>{BLISS_TEST_SCORE_DELAY=>'2'},
            before_spawn=>sub {
                my $ctx = shift;
                mkdir "$ctx->{directory}/leases" or die $!;
                return Plugins::BlissGuidance::LeaseJournal->new("$ctx->{directory}/leases")->create('lease',
                    {provider_id=>'third-party',native_provider_id=>'third-party-native',resources=>[],artifacts=>[],
                    binding=>{job_id=>'job',provider_id=>'third-party-native',request_sha256=>$ctx->{request_sha256}}});
            });
        print {$writer} $orphan->{directory}, "\n"; close $writer;
        sleep 20;
        exit 0;
    }
    close $writer;
    my $orphan_dir = <$reader>; close $reader;
    chomp $orphan_dir if defined $orphan_dir;
    ok(defined($orphan_dir) && -d $orphan_dir, 'host started a real native worker with a durable journal');
    kill 'KILL', $pid;
    waitpid($pid, 0);
    my $count = 0;
    my $resolve = sub { return {durable=>1,guard=>{},resources=>[],artifacts=>[],release=>sub {$count++}} };
    ok(!Plugins::BlissMixerLab::GuidanceLeaseRecovery::recover($orphan_dir, $resolve),
        'host crash does not release while the native reader is active');
    my $deadline = Time::HiRes::time() + 10;
    my $recovered = 0;
    while (Time::HiRes::time() < $deadline) {
        $recovered = Plugins::BlissMixerLab::GuidanceLeaseRecovery::recover($orphan_dir, $resolve);
        last if $recovered;
        Time::HiRes::sleep(0.1);
    }
    ok($recovered, 'surviving native worker supplies proof for recovery after host crash');
    is($count,1,'crash recovery releases the provider lease exactly once');
}
done_testing();
