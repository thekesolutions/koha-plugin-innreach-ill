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
use Test::MockModule;
use Test::Exception;
use Test::Warn;
use Test::MockObject;

use HTTP::Response;

use Koha::Database;

use t::lib::Mocks;
use t::lib::TestBuilder;
use t::lib::Mocks::INNReach;

# INN-Reach specific
use Koha::Plugin::Com::Theke::INNReach;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
my $plugin  = Koha::Plugin::Com::Theke::INNReach->new;

my $ill_reqs_class;
if ( C4::Context->preference('Version') ge '24.050000' ) {
    $ill_reqs_class = "Koha::ILL::Requests";
} else {
    $ill_reqs_class = "Koha::Illrequests";
}

t::lib::Mocks::mock_preference( 'SearchEngine', 'Zebra' );

subtest 'new() tests' => sub {

    plan tests => 1;

    my $p = Koha::Plugin::Com::Theke::INNReach->new;
    my $c = $p->borrowing_commands;

    isa_ok( $c, 'INNReach::Commands::BorrowingSite', 'borrowing_commands returns correct object type' );
};

subtest 'item_in_transit() tests' => sub {

    plan tests => 2;

    $schema->storage->txn_begin;

    my $p = Koha::Plugin::Com::Theke::INNReach->new;
    my $c = $p->borrowing_commands;

    my $patron    = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item      = $builder->build_sample_item();
    my $biblio_id = $item->biblionumber;

    my $r = $builder->build_object(
        {
            class => $ill_reqs_class,
            value => {
                backend           => 'INNReach',
                status            => 'POTATO',
                biblio_id         => $item->biblionumber,
                deleted_biblio_id => undef,
                completed         => undef,
                medium            => undef,
                orderid           => undef,
                borrowernumber    => $patron->id,
                branchcode        => $patron->branchcode,
            }
        }
    );

    my $trackingId  = "123456789";
    my $centralCode = "d2ir";

    $plugin->add_or_update_attributes(
        {
            request    => $r,
            attributes => {
                centralCode => $centralCode,
                itemBarcode => $item->barcode,
                trackingId  => $trackingId,
            }
        }
    );

    throws_ok { $c->item_in_transit($r) }
    'INNReach::Ill::InconsistentStatus',
        'Only ^B.* statuses can be passed to item_in_transit';

    my $indexer_mock = Test::MockModule->new('Koha::SearchEngine::Zebra::Indexer');
    $indexer_mock->mock(
        'index_records',
        sub { my ( $self, $biblio_id ) = @_; warn "index_records called with $biblio_id"; }
    );

    $r->status('B_ITEM_RECEIVED')->store();

    warnings_exist { $c->item_in_transit($r); }
    qr/^index_records called with $biblio_id/,
        'Reindexing triggered';

    $schema->storage->txn_rollback;
};

subtest 'return_uncirculated() tests' => sub {

    plan tests => 9;

    $schema->storage->txn_begin;

    my $c = $plugin->borrowing_commands;

    my $patron    = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item      = $builder->build_sample_item();
    my $biblio_id = $item->biblionumber;
    my $hold      = $builder->build_object(
        {
            class => 'Koha::Holds',
            value => {
                biblionumber   => $biblio_id,
                itemnumber     => $item->id,
                borrowernumber => $patron->id,
                found          => 'W',
            }
        }
    );

    my $r = $builder->build_object(
        {
            class => $ill_reqs_class,
            value => {
                backend           => 'INNReach',
                status            => 'B_ITEM_SHIPPED',
                biblio_id         => $biblio_id,
                deleted_biblio_id => undef,
                completed         => undef,
                medium            => undef,
                orderid           => undef,
                borrowernumber    => $patron->id,
                branchcode        => $patron->branchcode,
            }
        }
    );

    $plugin->add_or_update_attributes(
        {
            request    => $r,
            attributes => {
                centralCode => 'd2ir',
                itemBarcode => $item->barcode,
                trackingId  => '123456789',
            }
        }
    );

    throws_ok { $c->return_uncirculated( $r, { skip_api_request => 1 } ) }
    'INNReach::Ill::InconsistentStatus',
        'Only B_ITEM_RECEIVED can be returned uncirculated';

    my $indexer_mock = Test::MockModule->new('Koha::SearchEngine::Zebra::Indexer');
    $indexer_mock->mock( 'index_records', sub { } );

    $r->status('B_ITEM_RECEIVED')->store();

    # Checked out to the patron: refused before central is contacted
    my $checkout = $builder->build_object(
        { class => 'Koha::Checkouts', value => { itemnumber => $item->id, borrowernumber => $patron->id } } );
    my $plugin_class_mock = Test::MockModule->new('Koha::Plugin::Com::Theke::INNReach');
    $plugin_class_mock->mock( 'get_ua', sub { die "central contacted\n" } );
    throws_ok { $c->return_uncirculated($r) }
    'INNReach::Ill::InconsistentStatus',
        'A checked out item is not returned uncirculated';
    like( "$@", qr/checked out/, 'The error says why' );
    is( $r->get_from_storage->status, 'B_ITEM_RECEIVED', 'Status unchanged' );
    ok( Koha::Items->find( $item->id ), 'Virtual item kept' );
    $plugin_class_mock->unmock('get_ua');
    $checkout->delete;

    $c->return_uncirculated( $r, { skip_api_request => 1 } );

    is( $r->get_from_storage->status,    'B_ITEM_RETURN_UNCIRCULATED', 'Status updated' );
    is( Koha::Holds->find( $hold->id ),  undef,                        'Hold cancelled' );
    is( Koha::Items->find( $item->id ),  undef,                        'Virtual item deleted' );
    is( Koha::Biblios->find($biblio_id), undef,                        'Virtual record deleted' );

    $schema->storage->txn_rollback;
};

subtest 'central server rejections (stale status) tests' => sub {

    plan tests => 9;

    $schema->storage->txn_begin;

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    # dev_mode off, so the central server is called
    my $p = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => { d2ir => { dev_mode => 0 } },
        }
    );
    my $c = $p->borrowing_commands;

    # Central rejects every request, listing the allowed actions in the header
    my $allowed;
    my $ua = Test::MockObject->new;
    $ua->mock(
        'post_request',
        sub {
            my $response = HTTP::Response->new(400);
            $response->header( 'X-IR-Allowed-Circulation' => $allowed ) if defined $allowed;
            $response->content('{"status":"failed","reason":"Circulation request not allowed"}');
            return $response;
        }
    );
    my $plugin_mock = Test::MockModule->new('Koha::Plugin::Com::Theke::INNReach');
    $plugin_mock->mock( 'get_ua', sub { return $ua; } );

    my $indexer_mock = Test::MockModule->new('Koha::SearchEngine::Zebra::Indexer');
    $indexer_mock->mock( 'index_records', sub { } );

    my $build_request = sub {
        my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
        my $item   = $builder->build_sample_item();
        my $r      = $builder->build_object(
            {
                class => $ill_reqs_class,
                value => {
                    backend           => 'INNReach',
                    status            => 'B_ITEM_RECEIVED',
                    biblio_id         => $item->biblionumber,
                    deleted_biblio_id => undef,
                    completed         => undef,
                    medium            => undef,
                    orderid           => undef,
                    borrowernumber    => $patron->id,
                    branchcode        => $patron->branchcode,
                }
            }
        );
        $p->add_or_update_attributes(
            {
                request    => $r,
                attributes => { centralCode => 'd2ir', itemBarcode => $item->barcode, trackingId => '123456789' }
            }
        );
        return $r;
    };

    # return_uncirculated
    my $r = $build_request->();

    $allowed = 'RETURN UNCIRCULATED, ITEM IN TRANSIT';
    throws_ok { $c->return_uncirculated($r) } 'INNReach::Ill::RequestFailed',
        'return_uncirculated: rejected although allowed, error';

    $allowed = undef;
    throws_ok { $c->return_uncirculated($r) } 'INNReach::Ill::RequestFailed',
        'return_uncirculated: rejected without allowed actions, error';
    is( $r->get_from_storage->status, 'B_ITEM_RECEIVED', 'return_uncirculated: status unchanged after errors' );

    $allowed = 'ITEM IN TRANSIT';
    warning_like { $c->return_uncirculated($r) } qr/return_uncirculated rejected by central \(stale state\)/,
        'return_uncirculated: central already past it, warning';
    is( $r->get_from_storage->status, 'B_ITEM_RETURN_UNCIRCULATED', 'return_uncirculated: marked locally' );

    # item_in_transit
    $r = $build_request->();

    $allowed = 'CLAIMS RETURNED, ITEM IN TRANSIT';
    throws_ok { $c->item_in_transit($r) } 'INNReach::Ill::RequestFailed',
        'item_in_transit: rejected although allowed, error';
    is( $r->get_from_storage->status, 'B_ITEM_RECEIVED', 'item_in_transit: status unchanged after error' );

    $allowed = 'FINAL CHECKIN';
    warning_like { $c->item_in_transit($r) } qr/item_in_transit rejected by central \(stale state\)/,
        'item_in_transit: central already past it, warning';
    is( $r->get_from_storage->status, 'B_ITEM_IN_TRANSIT', 'item_in_transit: marked locally' );

    $schema->storage->txn_rollback;
};
