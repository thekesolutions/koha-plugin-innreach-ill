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

use Test::More tests => 4;

use C4::Circulation qw(TransferSlip);
use Koha::Cache::Memory::Lite;
use Koha::Database;

use t::lib::Mocks;
use t::lib::TestBuilder;
use t::lib::Mocks::INNReach;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

my $ill_reqs_class =
    C4::Context->preference('Version') ge '24.050000'
    ? 'Koha::ILL::Requests'
    : 'Koha::Illrequests';

sub setup_plugin {
    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $plugin = t::lib::Mocks::INNReach->new( { library => $library, category => $category, itemtype => $itemtype } );
    Koha::Cache::Memory::Lite->flush();

    return ( $plugin, $library );
}

sub build_request {
    my ( $plugin, $status, $attributes, $updated ) = @_;

    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my $req    = $builder->build_object(
        {
            class => $ill_reqs_class,
            value => {
                backend           => 'INNReach',
                status            => $status,
                biblio_id         => undef,
                deleted_biblio_id => undef,
                completed         => undef,
                medium            => undef,
                orderid           => undef,
                borrowernumber    => $patron->id,
                branchcode        => $patron->branchcode,
                updated           => $updated // '2026-01-01 10:00:00',
            }
        }
    );
    $plugin->add_or_update_attributes(
        { request => $req, attributes => { centralCode => 'd2ir', trackingId => "T$status", %{$attributes} } } );

    return $req;
}

subtest 'get_patron_id_from_agency() tests' => sub {

    plan tests => 3;

    $schema->storage->txn_begin;

    my ($plugin) = setup_plugin();

    my $agency           = $builder->build_object( { class => 'Koha::Patrons' } );
    my $agency_to_patron = $plugin->get_qualified_table_name('agency_to_patron');
    C4::Context->dbh->do(
        "INSERT INTO $agency_to_patron (central_server, local_server, agency_id, patron_id) VALUES ('d2ir', 'test1', 'ag1', ?)",
        undef, $agency->id
    );

    is(
        $plugin->get_patron_id_from_agency( { central_server => 'd2ir', agency_id => 'ag1' } ),
        $agency->id, 'The agency patron is found'
    );
    is(
        $plugin->get_patron_id_from_agency( { central_server => 'other', agency_id => 'ag1' } ),
        undef, 'Only for its central server'
    );

    # Agency codes can come from central: one with a quote must not break the query
    is(
        $plugin->get_patron_id_from_agency( { central_server => 'd2ir', agency_id => q{ag1' OR '1'='1} } ),
        undef, 'A quote in the agency code is just part of the value'
    );

    $schema->storage->txn_rollback;
};

subtest 'notices_content() TRANSFERSLIP on the borrowing site' => sub {

    plan tests => 7;

    $schema->storage->txn_begin;

    my ( $plugin, $library ) = setup_plugin();

    my $item = $builder->build_sample_item;
    my $req  = build_request( $plugin, 'B_ITEM_RECEIVED', { itemBarcode => $item->barcode, itemAgencyCode => 'ag1' } );

    # The owning library is a known agency
    my $agency = $builder->build_object( { class => 'Koha::Patrons', value => { surname => 'Owning Library' } } );
    my $agency_to_patron = $plugin->get_qualified_table_name('agency_to_patron');
    C4::Context->dbh->do(
        "INSERT INTO $agency_to_patron (central_server, local_server, agency_id, patron_id) VALUES ('d2ir', 'test1', 'ag1', ?)",
        undef, $agency->id
    );

    my $content =
        $plugin->notices_content( { letter_code => 'TRANSFERSLIP', tables => { items => $item->unblessed } } );
    is( $content->{ill_request}->id, $req->id,           'ILL request found by the virtual item barcode' );
    is( $content->{trackingId},      'TB_ITEM_RECEIVED', 'Request attributes included' );
    is( $content->{itemAgencyCode},  'ag1',              'Owning agency code included' );
    is( $content->{item_agency}->id, $agency->id,        'Owning agency patron included' );

    is_deeply(
        $plugin->notices_content( { letter_code => 'TRANSFERSLIP', tables => { items => $item->id } } )->{trackingId},
        'TB_ITEM_RECEIVED', 'Item passed as an id'
    );

    $req->status('B_ITEM_CHECKED_IN')->store;
    is_deeply(
        $plugin->notices_content( { letter_code => 'TRANSFERSLIP', tables => { items => $item->unblessed } } ),
        {}, 'Finished request ignored'
    );

    # Printed through Koha, as when the patron returns the item
    $req->status('B_ITEM_RECEIVED')->store;
    $builder->build_object(
        {
            class => 'Koha::Notice::Templates',
            value => {
                module                 => 'circulation',
                code                   => 'TRANSFERSLIP',
                branchcode             => $library->branchcode,
                message_transport_type => 'email',                # what TransferSlip asks for
                lang                   => 'default',
                is_html                => 1,
                content                => 'Return to [% plugin_content.innreach.item_agency.surname %]'
                    . ' (tracking [% plugin_content.innreach.trackingId %])',
            }
        }
    );
    my $slip = TransferSlip( $library->branchcode, $item->id, undef, $library->branchcode );
    is(
        $slip->{content}, 'Return to Owning Library (tracking TB_ITEM_RECEIVED)',
        'TRANSFERSLIP letter can use the ILL data'
    );

    $schema->storage->txn_rollback;
};

subtest 'notices_content() TRANSFERSLIP on the owning site' => sub {

    plan tests => 3;

    $schema->storage->txn_begin;

    my ($plugin) = setup_plugin();

    my $item = $builder->build_sample_item;

    # An older, finished request for the same item
    build_request( $plugin, 'O_ITEM_CHECKED_IN', { itemId => $item->id }, '2026-01-02 10:00:00' );
    my $active = build_request( $plugin, 'O_ITEM_IN_TRANSIT', { itemId => $item->id }, '2026-01-01 10:00:00' );

    my $content =
        $plugin->notices_content( { letter_code => 'TRANSFERSLIP', tables => { items => $item->unblessed } } );
    is( $content->{ill_request}->id, $active->id, 'Active request found by the item id' );

    $active->status('O_ITEM_CHECKED_IN')->store;
    is_deeply(
        $plugin->notices_content( { letter_code => 'TRANSFERSLIP', tables => { items => $item->unblessed } } ),
        {}, 'Only finished requests: nothing returned'
    );

    my $other = $builder->build_sample_item;
    is_deeply(
        $plugin->notices_content( { letter_code => 'TRANSFERSLIP', tables => { items => $other->unblessed } } ),
        {}, 'Item without ILL requests: nothing returned'
    );

    $schema->storage->txn_rollback;
};

subtest 'notices_content() HOLD letters' => sub {

    plan tests => 3;

    $schema->storage->txn_begin;

    my ($plugin) = setup_plugin();

    my $hold = $builder->build_object( { class => 'Koha::Holds' } );
    my $req  = build_request(
        $plugin, 'O_ITEM_REQUESTED',
        { hold_id => $hold->id, pickupLocation => 'loc1', patronName => 'A patron' }
    );

    my $content =
        $plugin->notices_content( { letter_code => 'HOLD_SLIP', tables => { reserves => $hold->unblessed } } );
    is( $content->{ill_request}->id, $req->id,   'ILL request found by the hold' );
    is( $content->{pickupLocation},  'loc1',     'Attributes included' );
    is( $content->{patronName},      'A patron', 'Attributes included' );

    $schema->storage->txn_rollback;
};
