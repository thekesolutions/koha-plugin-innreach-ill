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

use Test::More tests => 3;
use Test::MockModule;
use Test::Mojo;

use File::Spec;

use C4::Templates;

use Koha::Cache::Memory::Lite;
use Koha::Database;

use t::lib::Mocks;
use t::lib::TestBuilder;
use t::lib::Mocks::INNReach;

t::lib::Mocks::mock_preference( 'RESTBasicAuth', 1 );

# Start the REST app first: it loads every plugin on the plugin path, and some
# (e.g. RapidoILL) open a new database connection when loaded. A schema or
# TestBuilder taken before that would hold the old connection, and the rows it
# creates inside the test transaction would be invisible to Koha::Objects.
my $t = Test::Mojo->new('Koha::REST::V1');

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

my $ill_reqs_class = 'Koha::ILL::Requests';

# get_template_and_user handles the session, which ends the test transaction.
# The plugin's template path is relative when the plugin is loaded through a
# relative PERL5LIB entry (e.g. '.'), so make it absolute like in production.
my $auth_mock = Test::MockModule->new('C4::Auth');
$auth_mock->mock(
    'get_template_and_user',
    sub {
        my ($params) = @_;
        my $template_name = File::Spec->rel2abs( $params->{template_name} );
        return ( C4::Templates::gettemplate( $template_name, 'intranet', $params->{query} ), undef, undef );
    }
);

subtest 'get_print_slip() tests' => sub {

    plan tests => 15;

    $schema->storage->txn_begin;

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    t::lib::Mocks::INNReach->new( { library => $library, category => $category, itemtype => $itemtype } );

    my $password = 'thePassword123';
    my $user     = $builder->build_object( { class => 'Koha::Patrons', value => { flags => 1 } } );
    $user->set_password( { password => $password, skip_validation => 1 } );
    my $userid = $user->userid;

    my $patron = $builder->build_object( { class => 'Koha::Patrons', value => { lang => 'default' } } );
    my $item   = $builder->build_sample_item;
    my $req    = $builder->build_object(
        {
            class => $ill_reqs_class,
            value => {
                backend           => 'INNReach',
                status            => 'O_ITEM_REQUESTED',
                biblio_id         => $item->biblionumber,
                deleted_biblio_id => undef,
                completed         => undef,
                medium            => undef,
                orderid           => undef,
                borrowernumber    => $patron->id,
                branchcode        => $library->branchcode,
            }
        }
    );
    Koha::Plugin::Com::Theke::INNReach->new->add_or_update_attributes(
        {
            request    => $req,
            attributes => { centralCode => 'd2ir', trackingId => 'T123', itemId => $item->id, title => 'The title' }
        }
    );

    my $add_letter = sub {
        my ( $module, $code, $content ) = @_;
        return $builder->build_object(
            {
                class => 'Koha::Notice::Templates',
                value => {
                    module                 => $module,
                    code                   => $code,
                    branchcode             => q{},
                    message_transport_type => 'print',
                    lang                   => 'default',
                    is_html                => 1,
                    title                  => "$code title",
                    content                => $content,
                }
            }
        );
    };

    my $slip = sub {
        my ($code) = @_;
        return $t->get_ok(
            "//$userid:$password\@/api/v1/contrib/innreach/koha/ill_requests/" . $req->id . "/print_slips/$code" )
            ->status_is(200)
            ->tx->res->body;
    };

    # The ILL request is available as an object, and its attributes and the other tables too
    my $template = join ' ',
        'req=[% illrequest.id %]',
        'status=[% illrequest.status %]',
        'patron=[% illrequest.patron.borrowernumber %]',
        'tracking=[% illrequestattributes.trackingId %]',
        'title=[% ill_bib_title %]',
        'item=[% item.itemnumber %]';
    my $expected = join ' ',
        'req=' . $req->id,
        'status=O_ITEM_REQUESTED',
        'patron=' . $patron->id,
        'tracking=T123',
        'title=The title',
        'item=' . $item->id;

    $add_letter->( 'ill', 'INNREACH_TEST_ILL', $template );
    like( $slip->('INNREACH_TEST_ILL'), qr/\Q$expected\E/, 'Slip from the ill module' );

    $add_letter->( 'circulation', 'INNREACH_TEST_CIRC', $template );
    like( $slip->('INNREACH_TEST_CIRC'), qr/\Q$expected\E/, 'Slip from the circulation module still works' );

    $add_letter->( 'ill',         'INNREACH_TEST_BOTH', 'from ill' );
    $add_letter->( 'circulation', 'INNREACH_TEST_BOTH', 'from circulation' );
    like( $slip->('INNREACH_TEST_BOTH'), qr/from ill/, 'The ill module is preferred' );

    # Old-style placeholders
    $add_letter->( 'ill', 'INNREACH_TEST_OLD', 'old=<<illrequests.status>>' );
    like( $slip->('INNREACH_TEST_OLD'), qr/old=O_ITEM_REQUESTED/, 'Old-style illrequests placeholders work' );

    like( $slip->('INNREACH_TEST_MISSING'), qr/No slip template found/, 'Missing letter' );

    $schema->storage->txn_rollback;
};

subtest 'get_print_slip() reprints the hold slip of a filled hold' => sub {

    plan tests => 3;

    $schema->storage->txn_begin;

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $plugin = t::lib::Mocks::INNReach->new( { library => $library, category => $category, itemtype => $itemtype } );
    Koha::Cache::Memory::Lite->flush();

    my $password = 'thePassword123';
    my $user     = $builder->build_object( { class => 'Koha::Patrons', value => { flags => 1 } } );
    $user->set_password( { password => $password, skip_validation => 1 } );
    my $userid = $user->userid;

    my $agency = $builder->build_object( { class => 'Koha::Patrons', value => { lang => 'default' } } );
    my $item   = $builder->build_sample_item;

    # The hold was filled when the item was shipped
    my $hold = $builder->build_object(
        {
            class => 'Koha::Old::Holds',
            value => {
                borrowernumber => $agency->id,
                biblionumber   => $item->biblionumber,
                itemnumber     => $item->id,
                branchcode     => $library->branchcode,
                found          => 'F',
                waitingdate    => '2026-11-02',
                reservenotes   => 'Placed by ILL',
            }
        }
    );
    my $req = $builder->build_object(
        {
            class => $ill_reqs_class,
            value => {
                backend           => 'INNReach',
                status            => 'O_ITEM_SHIPPED',
                biblio_id         => $item->biblionumber,
                deleted_biblio_id => undef,
                completed         => undef,
                medium            => undef,
                orderid           => undef,
                borrowernumber    => $agency->id,
                branchcode        => $library->branchcode,
            }
        }
    );
    $plugin->add_or_update_attributes(
        {
            request    => $req,
            attributes => { centralCode => 'd2ir', trackingId => 'T456', itemId => $item->id, hold_id => $hold->id }
        }
    );

    # A HOLD_SLIP for the library, like Koha's: circulation module, email transport
    $builder->build_object(
        {
            class => 'Koha::Notice::Templates',
            value => {
                module                 => 'circulation',
                code                   => 'HOLD_SLIP',
                branchcode             => $library->branchcode,
                message_transport_type => 'email',
                lang                   => 'default',
                is_html                => 1,
                content                => join(
                    ' ',
                    'hold=[% hold.reserve_id %]',
                    'notes=[% reserve.reservenotes %]',
                    'old=<<reserves.reserve_id>>',
                    'branch=[% branch.branchcode %]',
                    'item=[% item.barcode %]',
                    'tracking=[% plugin_content.innreach.trackingId %]'
                ),
            }
        }
    );

    my $body =
        $t->get_ok(
        "//$userid:$password\@/api/v1/contrib/innreach/koha/ill_requests/" . $req->id . '/print_slips/HOLD_SLIP' )
        ->status_is(200)
        ->tx->res->body;

    my $expected = join ' ',
        'hold=' . $hold->id,
        'notes=Placed by ILL',
        'old=' . $hold->id,
        'branch=' . $library->branchcode,
        'item=' . $item->barcode,
        'tracking=T456';
    like( $body, qr/\Q$expected\E/, 'The filled hold, its item and the ILL data are available' );

    $schema->storage->txn_rollback;
};

subtest "'Print hold slip' action tests" => sub {

    plan tests => 6;

    $schema->storage->txn_begin;

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $plugin = t::lib::Mocks::INNReach->new( { library => $library, category => $category, itemtype => $itemtype } );

    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my $req    = $builder->build_object(
        {
            class => $ill_reqs_class,
            value => {
                backend           => 'INNReach',
                status            => 'O_ITEM_REQUESTED',
                biblio_id         => undef,
                deleted_biblio_id => undef,
                completed         => undef,
                medium            => undef,
                orderid           => undef,
                borrowernumber    => $patron->id,
                branchcode        => $patron->branchcode,
            }
        }
    );

    my $offered = sub {
        my ($status) = @_;
        $req->status($status)->store;
        return scalar grep { $_->{method} eq 'print_hold_slip' } @{ $req->available_actions };
    };

    is( $offered->('O_ITEM_SHIPPED'),    1, 'Offered once the item is shipped' );
    is( $offered->('O_ITEM_IN_TRANSIT'), 1, 'Offered while the item comes back' );
    is( $offered->('O_ITEM_REQUESTED'),  0, 'Not offered before shipping (Koha prints the slip)' );

    my $result = $req->custom_capability( 'print_hold_slip', { illrequest_id => $req->id } );
    is( $result->{value}->{has_hold}, 0, 'No hold linked' );

    $plugin->add_or_update_attributes( { request => $req, attributes => { hold_id => 123 } } );
    $result = $req->custom_capability( 'print_hold_slip', { illrequest_id => $req->id } );
    is_deeply(
        $result->{value},
        {
            has_hold => 1,
            slip_url => '/api/v1/contrib/innreach/koha/ill_requests/' . $req->id . '/print_slips/HOLD_SLIP'
        },
        'The slip to print'
    );
    like( $result->{template}, qr{intra-includes/print_hold_slip\.inc$}, 'Shown with its template' );

    $schema->storage->txn_rollback;
};
