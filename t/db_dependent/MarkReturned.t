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
use Test::MockModule;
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

t::lib::Mocks::mock_preference( 'SearchEngine', 'Zebra' );

subtest 'mark_returned() tests' => sub {

    plan tests => 12;

    $schema->storage->txn_begin;

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $category = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );

    # dev_mode off: the central server must still not be called
    my $plugin = t::lib::Mocks::INNReach->new(
        {
            library  => $library,
            category => $category,
            itemtype => $itemtype,
            config   => { d2ir => { dev_mode => 0 } },
        }
    );
    Koha::Cache::Memory::Lite->flush();

    my $plugin_mock = Test::MockModule->new('Koha::Plugin::Com::Theke::INNReach');
    $plugin_mock->mock( 'get_ua', sub { die "The central server must not be called\n" } );

    my $indexer_mock = Test::MockModule->new('Koha::SearchEngine::Zebra::Indexer');
    $indexer_mock->mock( 'index_records', sub { } );

    t::lib::Mocks::mock_userenv( { branchcode => $library->branchcode } );

    # A lent item, checked out to the agency patron as item_shipped does
    my $agency_patron =
        $builder->build_object( { class => 'Koha::Patrons', value => { branchcode => $library->branchcode } } );
    my $item = $builder->build_sample_item( { library => $library->branchcode } );
    my $req  = $builder->build_object(
        {
            class => 'Koha::ILL::Requests',
            value => {
                backend           => 'INNReach',
                status            => 'O_ITEM_SHIPPED',
                biblio_id         => $item->biblionumber,
                deleted_biblio_id => undef,
                completed         => undef,
                medium            => undef,
                orderid           => undef,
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
            attributes =>
                { centralCode => 'd2ir', itemId => $item->id, checkout_id => $checkout->id, trackingId => '123456789' }
        }
    );

    # Checking it in at the desk checks it out again (#15): that's why the action is needed
    warning_like { AddReturn( $item->barcode, $library->branchcode ) } qr/checked in while shipped/,
        'A plain checkin checks the shipped item out again';
    ok( Koha::Checkouts->find( { itemnumber => $item->id } ), 'Still checked out' );

    # The action first shows a confirmation form, as ill-requests.pl does for op=mark_returned
    my $result = $req->custom_capability( 'mark_returned', { illrequest_id => $req->id } );
    is( $result->{stage}, 'form', 'Confirmation form first' );
    like( $result->{template}, qr{intra-includes/mark_returned\.inc$}, 'With its template' );
    is( $req->get_from_storage->status, 'O_ITEM_SHIPPED', 'Nothing changed yet' );

    # Confirmed (op=cud-mark_returned)
    warning_like {
        $result = $req->custom_capability( 'mark_returned', { illrequest_id => $req->id, stage => 'confirm' } );
    }
    undef, 'No warnings: the checkin hook leaves the item checked in';
    is( $result->{error},                                     0,                   'No error' );
    is( $result->{stage},                                     'commit',            'Committed' );
    is( $result->{next},                                      'illview',           'Back to the request' );
    is( $req->get_from_storage->status,                       'O_ITEM_CHECKED_IN', 'Request closed' );
    is( Koha::Checkouts->find( { itemnumber => $item->id } ), undef, 'Item checked in, and not checked out again' );

    # Only for shipped requests
    $result = $req->custom_capability( 'mark_returned', { illrequest_id => $req->id, stage => 'confirm' } );
    like( $result->{message}, qr/Status is not correct/, 'Refused for a request that is not shipped' );

    $schema->storage->txn_rollback;
};
