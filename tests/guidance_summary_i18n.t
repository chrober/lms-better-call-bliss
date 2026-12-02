use strict;
use warnings;
use utf8;
use FindBin;
use Test::More;

my $path = "$FindBin::Bin/../BetterCallBliss/strings.txt";
open my $file, '<:encoding(UTF-8)', $path or die "Cannot read $path: $!";
my $contents = do { local $/; <$file> };
for my $case (
    [LASTFM => [7, 63, 2, 5]], [LISTENBRAINZ => [7, 63, 2, 5]],
    [PLAYCOUNT => [4, 63]], [LAST_PLAYED => [4, 63]],
    [LIBRARY_AGE => [4, 63]], [OTHER => [4, 63]], [NONE => [56, 63]],
) {
    my ($kind, $expected) = @$case;
    my ($en, $de) = $contents =~ /^PLUGIN_BETTERCALLBLISS_GUIDANCE_LINE_\Q$kind\E\n\tEN\t([^\n]+)\n\tDE\t([^\n]+)/m;
    ok(defined($en) && defined($de), "$kind summary has English and German translations");
    for my $entry ([EN => $en], [DE => $de]) {
        my ($language, $format) = @$entry;
        my $rendered = sprintf($format, @$expected);
        my @numbers = $rendered =~ /\b(\d+)\b/g;
        is_deeply(\@numbers, $expected,
            "$language $kind summary keeps all guidance counts in order");
    }
}
done_testing;
