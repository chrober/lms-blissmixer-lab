use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use File::Spec;
use FindBin;
use Test::More;

my $repo = File::Spec->catdir($FindBin::Bin, '..');
my $host = File::Spec->catdir($repo, '..', 'lms-bliss-guidance-host');

sub file_hash {
    my ($path) = @_;
    return 'missing' unless -f $path;
    open my $fh, '<:raw', $path or die "cannot read $path: $!";
    return sha256_hex(do { local $/; <$fh> });
}

my @assets = (
    [
        'Plugins/BlissGuidance/ResourceLease.pm',
        'BlissMixerLab/Plugins/BlissGuidance/ResourceLease.pm',
        '6abf00390b113eb4c0af412e3011557fa2d3228fcf21082a6a594e3590569e93',
    ],
    [
        'Plugins/BlissGuidance/LeaseJournal.pm',
        'BlissMixerLab/Plugins/BlissGuidance/LeaseJournal.pm',
        'dbe14c0d2e2fe4f911567875ea28904c4c304cc325d30b39ca0f7904b02c1725',
    ],
    [
        'Plugins/BlissGuidance/Policy.pm',
        'BlissMixerLab/Plugins/BlissGuidance/Policy.pm',
        '6aef9836b94b48b1f702d66aad625b2556f8c91f69006033defff5e029a40f0a',
    ],
    [
        'Plugins/BlissGuidance/SettingsModel.pm',
        'BlissMixerLab/Plugins/BlissGuidance/SettingsModel.pm',
        '0f9718d4325a071fb9b9480b04d4f23885994136b3209ae5318c73f4514f224b',
    ],
    [
        'HTML/settings/guidance-provider-controls.html',
        'BlissMixerLab/HTML/EN/plugins/BlissGuidance/settings/guidance-provider-controls.html',
        '5c00893c6005103d66cc70fc430381306746dc1727aad09551110a8d0baaa8c6',
    ],
    [
        'HTML/settings/guidance-provider-controls.js',
        'BlissMixerLab/HTML/EN/plugins/BlissGuidance/settings/guidance-provider-controls.js',
        '0957041d2ace48096e9ec101006a8f7185ade8e467b13a130170fb3488672c4e',
    ],
);

for my $asset (@assets) {
    my ($canonical, $vendored, $expected) = @$asset;
    SKIP: {
        skip "shared host checkout is not present in this standalone repository", 1
            unless -d $host;
        is(
            file_hash(File::Spec->catfile($host, split m{/}, $canonical)),
            $expected,
            "canonical $canonical remains the reviewed host contract",
        );
    }
    is(
        file_hash(File::Spec->catfile($repo, split m{/}, $vendored)),
        $expected,
        "Lab vendors canonical $canonical byte-for-byte",
    );
}

my $settings_path = File::Spec->catfile($repo, 'BlissMixerLab', 'Settings.pm');
open my $settings_fh, '<', $settings_path or die "cannot read $settings_path: $!";
my $settings = do { local $/; <$settings_fh> };
like($settings, qr/use\s+Plugins::BlissGuidance::SettingsModel;/,
    'Lab builds provider sections through the canonical settings model');
like($settings, qr/Plugins::BlissGuidance::SettingsModel::provider_sections/,
    'Lab delegates descriptor rendering state to the canonical model');

my $template_path = File::Spec->catfile(
    $repo, 'BlissMixerLab', 'HTML', 'EN', 'plugins', 'BlissMixerLab',
    'settings', 'blissmixerlab.html',
);
open my $template_fh, '<', $template_path or die "cannot read $template_path: $!";
my $template = do { local $/; <$template_fh> };
like($template, qr/PROCESS\s+"plugins\/BlissGuidance\/settings\/guidance-provider-controls\.html"/,
    'Lab settings page renders canonical provider controls');
like($template, qr/PROCESS\s+"plugins\/BlissGuidance\/settings\/guidance-provider-controls\.js"/,
    'Lab settings page loads canonical provider-control behavior');
unlike($template, qr/function\s+copyGuidanceInheritedDefault\s*\(/,
    'Lab no longer carries a divergent inherited-default handler');
unlike($template, qr/function\s+updateGuidanceProviderControls\s*\(/,
    'Lab no longer carries a divergent provider-toggle handler');
like($template, qr/SET\s+guidance_ui\.available_token\s*=\s*"BLISSMIXERLAB_GUIDANCE_PROVIDER_AVAILABLE"/,
    'settings page supplies the established Lab labels for installed Settings.pm compatibility');

my $provider_controls_path = File::Spec->catfile(
    $repo, 'BlissMixerLab', 'HTML', 'EN', 'plugins', 'BlissGuidance',
    'settings', 'guidance-provider-controls.html',
);
open my $provider_controls_fh, '<', $provider_controls_path
    or die "cannot read $provider_controls_path: $!";
my $provider_controls = do { local $/; <$provider_controls_fh> };
like($provider_controls, qr/control\.enum_options/,
    'Lab uses descriptor enum options from the shared guidance renderer');
like($provider_controls, qr/option\.label_token\s*\|\s*string/,
    'Lab renders localized enum labels supplied by providers');
unlike($provider_controls, qr/control\.enum_values/,
    'Lab does not fall back to raw enum keys');

done_testing();
