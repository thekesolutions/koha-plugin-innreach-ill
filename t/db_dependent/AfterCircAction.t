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

use Test::More tests => 1;
use Test::Warn;

use C4::Circulation qw(AddReturn);
use Koha::Cache::Memory::Lite;
use Koha::Checkouts;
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

subtest 'after_circ_action() checkin of a shipped item' => sub {

    plan tests => 11;

    $schema->storage->txn_begin;

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    my $plugin = t::lib::Mocks::INNReach->new( { library => $library, category => $category, itemtype => $itemtype } );
    Koha::Cache::Memory::Lite->flush();

    t::lib::Mocks::mock_userenv( { branchcode => $library->branchcode } );

    # Lends an item: checked out to the agency patron, as item_shipped does
    my $lend = sub {
        my ( $status, $home_library ) = @_;

        my $agency_patron =
            $builder->build_object( { class => 'Koha::Patrons', value => { branchcode => $library->branchcode } } );
        my $item = $builder->build_sample_item( { library => $library->branchcode } );
        $item->homebranch( $home_library->branchcode )->store if $home_library;
        my $req = $builder->build_object(
            {
                class => $ill_reqs_class,
                value => {
                    backend           => 'INNReach',
                    status            => $status,
                    biblio_id         => $item->biblionumber,
                    deleted_biblio_id => undef,
                    completed         => undef,
                    medium            => undef,
                    orderid           => undef,
                    due_date          => undef,
                    borrowernumber    => $agency_patron->id,
                    branchcode        => $library->branchcode,
                }
            }
        );
        my $checkout = $plugin->add_issue(
            { patron => $agency_patron, barcode => $item->barcode, date_due => '2099-01-15 23:59:00' } );
        $plugin->add_or_update_attributes(
            {
                request    => $req,
                attributes => { centralCode => 'd2ir', itemId => $item->id, checkout_id => $checkout->id }
            }
        );

        return ( $req, $item, $checkout );
    };

    my ( $req, $item, $checkout ) = $lend->('O_ITEM_SHIPPED');

    warning_like { AddReturn( $item->barcode, $library->branchcode ) }
    qr/checked in while shipped for ILL request/,
        'Mistaken checkin is logged';

    my $new_checkout = Koha::Checkouts->find( { itemnumber => $item->id } );
    ok( $new_checkout, 'Item checked out again' );
    isnt( $new_checkout->id, $checkout->id, 'It is a new checkout' );
    is( $new_checkout->borrowernumber, $req->borrowernumber,  'Checked out to the ILL request patron' );
    is( $new_checkout->date_due,       '2099-01-15 23:59:00', 'The original due date is kept' );
    is(
        $req->extended_attributes->find( { type => 'checkout_id' } )->value, $new_checkout->id,
        'checkout_id attribute updated'
    );
    is( $req->get_from_storage->status, 'O_ITEM_SHIPPED', 'Request status unchanged' );

    # Checked in away from its home library: the checkin sends it home (AutomaticItemReturn),
    # but it is checked out again, so the checkin must not offer that transfer any more
    t::lib::Mocks::mock_preference( 'AutomaticItemReturn', 1 );
    my $home = $builder->build_object( { class => 'Koha::Libraries' } );
    ( $req, $item ) = $lend->( 'O_ITEM_SHIPPED', $home );
    my $checkin;
    warning_like { ( undef, undef, undef, undef, $checkin ) = AddReturn( $item->barcode, $library->branchcode ) }
    qr/checked in while shipped for ILL request/,
        'Mistaken checkin away from home is logged';
SKIP: {
        skip 'Koha::Checkin needs Koha 26.11', 1 unless ref $checkin;
        is( $checkin->get_from_storage->transfer_id, undef, 'The checkin has no transfer to confirm' );
    }

    # Other statuses are not affected
    ( $req, $item ) = $lend->('O_ITEM_RECEIVED_DESTINATION');
    AddReturn( $item->barcode, $library->branchcode );
    is( Koha::Checkouts->find( { itemnumber => $item->id } ), undef,   'Item received by the borrower is checked in' );
    is( $req->get_from_storage->status, 'O_ITEM_RECEIVED_DESTINATION', 'Request status unchanged' );

    $schema->storage->txn_rollback;
};
