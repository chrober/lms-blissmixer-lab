use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use Digest::SHA qw(sha256_hex);
use File::Spec;

BEGIN {
    for my $name (qw(JSON/XS/VersionOneAndTwo.pm Slim/Utils/Misc.pm Plugins/BlissMixerLab/RepeatIdentitySnapshot.pm Slim/Music/VirtualLibraries.pm Plugins/BlissLibrary/BundleGuard.pm Plugins/BlissLibrary/MixerClient.pm Plugins/BlissLibrary/JsonCodec.pm Plugins/BlissLibrary/SourceIdentity.pm Slim/Utils/Prefs.pm Slim/Utils/Timers.pm Slim/Music/Import.pm)) { $INC{$name}=__FILE__ }
}
{ package JSON::XS::VersionOneAndTwo; sub import {} }
{ package Slim::Music::VirtualLibraries; our $id='jazz'; sub getRealId { $_[1] } sub getLibraryIdForClient { $id } }
{ package Slim::Utils::Misc; sub getMediaDirs { ['/music'] } }
{ package Slim::Utils::Prefs; our $dir; sub preferences { bless {}, 'RetryPrefs' } }
{ package RetryPrefs; sub get { $Slim::Utils::Prefs::dir } }
{ package Slim::Music::Import; sub stillScanning { 0 } sub lastScanTime { 1 } }
{ package Slim::Utils::Timers; our @pending; sub setTimer { push @pending, $_[2] } }
{ package Slim::Schema; sub dbh { bless {}, 'RetryDB' } }
{ package RetryDB; sub selectall_arrayref { [[0,'main','/fixture/library.db']] } }
{ package Plugins::BlissLibrary::BundleGuard; sub register {} }
{ package Plugins::BlissLibrary::JsonCodec; sub canonical { JSON::PP->new->canonical } }
{ package Plugins::BlissLibrary::SourceIdentity; our $session; sub begin_session { bless {}, 'RetryObserver' } sub _check_session { 1 } }
{ package Plugins::BlissLibrary::LyrionRefresh; sub remember {} }
{ package Plugins::BlissLibrary::MixerClient;
  our (@outcomes,$starts);
  sub start { my ($class,%args)=@_; $starts++; return bless {result=>shift(@outcomes),args=>\%args}, 'RetryJob' } }
{ package RetryJob;
  sub poll { my $self=shift; return {state=>'failed',error=>'Library state changed'} if $self->{result}{state} eq 'completed' && !$self->{args}{is_current}->(); return $self->{result} }
  sub cancel { 1 } }
require './BlissMixerLab/CandidateLibrarySnapshot.pm';
$Slim::Utils::Prefs::dir = tempdir(CLEANUP=>1);
no warnings 'redefine';
local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::_source_state = sub { 'same' };
local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::init_shared_refresh = sub { 1 };
local *Plugins::BlissMixerLab::CandidateLibrarySnapshot::_log_shared_inventory = sub { };
sub drain { my $limit=50; while (@Slim::Utils::Timers::pending && $limit--) { shift(@Slim::Utils::Timers::pending)->() } }
my $race = {state=>'failed',error=>'Database changed during validation session: /fixture/library.db'};
my $success = {state=>'completed',artifact=>{path=>'/fixture/inventory',sha256=>'a'x64},cache_key=>'key',cache_state=>'built'};
@Plugins::BlissLibrary::MixerClient::outcomes=($race,$success);
my ($result,$error,$calls); my $player=bless {},'RetryPlayer';
Plugins::BlissMixerLab::CandidateLibrarySnapshot::prepare_async($player,'jazz','/fixture/bliss.db',sub { ($result,$error)=@_; $calls++ });
drain();
is($calls,1,'transient validation race calls the final callback exactly once');
ok($result && !$error,'a fresh retry succeeds after one validation race');
is($Plugins::BlissLibrary::MixerClient::starts,2,'validation retry starts exactly one fresh worker');
{
    my $before = $Plugins::BlissLibrary::MixerClient::starts;
    @Plugins::BlissLibrary::MixerClient::outcomes=($race,$race,$race,$success);
    my ($final,$reason,$count);
    Plugins::BlissMixerLab::CandidateLibrarySnapshot::prepare_async($player,'jazz','/fixture/bliss.db',sub { ($final,$reason)=@_; $count++ });
    drain();
    is($Plugins::BlissLibrary::MixerClient::starts - $before,3,'continuously changing sources are limited to three attempts');
    ok($count == 1 && !$final && $reason =~ /Database changed/, 'persistent races fail once without using stale candidates');
}
{
    my $before = $Plugins::BlissLibrary::MixerClient::starts;
    @Plugins::BlissLibrary::MixerClient::outcomes=({state=>'failed',error=>'database inaccessible'},$success);
    my ($reason,$count);
    Plugins::BlissMixerLab::CandidateLibrarySnapshot::prepare_async($player,'jazz','/fixture/bliss.db',sub { $reason=$_[1]; $count++ });
    drain();
    ok($count == 1 && $reason eq 'database inaccessible', 'unrelated errors are reported without retry');
    is($Plugins::BlissLibrary::MixerClient::starts - $before,1,'unrelated failure launches no extra worker');
}
{
    my $before = $Plugins::BlissLibrary::MixerClient::starts;
    @Plugins::BlissLibrary::MixerClient::outcomes=($race,$success);
    my ($reason,$count);
    Plugins::BlissMixerLab::CandidateLibrarySnapshot::prepare_async($player,'jazz','/fixture/bliss.db',sub { $reason=$_[1]; $count++ });
    shift(@Slim::Utils::Timers::pending)->();
    local $Slim::Music::VirtualLibraries::id = 'other';
    drain();
    ok($count == 1 && $reason =~ /library changed/, 'retry is cancelled when the player selects a different library');
    is($Plugins::BlissLibrary::MixerClient::starts - $before,1,'changed library never launches a stale-scope retry');
}
{
    @Plugins::BlissLibrary::MixerClient::outcomes=($success);
    my ($result,$reason,$count);
    Plugins::BlissMixerLab::CandidateLibrarySnapshot::prepare_async($player,'jazz','/fixture/bliss.db',sub { ($result,$reason)=@_; $count++ });
    local $Slim::Music::VirtualLibraries::id = 'other';
    drain();
    ok($count == 1 && !$result && $reason, 'a player library change during a normal build rejects the old-scope result');
}
{
    local $Slim::Music::VirtualLibraries::id = 'jazz2';
    my $path = File::Spec->catfile($Slim::Utils::Prefs::dir, 'candidate-fixture.json');
    open my $fh, '>:raw', $path or die $!; print {$fh} '[]'; close $fh;
    my $warm = {state=>'completed',artifact=>{path=>$path,sha256=>sha256_hex('[]')},cache_key=>'key',cache_state=>'built'};
    @Plugins::BlissLibrary::MixerClient::outcomes=($warm);
    my ($prime,$prime_error);
    Plugins::BlissMixerLab::CandidateLibrarySnapshot::prepare_async($player,'jazz2','/fixture/bliss.db',sub { ($prime,$prime_error)=@_ });
    drain();
    ok($prime && !$prime_error, 'a valid inventory primes warm reuse');
    my ($old,$reason,$count);
    Plugins::BlissMixerLab::CandidateLibrarySnapshot::prepare_async($player,'jazz2','/fixture/bliss.db',sub { ($old,$reason)=@_; $count++ });
    $Slim::Music::VirtualLibraries::id = 'other';
    drain();
    ok($count == 1 && !$old && $reason, 'a library change during warm validation rejects the old-scope inventory');
}
{
    my $before = $Plugins::BlissLibrary::MixerClient::starts;
    @Plugins::BlissLibrary::MixerClient::outcomes=($race,$success);
    my ($reason,$count);
    Plugins::BlissMixerLab::CandidateLibrarySnapshot::prepare_async($player,'jazz','/fixture/bliss.db',sub { $reason=$_[1]; $count++ });
    shift(@Slim::Utils::Timers::pending)->();
    Plugins::BlissMixerLab::CandidateLibrarySnapshot::shutdown_shared_refresh();
    drain();
    ok($count == 1 && $reason =~ /cancelled/, 'shutdown cancels a pending retry exactly once');
    is($Plugins::BlissLibrary::MixerClient::starts - $before,1,'shutdown prevents the delayed retry from launching');
}
done_testing();
