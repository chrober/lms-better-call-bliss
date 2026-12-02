use strict;
use warnings;
use utf8;
use FindBin;
use Test::More;

eval { require Template; 1 }
    or plan skip_all => 'Template Toolkit is required to render the guidance summary';
plan tests => 4;

my $base = "$FindBin::Bin/../BetterCallBliss";
open my $template_file, '<:encoding(UTF-8)', "$base/HTML/EN/plugins/BetterCallBliss/index.html" or die $!;
my $source = do { local $/; <$template_file> };
my ($fragment) = $source =~ /(\[% IF bettercallbliss_job\.guidance_stats\.total %\].*?)\s*\[% IF bettercallbliss_job\.guidance_stats\.album_playcount/s;
die 'Could not locate guidance summary' unless defined $fragment;
$fragment .= '[% END %]';

my $tt = Template->new({ FILTERS => { string => [ sub {
    return sub { 'Optional guidance applied to additions:' };
}, 1 ] } }) or die Template->error();
my $rendered = '';
ok($tt->process(\$fragment, { bettercallbliss_job => {
    guidance_stats => { total => 63 },
    guidance_summary_lines => [
        'ListenBrainz: 7/63 (similar tracks: 0; similar artists: 7).',
        'No optional adjustment: 56/63 additions.',
        '<untrusted>',
    ],
} }, \$rendered), 'guidance summary template renders') or diag($tt->error);
like($rendered, qr/ListenBrainz: 7\/63.*No optional adjustment: 56\/63/s,
    'rendered summary shows supported and unguided additions together');
unlike($rendered, qr/Last\.fm|play-count|<untrusted>/,
    'disabled providers are absent and dynamic text is escaped');
like($rendered, qr/&lt;untrusted&gt;/, 'summary text is HTML-escaped');
