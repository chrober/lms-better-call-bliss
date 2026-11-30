use strict;
use warnings;
use Test::More;

sub contents {
    open my $fh, '<:raw', shift or die $!;
    local $/;
    return <$fh>;
}
my $template = contents('BetterCallBliss/HTML/EN/plugins/BetterCallBliss/index.html');
my $strings = contents('BetterCallBliss/strings.txt');
for my $name (qw(PENDING FAILED LAST_COMPLETED NONE)) {
    my $token = 'PLUGIN_BETTERCALLBLISS_AUDIT_' . $name;
    like($template, qr/\Q$token\E/, "$name audit state is displayed in the diagnostics");
    like($strings, qr/^\Q$token\E\s*\n\s*EN\s+.+\n\s*DE\s+.+/m,
        "$name audit state has English and German text");
}
ok($template =~ /audit_is_pending/ && $template =~ /audit_is_failed/,
    'audit state branches use explicit flags supported by Lyrion templates');
done_testing();
