use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use Digest::SHA qw(sha256_hex);
use JSON::PP ();
use Fcntl qw(:flock);
require './BlissMixerLab/Plugins/BlissGuidance/ResourceLease.pm';
$INC{'Plugins/BlissGuidance/ResourceLease.pm'} = __FILE__;
require './BlissMixerLab/Plugins/BlissGuidance/LeaseJournal.pm';
$INC{'Plugins/BlissGuidance/LeaseJournal.pm'} = __FILE__;
require './BlissMixerLab/GuidanceLeaseRecovery.pm';

my $parent = tempdir(CLEANUP=>1);
my $dir = tempdir('bliss-guidance-XXXXXXXX', DIR=>$parent, CLEANUP=>1);
mkdir "$dir/leases" or die $!;
my $json = JSON::PP->new->canonical->utf8;
my $artifact = {kind=>'fixture',path=>'/private/evidence',sha256=>'a' x 64};
my $request = $json->encode({job_id=>'lab-123',provider=>{provider_id=>'fixture-native',
    resources_v3=>[],artifacts=>[$artifact]}});
open my $in, '>:raw', "$dir/request.json" or die $!; print {$in} $request; close $in;
my $journal = Plugins::BlissGuidance::LeaseJournal->new("$dir/leases");
ok($journal->create('lease',{provider_id=>'fixture-provider',native_provider_id=>'fixture-native',
    resources=>[],artifacts=>[$artifact],binding=>{job_id=>'lab-123',provider_id=>'fixture-native',
    request_sha256=>sha256_hex($request)}}),'lease recorded before native execution');
my $released=0;
my $resolver = sub { return {durable=>1,guard=>{},resources=>[],artifacts=>[$artifact],release=>sub {$released++}} };
my $recover = sub { Plugins::BlissMixerLab::GuidanceLeaseRecovery::recover($dir,$resolver) };
ok(!$recover->(), 'missing result cannot release a lease');
open my $out, '>:raw', "$dir/response.json" or die $!; print {$out} '{'; close $out;
ok(!$recover->(), 'partial result cannot release a lease');
my $response = {response_version=>'guidance_host_response_v1',reader_lifecycle_v1=>'reaped',valid=>1};
open $out, '>:raw', "$dir/response.json" or die $!; print {$out} $json->encode($response); close $out;
if ($^O eq 'MSWin32') {
    ok(!$recover->(), 'Windows recovery fails closed without an inherited lock');
} else {
    open my $lock, '+<:raw', "$dir/response.json" or die $!;
    flock($lock,LOCK_EX|LOCK_NB) or die $!;
    ok(!$recover->(), 'active native writer blocks recovery');
    close $lock;
    open my $append, '>>:raw', "$dir/request.json" or die $!; print {$append} ' '; close $append;
    ok(!$recover->(), 'changed request bytes cannot release a lease');
    is($released,0,'unverified evidence never releases the provider resource');
    open $in, '>:raw', "$dir/request.json" or die $!; print {$in} $request; close $in;
    ok($recover->(), 'matching finished native result recovers the lease');
    is($released,1,'provider performs exactly one release');
}
done_testing();
