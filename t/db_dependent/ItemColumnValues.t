#!/usr/bin/perl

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

use Modern::Perl;

use Test::More tests => 2;
use Test::MockModule;
use Test::MockObject;

use CGI;
use Mojo::JSON qw(from_json);

use Koha::Database;

use t::lib::Mocks::INNReach;
use t::lib::TestBuilder;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

# Links items.$column to $category in the default framework, as the MARC frameworks do
sub link_column {
    my ( $column, $category ) = @_;
    $schema->resultset('MarcSubfieldStructure')
        ->search( { frameworkcode    => q{}, kohafield => "items.$column" } )
        ->update( { authorised_value => $category } );
}

sub new_plugin {
    return t::lib::Mocks::INNReach->new(
        {
            library  => $builder->build_object( { class => 'Koha::Libraries' } ),
            category => $builder->build_object( { class => 'Koha::Patron::Categories' } ),
            itemtype => $builder->build_object( { class => 'Koha::ItemTypes' } ),
        }
    );
}

subtest 'item_column_values() tests' => sub {

    plan tests => 7;

    $schema->storage->txn_begin;

    my $plugin = new_plugin();

    my $ccode = $builder->build_object( { class => 'Koha::AuthorisedValueCategories' } );
    my $av    = $builder->build_object(
        { class => 'Koha::AuthorisedValues', value => { category => $ccode->category_name, lib => 'Test collection' } }
    );
    link_column( 'ccode', $ccode->category_name );

    my $withdrawn = $builder->build_object( { class => 'Koha::AuthorisedValueCategories' } );
    $builder->build_object(
        {
            class => 'Koha::AuthorisedValues',
            value => { category => $withdrawn->category_name, authorised_value => '1', lib => 'Withdrawn' }
        }
    );
    link_column( 'withdrawn', $withdrawn->category_name );

    my $empty = $builder->build_object( { class => 'Koha::AuthorisedValueCategories' } );
    link_column( 'stack', $empty->category_name );

    link_column( 'homebranch', 'branches' );
    link_column( 'itype',      'itemtypes' );

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $values = $plugin->item_column_values;

    is_deeply(
        [ grep { $_->{value} eq $av->authorised_value } @{ $values->{ccode} } ],
        [ { value => $av->authorised_value, label => 'Test collection' } ],
        'Authorised values of the linked category are offered'
    );
    ok( !grep( { $_->{value} eq '0' } @{ $values->{ccode} } ), 'No 0 for a text column' );
    is_deeply(
        $values->{withdrawn}, [ { value => '0', label => 'None' }, { value => '1', label => 'Withdrawn' } ],
        'A status column also offers 0'
    );
    ok( !exists $values->{stack}, 'A column linked to an empty category is left out' );
    ok( ( grep { $_->{value} eq $library->branchcode } @{ $values->{homebranch} } ), 'Libraries are offered' );
    ok( ( grep { $_->{value} eq $itemtype->itemtype } @{ $values->{itype} } ),       'Item types are offered' );
    ok( !exists $values->{barcode}, 'Columns not linked to a list are left out' );

    $schema->storage->txn_rollback;
};

subtest 'configure() passes the values as JSON' => sub {

    plan tests => 2;

    $schema->storage->txn_begin;

    my $plugin = new_plugin();

    my $ccode = $builder->build_object( { class => 'Koha::AuthorisedValueCategories' } );
    $builder->build_object(
        { class => 'Koha::AuthorisedValues', value => { category => $ccode->category_name, lib => '</script>x' } } );
    link_column( 'ccode', $ccode->category_name );

    my %template_params;
    my $template = Test::MockObject->new;
    $template->mock( 'param',  sub { my ( $self, %p ) = @_; %template_params = ( %template_params, %p ) } );
    $template->mock( 'output', sub { q{} } );
    my $plugin_module = Test::MockModule->new('Koha::Plugin::Com::Theke::INNReach');
    $plugin_module->mock( 'get_template', sub { $template } );
    $plugin_module->mock( 'output_html',  sub { } );

    $plugin->{cgi} = CGI->new( {} );
    $plugin->configure;

    my $json = $template_params{item_column_values};
    unlike( $json, qr{</}, "The JSON can't close the script element it is in" );
    ok(
        ( grep { $_->{label} eq '</script>x' } @{ from_json($json)->{ccode} } ),
        'And still decodes to the same values'
    );

    $schema->storage->txn_rollback;
};
