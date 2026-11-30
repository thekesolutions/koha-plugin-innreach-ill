#!/usr/bin/env perl

# This file is part of the INNReach plugin
#
# The INNReach plugin is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# The INNReach plugin is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with The INNReach plugin; if not, see <http://www.gnu.org/licenses>.

# The configuration form (configure_gui.tt) reads and writes the YAML in the
# browser, with Koha's js-yaml. These tests run its YAML helpers with node and
# check they agree with YAML::XS, which the plugin uses to read the configuration.

use Modern::Perl;

use Test::More tests => 3;
use Test::NoWarnings;

use File::Basename qw(dirname);
use File::Spec;
use File::Temp qw(tempdir);
use JSON::PP;
use YAML::XS;

my $root     = File::Spec->catdir( dirname(__FILE__), '..' );
my $template = File::Spec->catfile( $root, qw(Koha Plugin Com Theke INNReach configure_gui.tt) );
my $jsyaml   = File::Spec->catfile(
    $ENV{KOHA_HOME} // '/kohadevbox/koha',
    qw(koha-tmpl intranet-tmpl lib linters js-yaml.min.js)
);
my ($node) = grep { -x $_ } map { File::Spec->catfile( $_, 'node' ) } File::Spec->path;

subtest 'configuration form YAML helpers agree with YAML::XS' => sub {

    plan skip_all => 'node not found'               unless $node;
    plan skip_all => "js-yaml not found at $jsyaml" unless -f $jsyaml;

    plan tests => 14;

    my $source = <<'EOF';
---
d2ir:
  api_base_url: https://rssandbox-api.iii.com
  localServerCode: koha1
  mainAgency: code2
  require_patron_auth: true
  partners_library_id: ILL
  default_location:
  default_hold_note: ~
  default_checkin_note: "true"
  default_notforloan: -1
  max_debt_blocks_holds: 1.50
  default_retry_delay: !!int 120
  library_to_location:
    CPL:
      location: code1
      description: Library 1
  local_to_central_itype:
    BK: 200
    'NO': 201
  central_to_local_itype:
    201: D2IR_CF
    200: D2IR_BK
  no_barcode_central_itypes:
    - 201
    - 202
  contribution:
    enabled: false
    included_items:
      ccode: [ a, b, c ]
      biblionumber: 007
    excluded_items:
      - itemlost: 1
      - withdrawn: 1
559409814110000041:
  localServerCode: 559409814110000041
01234:
  mainAgency: 007
02468:
  contribution:
    excluded_items:
      "-or":
        itemlost: 1
        withdrawn: [ 1, 2 ]
EOF

    my $result = run_helpers($source);

    my $expected = load_xs($source);
    is_deeply( $result->{loaded}, $expected, 'Form reads the YAML like YAML::XS' );
    is(
        $result->{loaded}->{559409814110000041}->{localServerCode}, '559409814110000041',
        'Big numbers are not rounded'
    );
    ok( exists $result->{loaded}->{'01234'}, 'Leading zeros are not read as octal' );
    is_deeply(
        $result->{keys}, [ 'd2ir', '559409814110000041', '01234', '02468' ],
        'Central servers are listed in the source order'
    );

    is( $result->{indent}, 2, 'Indentation width detected' );

    my $yaml = $result->{yaml};
    is_deeply( load_xs($yaml), $expected, 'YAML::XS reads the form output back unchanged' );
    like( $yaml, qr/^559409814110000041:$/m,            'Big numeric central server code is not quoted' );
    like( $yaml, qr/^01234:$/m,                         'Central server code with leading zeros is not quoted' );
    like( $yaml, qr/^  mainAgency: 007$/m,              'Leading zeros kept in values' );
    like( $yaml, qr/^    NO: 201$/m,                    'Keys YAML 1.1 reads as booleans are not quoted' );
    like( $yaml, qr/^  default_checkin_note: "true"$/m, 'String "true" stays quoted' );
    like( $yaml, qr/^  default_notforloan: -1$/m,       'Negative numbers are written plain' );
    like( $yaml, qr/^      "-or":$/m,                   'Operator keys are quoted' );
    is_deeply(
        [ $yaml =~ /^([^\s:][^:\n]*):$/mg ], [ 'd2ir', '559409814110000041', '01234', '02468' ],
        'Central servers are written in the source order'
    );
};

subtest 'configuration form keeps the indentation width' => sub {

    plan skip_all => 'node not found'               unless $node;
    plan skip_all => "js-yaml not found at $jsyaml" unless -f $jsyaml;

    plan tests => 4;

    # Indented with 4 spaces, as in some production configurations
    my $source = <<'EOF';
---
d2ir:
    localServerCode: koha1
    no_barcode_central_itypes:
        - 201
    contribution:
        included_items:
            ccode: [ a, b ]
        excluded_items:
            "-or":
                itemlost: [ 1, 2 ]
                withdrawn: 1
    rules:
        - itemlost: 1
          withdrawn: 1
EOF

    my $result = run_helpers($source);
    is( $result->{indent}, 4, 'Indentation width detected' );
    is_deeply( load_xs( $result->{yaml} ), load_xs($source), 'YAML::XS reads the form output back unchanged' );
    is( $result->{yaml}, <<'EOF', 'Written with the same indentation' );
---
d2ir:
    localServerCode: koha1
    no_barcode_central_itypes:
        - 201
    contribution:
        included_items:
            ccode:
                - a
                - b
        excluded_items:
            "-or":
                itemlost:
                    - 1
                    - 2
                withdrawn: 1
    rules:
        - itemlost: 1
          withdrawn: 1
EOF

    is( run_helpers("---\nd2ir: {}\n")->{indent}, 2, 'Defaults to 2 spaces' );
};

sub load_xs {
    my ($yaml) = @_;
    local $YAML::XS::Boolean = 'JSON::PP';
    return YAML::XS::Load($yaml);
}

sub run_helpers {
    my ($source) = @_;

    open my $tt_fh, '<:encoding(UTF-8)', $template or die "Cannot read $template: $!";
    my $tt = do { local $/; <$tt_fh> };
    close $tt_fh;

    my ($helpers) = $tt =~ m{// BEGIN yaml helpers[^\n]*\n(.*?)// END yaml helpers}s
        or die "YAML helpers block not found in $template";

    my $dir = tempdir( CLEANUP => 1 );
    my %file;
    for my $name (qw(helpers.js source.yml runner.js)) {
        $file{$name} = File::Spec->catfile( $dir, $name );
    }

    write_file( $file{'helpers.js'}, $helpers );
    write_file( $file{'source.yml'}, $source );
    write_file( $file{'runner.js'},  <<'EOF' );
const fs = require('fs');
const [ jsyaml_path, helpers_path, source_path ] = process.argv.slice(2);
global.jsyaml = require(jsyaml_path);
const helpers = new Function(
    fs.readFileSync(helpers_path, 'utf8') + '; return { load_yaml, top_level_keys, to_yaml, detect_indent };'
)();
const source = fs.readFileSync(source_path, 'utf8');
const loaded = helpers.load_yaml(source);
const keys   = helpers.top_level_keys(source, loaded);
const indent = helpers.detect_indent(source);
process.stdout.write( JSON.stringify({ loaded: loaded, keys: keys, indent: indent, yaml: helpers.to_yaml(loaded, keys, indent) }) );
EOF

    open my $out_fh, '-|', $node, $file{'runner.js'}, File::Spec->rel2abs($jsyaml), $file{'helpers.js'},
        $file{'source.yml'}
        or die "Cannot run node: $!";
    my $output = do { local $/; <$out_fh> };
    close $out_fh or die "node failed (exit status $?)";

    return JSON::PP->new->utf8->decode($output);
}

sub write_file {
    my ( $path, $content ) = @_;
    open my $fh, '>:encoding(UTF-8)', $path or die "Cannot write $path: $!";
    print {$fh} $content;
    close $fh;
    return;
}
