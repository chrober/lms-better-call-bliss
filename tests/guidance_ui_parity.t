use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use FindBin;
use Test::More;

my $root = "$FindBin::Bin/..";
my %canonical = (
    'BetterCallBliss/Plugins/BlissGuidance/ResourceLease.pm'
        => '6abf00390b113eb4c0af412e3011557fa2d3228fcf21082a6a594e3590569e93',
    'BetterCallBliss/Plugins/BlissGuidance/LeaseJournal.pm'
        => 'dbe14c0d2e2fe4f911567875ea28904c4c304cc325d30b39ca0f7904b02c1725',
    'BetterCallBliss/Plugins/BlissGuidance/SettingsModel.pm'
        => '0f9718d4325a071fb9b9480b04d4f23885994136b3209ae5318c73f4514f224b',
    'BetterCallBliss/Plugins/BlissGuidance/Policy.pm'
        => '6aef9836b94b48b1f702d66aad625b2556f8c91f69006033defff5e029a40f0a',
    'BetterCallBliss/HTML/EN/plugins/BlissGuidance/settings/guidance-provider-controls.html'
        => '5c00893c6005103d66cc70fc430381306746dc1727aad09551110a8d0baaa8c6',
    'BetterCallBliss/HTML/EN/plugins/BlissGuidance/settings/guidance-provider-controls.js'
        => '0957041d2ace48096e9ec101006a8f7185ade8e467b13a130170fb3488672c4e',
);

for my $relative (sort keys %canonical) {
    my $path = "$root/$relative";
    ok(-f $path, "$relative is vendored with the plugin");
    next unless -f $path;
    open my $fh, '<:raw', $path or die "cannot read $path: $!";
    my $content = do { local $/; <$fh> };
    close $fh;
    is(sha256_hex($content), $canonical{$relative},
        "$relative is byte-for-byte pinned to the canonical shared-host asset");
}

my $settings_template = "$root/BetterCallBliss/HTML/EN/plugins/BetterCallBliss/settings/bettercallbliss.html";
open my $template_fh, '<', $settings_template or die "cannot read $settings_template: $!";
my $template = do { local $/; <$template_fh> };
close $template_fh;
like($template, qr/PROCESS\s+"plugins\/BlissGuidance\/settings\/guidance-provider-controls\.html"/,
    'settings page renders the shared guidance partial');
like($template, qr/BlissGuidanceHostControls\.bindGuidanceProviderControls/,
    'settings page binds the shared guidance interaction asset');
like($template, qr/SET\s+guidance_ui\.available_token\s*=\s*"PLUGIN_BETTERCALLBLISS_GUIDANCE_PROVIDER_AVAILABLE"/,
    'settings page supplies the established Better Call Bliss labels for installed Settings.pm compatibility');

done_testing;
